"""Single-node meeting issuer. Expose only Application, keep management local."""
from __future__ import annotations

from contextlib import closing, contextmanager
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import stat
import subprocess
import time
from urllib.parse import urlsplit

ID = re.compile(r"[a-zA-Z0-9_-]{1,32}")
CODE = re.compile(r"[a-zA-Z0-9_-]{43}")
TTL = 600
RATE = 4_000_000
MAX_MEMBERS = 32
MAX_ROOMS = 32


def digest(secret):
    return hashlib.sha256(secret.encode("ascii")).hexdigest()


def private_file(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
        raise ValueError("expected a private regular file")


def check_id(value):
    if not isinstance(value, str) or not ID.fullmatch(value):
        raise ValueError("use 1..32 letters, digits, _ or -")


class Denied(Exception):
    pass


class Store:
    """Never recreate a missing database or recycle a room or member identity."""

    def __init__(self, path, operator_uid=None):
        self.path = Path(path).absolute()
        self.operator_uid = os.getuid() if operator_uid is None else operator_uid
        if self.path.parent.stat().st_mode & 0o077:
            raise ValueError("use a private directory (0700) for the membership database")

    def initialize(self, max_rooms=MAX_ROOMS, max_members=MAX_MEMBERS):
        if not (1 <= max_rooms <= MAX_ROOMS and 1 <= max_members <= MAX_MEMBERS):
            raise ValueError("room and membership limits must be in 1..32")
        os.close(os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
        with closing(sqlite3.connect(self.path)) as db:
            db.executescript("""
                BEGIN IMMEDIATE;
                CREATE TABLE capacity (
                    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    rooms INTEGER NOT NULL CHECK(rooms BETWEEN 1 AND 32),
                    members INTEGER NOT NULL CHECK(members BETWEEN 1 AND 32)
                );
                CREATE TABLE rooms (
                    room TEXT PRIMARY KEY, expires INTEGER NOT NULL,
                    key_digest TEXT, sealed INTEGER NOT NULL DEFAULT 0,
                    closed INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE members (
                    room TEXT REFERENCES rooms, uid TEXT NOT NULL,
                    role TEXT NOT NULL CHECK(role IN ('viewer', 'presenter')),
                    code_digest TEXT UNIQUE NOT NULL, disabled INTEGER NOT NULL DEFAULT 0,
                    pending INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (room, uid)
                );
                CREATE TABLE audit (
                    at INTEGER NOT NULL, operator INTEGER NOT NULL,
                    action TEXT NOT NULL, room TEXT NOT NULL, uid TEXT
                );
            """)
            db.execute("INSERT INTO capacity VALUES (1,?,?)", (max_rooms, max_members))
            db.commit()

    @contextmanager
    def write(self):
        private_file(self.path)
        with closing(sqlite3.connect(self.path.as_uri() + "?mode=rw", uri=True, timeout=3)) as db:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA trusted_schema=OFF")
            db.execute("PRAGMA foreign_keys=ON")
            db.execute("PRAGMA synchronous=FULL")
            with db:
                # Linearize every signature and membership change across WSGI workers.
                db.execute("BEGIN IMMEDIATE")
                yield db

    def audit(self, db, action, room, uid=None):
        db.execute("INSERT INTO audit VALUES (?, ?, ?, ?, ?)",
                   (int(time.time()), self.operator_uid, action, room, uid))

    def create(self, room, protected=True, lifetime=14400):
        check_id(room)
        if not 120 <= lifetime <= 86400:
            raise ValueError("meeting lifetime must be 120..86400 seconds")
        key = secrets.token_hex(32) if protected else None
        now = int(time.time())
        with self.write() as db:
            count = db.execute("SELECT count(*) FROM rooms WHERE closed=0 AND expires>?", (now,))
            if count.fetchone()[0] >= db.execute("SELECT rooms FROM capacity").fetchone()[0]:
                raise ValueError("active meeting limit reached")
            if db.execute("SELECT 1 FROM rooms WHERE room=?", (room,)).fetchone():
                raise ValueError("room IDs cannot be reused")
            db.execute("INSERT INTO rooms(room,expires,key_digest) VALUES (?,?,?)",
                       (room, now + lifetime, digest(key) if key else None))
            self.audit(db, "create-protected" if key else "create", room)
        return key

    def invite(self, room, uid, role):
        check_id(room)
        check_id(uid)
        if role not in ("viewer", "presenter"):
            raise ValueError("invalid meeting role")
        code = secrets.token_urlsafe(32)
        with self.write() as db:
            row = db.execute("SELECT * FROM rooms WHERE room=?", (room,)).fetchone()
            if not row or row["closed"] or row["expires"] <= time.time() or row["sealed"]:
                raise ValueError("room unavailable or membership sealed")
            if db.execute("SELECT 1 FROM members WHERE room=? AND uid=?", (room, uid)).fetchone():
                raise ValueError("participant IDs cannot be reused")
            count = db.execute("SELECT count(*) FROM members WHERE room=? AND disabled=0", (room,))
            if count.fetchone()[0] >= db.execute("SELECT members FROM capacity").fetchone()[0]:
                raise ValueError("participant limit reached")
            db.execute("INSERT INTO members(room,uid,role,code_digest) VALUES (?,?,?,?)",
                       (room, uid, role, digest(code)))
            self.audit(db, "invite-" + role, room, uid)
        return code

    def authorize(self, room, uid, accessCode, sign):
        check_id(room)
        check_id(uid)
        if not isinstance(accessCode, str) or not CODE.fullmatch(accessCode):
            raise Denied
        with self.write() as db:
            row = db.execute("""
                SELECT role, code_digest, key_digest, expires
                FROM rooms JOIN members USING(room)
                WHERE room=? AND uid=? AND closed=0 AND disabled=0
            """, (room, uid)).fetchone()
            provided = digest(accessCode)
            if not hmac.compare_digest(provided, row["code_digest"] if row else "0" * 64) or not row:
                raise Denied
            # Allow for the SFU's 30s time tolerance and the signing timeout.
            ttl = min(TTL, row["expires"] - int(time.time()) - 36)
            if ttl < 60:
                raise Denied
            protected = row["key_digest"] is not None
            if protected:
                db.execute("UPDATE rooms SET sealed=1 WHERE room=?", (room,))
            can_publish = row["role"] == "presenter"
            token, exp = sign(room, uid, can_publish, protected, ttl)
            return {
                "token": token, "uid": uid, "room": room,
                "canPublish": can_publish, "requireE2ee": protected,
                "keySha256": row["key_digest"], "expiresIn": exp - int(time.time()),
            }

    def revoke(self, room, uid=None):
        """Commit denial first. A protected meeting always ends on removal."""
        check_id(room)
        if uid is not None:
            check_id(uid)
        with self.write() as db:
            row = db.execute("SELECT * FROM rooms WHERE room=?", (room,)).fetchone()
            if row is None:
                raise ValueError("unknown room")
            if uid is not None and not db.execute(
                "SELECT 1 FROM members WHERE room=? AND uid=?", (room, uid)
            ).fetchone():
                raise ValueError("unknown member")
            close = uid is None or row["key_digest"] is not None
            if close:
                db.execute("UPDATE rooms SET closed=1 WHERE room=?", (room,))
            db.execute("""
                UPDATE members SET disabled=1, pending=1
                WHERE room=? AND disabled=0 AND (? OR uid=?)
            """, (room, close, uid))
            self.audit(db, "close" if close else "revoke", room, uid)
        return close

    def flush(self, deliver):
        # Never hold a signing transaction across a network call. All meetings
        # use generation 1 and prohibit re-enrolment under the same identity.
        with self.write() as db:
            pending = db.execute("SELECT room, uid FROM members WHERE pending=1").fetchall()
        for room, uid in pending:
            check_id(room)
            check_id(uid)
            if deliver(room, uid, 2):
                with self.write() as db:
                    db.execute("UPDATE members SET pending=0 WHERE room=? AND uid=?", (room, uid))
                    self.audit(db, "kick-ack", room, uid)
        with self.write() as db:
            return db.execute("SELECT count(*) FROM members WHERE pending=1").fetchone()[0]


def unique_object(items):
    obj = dict(items)
    if len(obj) != len(items):
        raise ValueError("duplicate field")
    return obj


class Application:
    def __init__(self, store, origin, binary, seed, *, prefix=""):
        url = urlsplit(origin)
        suffix = f":{url.port}" if url.port and url.port != 443 else ""
        if (not url.hostname or not re.fullmatch(r"[a-z0-9.-]+", url.hostname)
                or origin != "https://" + url.hostname + suffix):
            raise ValueError("expected a canonical HTTPS origin")
        if not re.fullmatch(r"(?:/[A-Za-z0-9_-]+)*", prefix):
            raise ValueError("expected an empty prefix or a path such as /meeting")
        self.store = store
        self.origin = origin
        self.host = url.netloc
        self.prefix = prefix
        self.binary = str(Path(binary).resolve(strict=True))
        self.seed = Path(seed).absolute()
        private_file(self.seed)
        self.audience = "https://" + url.hostname + ":4433/moq"

    def preflight(self):
        """Check SQLite and the native runtime under the actual worker sandbox."""
        with self.store.write() as db:
            if not db.execute("SELECT rooms,members FROM capacity WHERE singleton=1").fetchone():
                raise RuntimeError("meeting capacity missing")
            db.execute("UPDATE rooms SET sealed=sealed WHERE 0")
            db.execute("SELECT pending FROM members LIMIT 0")
        public_key = subprocess.run([
            self.binary, "token", "--print-ed25519-pub", f"--secret-file={self.seed}",
        ], env={}, capture_output=True, check=True, timeout=4).stdout.strip()
        if not re.fullmatch(rb"[0-9a-fA-F]{64}", public_key):
            raise RuntimeError("native signing runtime unavailable")

    def sign(self, room, uid, publish, protected, ttl):
        private_file(self.seed)
        cmd = [
            self.binary, "token", "--alg=EdDSA", "--json", f"--secret-file={self.seed}",
            f"--room={room}", f"--sub={uid}", f"--issuer={self.origin}", f"--audience={self.audience}",
            f"--jti={secrets.token_hex(16)}", "--gen=1", f"--ttl-sec={ttl}",
            f"--max-bitrate-bps={RATE}", "--can-publish=" + str(publish).lower(),
            "--require-e2ee=" + str(protected).lower(),
        ]
        if publish:
            cmd.append("--sources=camera,microphone,screen")
        raw = subprocess.run(cmd, env={}, capture_output=True, check=True, timeout=4).stdout
        try:
            out = json.loads(raw)
            if (out["alg"] == "EdDSA" and out["sub"] == uid and out["root"] == "room/" + room
                    and isinstance(out["exp"], int) and isinstance(out["token"], str)
                    and out["token"].count(".") == 2):
                return out["token"], out["exp"]
        except (ValueError, KeyError, TypeError):
            pass
        raise RuntimeError("invalid signer output")

    def handle(self, env):
        if (env.get("wsgi.url_scheme") != "https" or env.get("HTTP_HOST") != self.host
                or env.get("QUERY_STRING") or env.get("HTTP_SEC_FETCH_SITE", "same-origin") != "same-origin"
                or env.get("HTTP_ORIGIN", self.origin) != self.origin):
            return 403, {"error": "Same-origin HTTPS required"}
        if env["PATH_INFO"] == "/api/config" and env["REQUEST_METHOD"] == "GET":
            return 200, {
                "development": False, "requiresAccessCode": True,
                "wtUrl": self.audience, "adminUrl": self.origin + self.prefix,
                "wsUrl": "wss://" + self.host + self.prefix + "/ws",
            }
        if env["PATH_INFO"] != "/api/token" or env["REQUEST_METHOD"] != "POST":
            return 404, {"error": "Not found"}
        if env.get("HTTP_ORIGIN") != self.origin:
            return 403, {"error": "Origin required"}
        if env.get("CONTENT_TYPE", "").split(";")[0].strip().lower() != "application/json":
            return 415, {"error": "Expected JSON"}
        try:
            size = int(env.get("CONTENT_LENGTH") or "0")
            if not 0 < size <= 4096:
                return 413, {"error": "Invalid body size"}
            raw = env["wsgi.input"].read(size)
            data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
            if (len(raw) != size or not isinstance(data, dict)
                    or set(data) != {"room", "uid", "accessCode"}):
                raise ValueError()
            check_id(data["room"])
            check_id(data["uid"])
        except (ValueError, TypeError, RecursionError):
            return 400, {"error": "Invalid request"}
        try:
            return 200, self.store.authorize(**data, sign=self.sign)
        except Denied:
            return 403, {"error": "Invitation invalid, expired or revoked"}

    def __call__(self, environ, start_response):
        try:
            status, body = self.handle(environ)
        except (OSError, ValueError, RuntimeError, sqlite3.Error, subprocess.SubprocessError):
            status, body = 503, {"error": "Meeting authorization unavailable"}
        from http import HTTPStatus
        raw = json.dumps(body, separators=(",", ":")).encode()
        start_response(f"{status} {HTTPStatus(status).phrase}", [
            ("Cache-Control", "no-store"), ("Content-Type", "application/json"),
            ("X-Content-Type-Options", "nosniff"), ("Content-Length", str(len(raw))),
        ])
        return [raw]


def create_app():
    app = Application(Store(os.environ["MEETING_DB"]), os.environ["MEETING_ORIGIN"],
                      os.environ["LUNACAST_BIN"], os.environ["MEETING_ED25519_SEED_FILE"],
                      prefix=os.environ.get("MEETING_PATH_PREFIX", ""))
    app.preflight()
    return app
