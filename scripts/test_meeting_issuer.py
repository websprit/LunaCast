"""Exercise the private WSGI issuer with temporary state and the real Ed25519 CLI."""
from __future__ import annotations

import base64
from contextlib import contextmanager
import hashlib
import http.client
import io
import json
from pathlib import Path
import secrets
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "deploy/meeting"))
import issuer  # noqa: E402
import manage  # noqa: E402

BINARY = ROOT / "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
ORIGIN = "https://meet.example.com"


def decode(part):
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


class MeetingIssuerTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        directory = Path(tmp.name)
        self.path = directory / "members.db"
        self.store = issuer.Store(self.path)
        self.store.initialize()
        self.key = self.store.create("board")
        self.code = self.store.invite("board", "alice", "presenter")
        self.viewer = self.store.invite("board", "bob", "viewer")
        seed = directory / "seed"
        seed.write_text(secrets.token_hex(32))
        seed.chmod(0o600)
        self.app = issuer.Application(self.store, ORIGIN, BINARY, seed)
        self.member = {"room": "board", "uid": "alice", "accessCode": self.code}

    def request(self, payload=None, **extra):
        raw = payload if isinstance(payload, bytes) else json.dumps(payload or self.member).encode()
        env = {
            "REQUEST_METHOD": "POST", "PATH_INFO": "/api/token",
            "HTTP_HOST": "meet.example.com", "HTTP_ORIGIN": ORIGIN,
            "wsgi.url_scheme": "https", "CONTENT_TYPE": "application/json",
            "CONTENT_LENGTH": str(len(raw)), "wsgi.input": io.BytesIO(raw),
            **extra,
        }
        result = []
        data = b"".join(self.app(env, lambda status, headers: result.extend([status, dict(headers)])))
        self.assertEqual(result[1]["Cache-Control"], "no-store")
        return int(result[0][:3]), json.loads(data)

    def test_journal_provisioning_is_exclusive_and_never_truncates(self):
        path = self.path.with_name("revocations")
        manage.init_journal(path)
        self.assertEqual(path.read_bytes(), b"lunacast-revocations-v1\n")
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        with path.open("ab") as stream:
            stream.write(b"saved state\n")
        with self.assertRaises(FileExistsError):
            manage.init_journal(path)
        self.assertTrue(path.read_bytes().endswith(b"saved state\n"))
        link = self.path.with_name("linked")
        link.symlink_to(path)
        with self.assertRaises(FileExistsError):
            manage.init_journal(link)
        with self.assertRaises(FileExistsError):
            self.store.initialize()

    def test_small_vm_budget_survives_restart_and_counts_viewers(self):
        tiny = issuer.Store(self.path.with_name("tiny.db"))
        with self.assertRaises(ValueError):
            tiny.initialize(max_rooms=0)
        tiny.initialize(max_rooms=1, max_members=2)
        tiny.create("first")
        tiny.invite("first", "one", "viewer")
        tiny.invite("first", "two", "viewer")
        reopened = issuer.Store(tiny.path)
        with self.assertRaises(ValueError):
            reopened.invite("first", "three", "presenter")
        with self.assertRaises(ValueError):
            reopened.create("second")
        reopened.revoke("first")
        self.assertIsNotNone(reopened.create("second"))

    def test_issuer_checks_signer_in_service_context_at_startup(self):
        self.app.preflight()
        with patch.object(issuer.subprocess, "run", side_effect=subprocess.CalledProcessError(-6, "signer")):
            with self.assertRaises(subprocess.CalledProcessError):
                self.app.preflight()
        self.path.unlink()
        with self.assertRaises(OSError):
            self.app.preflight()
        self.assertFalse(self.path.exists())

    def test_local_operator_status_omits_credentials_and_keeps_pending_kicks(self):
        cmd = [sys.executable, str(ROOT / "deploy/meeting/manage.py"), "--db", str(self.path),
               "--admin-token-file", str(self.path.with_name("missing"))]
        result = subprocess.run(cmd + ["revoke", "board", "alice"], capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.request()[0], 403)
        raw = subprocess.check_output(cmd + ["status", "board"], text=True)
        info = json.loads(raw)
        self.assertTrue(info["closed"])
        self.assertEqual(info["pendingKicks"], 2)
        self.assertEqual({m["uid"] for m in info["members"]}, {"alice", "bob"})
        for secret in (self.code, self.viewer, self.key):
            self.assertNotIn(secret, raw)
            self.assertNotIn(issuer.digest(secret), raw)

    def test_signing_failure_does_not_seal_the_room(self):
        with patch.object(self.app, "sign", side_effect=RuntimeError("failed")):
            self.assertEqual(self.request()[0], 503)
        self.store.invite("board", "carol", "viewer")
        self.assertEqual(self.request()[0], 200)
        with self.assertRaises(ValueError):
            self.store.invite("board", "dave", "viewer")

    def test_no_new_members_after_signing_and_no_grants_after_a_committed_revoke(self):
        from concurrent.futures import ThreadPoolExecutor
        from threading import Event
        entered = Event()
        resume = Event()

        def sign(*args):
            entered.set()
            self.assertTrue(resume.wait(3))
            return "test", int(time.time()) + 100

        with ThreadPoolExecutor(max_workers=2) as pool:
            signing = pool.submit(self.store.authorize, **self.member, sign=sign)
            self.assertTrue(entered.wait(3))
            revoking = pool.submit(issuer.Store(self.path).revoke, "board", "alice")
            resume.set()
            self.assertEqual(signing.result(timeout=5)["token"], "test")
            self.assertTrue(revoking.result(timeout=5))
        self.assertEqual(self.request()[0], 403)
        with self.assertRaises(ValueError):
            self.store.invite("board", "late", "presenter")

    def test_portal_prefix_only_changes_browser_paths(self):
        self.app = issuer.Application(self.store, ORIGIN, BINARY, self.app.seed, prefix="/meeting")
        status, cfg = self.request(REQUEST_METHOD="GET", PATH_INFO="/api/config")
        self.assertEqual(status, 200)
        self.assertEqual(cfg["adminUrl"], ORIGIN + "/meeting")
        self.assertEqual(cfg["wsUrl"], "wss://meet.example.com/meeting/ws")
        self.assertEqual(cfg["wtUrl"], "https://meet.example.com:4433/moq")
        status, ticket = self.request()
        self.assertEqual(status, 200)
        claims = decode(ticket["token"].split(".")[1])
        self.assertEqual(claims["iss"], ORIGIN)
        self.assertEqual(claims["aud"], cfg["wtUrl"])
        for bad in ["/", "/meeting/", "//other", "meeting", "/../other", "/%2f", "/x?room=y", "/x#y"]:
            with self.assertRaises(ValueError):
                issuer.Application(self.store, ORIGIN, BINARY, self.app.seed, prefix=bad)

    def test_scopes_and_role_are_set_by_issuer(self):
        self.assertTrue(BINARY.exists(), "Run moon build --target native --release cmd/lunacast first")
        status, config = self.request(REQUEST_METHOD="GET", PATH_INFO="/api/config")
        self.assertEqual(status, 200)
        self.assertEqual(config["wsUrl"], "wss://meet.example.com/ws")
        self.assertEqual(config["wtUrl"], "https://meet.example.com:4433/moq")
        self.assertFalse(config["development"])
        for uid, code, publish in [("alice", self.code, True), ("bob", self.viewer, False)]:
            status, body = self.request({**self.member, "uid": uid, "accessCode": code})
            self.assertEqual(status, 200, body)
            self.assertEqual(body["canPublish"], publish)
            self.assertNotIn(self.key, json.dumps(body))
            self.assertNotIn(code, json.dumps(body))
            self.assertEqual(body["keySha256"], hashlib.sha256(self.key.encode()).hexdigest())
            header, payload, _ = body["token"].split(".")
            self.assertEqual(decode(header)["alg"], "EdDSA")
            claims = decode(payload)
            self.assertEqual(claims["uid"], uid)
            self.assertEqual(claims["root"], "room/board")
            self.assertEqual(claims["iss"], ORIGIN)
            self.assertEqual(claims["aud"], "https://meet.example.com:4433/moq")
            self.assertEqual(claims.get("pub", []), [uid] if publish else [])
            self.assertEqual(claims["sub"], [""])
            self.assertEqual(claims["gen"], 1)
            self.assertTrue(claims["require_e2ee"])
            self.assertEqual(claims["rate"], 4_000_000)
            self.assertLessEqual(claims["exp"] - claims["nbf"], 600)
            self.assertTrue(set(claims).isdisjoint({"admin", "is_admin", "hidden", "recorder"}))
        for secret in [self.key, self.code, self.viewer]:
            self.assertNotIn(secret.encode(), self.path.read_bytes())

    def test_caller_cannot_expand_grants_or_switch_rooms(self):
        self.store.create("another")
        self.store.invite("another", "alice", "presenter")
        for field, value in [("role", "admin"), ("maxBitrateBps", 0), ("gen", 4),
                             ("canPublish", True), ("identityToken", "stolen"), ("e2ee", False)]:
            self.assertEqual(self.request({**self.member, field: value})[0], 400)
        for field, value in [("room", "another"), ("uid", "bob"), ("accessCode", self.viewer)]:
            self.assertEqual(self.request({**self.member, field: value})[0], 403)
        for role in ["admin", "hidden", "recorder", "bot"]:
            with self.assertRaises(ValueError):
                self.store.invite("board", "unauthorized", role)

    def test_revocation_seals_the_room_and_retries_after_outage(self):
        self.assertEqual(self.request()[0], 200)
        with self.assertRaises(ValueError):
            self.store.invite("board", "late", "viewer")
        self.store.revoke("board", "alice")
        self.assertEqual(self.request()[0], 403)
        self.assertEqual(self.request({**self.member, "uid": "bob", "accessCode": self.viewer})[0], 403)
        with self.assertRaises(ValueError):
            self.store.create("board")
        self.assertEqual(self.store.flush(lambda *_: False), 2)
        restarted = issuer.Store(self.path)
        sent = []
        self.assertEqual(restarted.flush(lambda *args: sent.append(args) or True), 0)
        self.assertCountEqual(sent, [("board", "alice", 2), ("board", "bob", 2)])
        self.assertEqual(restarted.flush(lambda *_: self.fail("already acknowledged")), 0)
        self.assertNotEqual(restarted.create("board2"), self.key)
        restarted.invite("board2", "bob", "viewer")

    def test_plain_room_revokes_one_member_and_rechecks_on_renewal(self):
        self.store.create("open", protected=False)
        a = self.store.invite("open", "alice", "presenter")
        b = self.store.invite("open", "bob", "viewer")
        alice = dict(room="open", uid="alice", accessCode=a)
        bob = dict(room="open", uid="bob", accessCode=b)
        self.assertFalse(self.request(alice)[1]["requireE2ee"])
        self.store.revoke("open", "alice")
        self.assertEqual(self.request(alice)[0], 403)
        self.assertEqual(self.request(bob)[0], 200)
        self.assertEqual(self.request()[0], 200)
        with self.assertRaises(ValueError):
            self.store.invite("open", "alice", "presenter")
        with patch.object(issuer.time, "time", return_value=time.time() + 1000000):
            self.assertEqual(self.request(bob)[0], 403)

    def test_real_sfu_restart_and_room_scoped_revocation(self):
        admin = secrets.token_hex(32)
        metrics = secrets.token_hex(32)
        scrape_file = self.path.with_name("metrics-token")
        scrape_file.write_text(metrics, encoding="ascii")
        scrape_file.chmod(0o600)
        pub = subprocess.check_output([BINARY, "token", "--print-ed25519-pub",
                                       f"--secret-file={self.app.seed}"], env={}, text=True).strip()
        journal = self.path.with_name("revocations")
        manage.init_journal(journal)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]

        def get(path, token=""):
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            try:
                conn.request("GET", path, headers={"Authorization": "Bearer " + token})
                return conn.getresponse().status
            finally:
                conn.close()

        @contextmanager
        def running():
            proc = subprocess.Popen([
                BINARY, "--workers=1", "--listen=127.0.0.1:0", f"--admin-http=127.0.0.1:{port}",
                "--enable-debug-http=true", "--auto-room-catalog=true", "--drain-grace-ms=100",
                f"--auth-issuer={ORIGIN}", f"--auth-audience={self.app.audience}",
                f"--revocation-file={journal}", "--auth-required-root=room",
                f"--metrics-token-file={scrape_file}",
            ], env={"LUNACAST_ADMIN_TOKEN": admin, "LUNACAST_AUTH_JWT_ED25519_PUB": pub},
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                for _ in range(120):
                    self.assertIsNone(proc.poll(), "SFU exited before readiness")
                    try:
                        if get("/readyz") == 200:
                            break
                    except OSError:
                        pass
                    time.sleep(0.05)
                else:
                    self.fail("SFU did not become ready")
                yield
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()

        token = self.request()[1]["token"]
        self.store.create("second")
        other = self.store.invite("second", "alice", "presenter")
        other_token = self.request(dict(room="second", uid="alice", accessCode=other))[1]["token"]
        catalog = "/fetch/lunacast/v1/room/board/catalog"
        with running():
            # An authorized lookup of an empty cache is 404. Denied lookups are 401.
            self.assertEqual(get("/metrics", metrics), 200)
            self.assertEqual(get("/metrics", token), 401)
            self.assertEqual(get("/metrics", admin), 401)
            self.assertEqual(get("/rooms", metrics), 401)
            self.assertFalse(manage.kick("board", "alice", 2, metrics, port))
            self.assertEqual(get(catalog, token), 404)
            self.assertEqual(get(catalog, other_token), 401)
            self.assertEqual(get("/rooms", token), 401)
            self.store.revoke("board", "alice")
            self.assertEqual(self.store.flush(lambda *a: manage.kick(*a, admin, port)), 0)
            self.assertEqual(get(catalog, token), 401)
        with running():
            self.assertEqual(get(catalog, token), 401)
            self.assertEqual(get("/fetch/lunacast/v1/room/second/catalog", other_token), 404)

    def test_http_and_key_fail_closed(self):
        for extra in [
            {"HTTP_HOST": "meet.example.com:1234"}, {"HTTP_ORIGIN": ""},
            {"HTTP_ORIGIN": ORIGIN + ".example.net"}, {"wsgi.url_scheme": "http"},
            {"HTTP_SEC_FETCH_SITE": "cross-site"}, {"QUERY_STRING": "code=abc"},
            {"CONTENT_TYPE": "text/plain"}, {"CONTENT_LENGTH": "9999"},
            {"PATH_INFO": "/rooms/board/participants/alice/kick"},
        ]:
            self.assertGreaterEqual(self.request(**extra)[0], 400)
        self.assertEqual(self.request(b'{"uid":"a","uid":"b"}')[0], 400)
        self.assertEqual(self.request(b"[" * 3000)[0], 400)
        with patch.object(issuer.subprocess, "run", side_effect=OSError("sensitive")):
            status, body = self.request()
            self.assertEqual(status, 503)
            self.assertNotIn("sensitive", repr(body))
        with sqlite3.connect(self.path) as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM members").fetchone()[0], 2)


if __name__ == "__main__":
    unittest.main()
