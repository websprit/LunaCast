#!/usr/bin/python3 -EsB
"""Local operator commands. Never expose these through the meeting web server."""
import argparse
from datetime import datetime, timezone
import http.client
import json
import os
from pathlib import Path
import pwd
import sqlite3
import sys

from issuer import MAX_MEMBERS, MAX_ROOMS, Store, check_id

DEFAULT_DB = "/var/lib/lunacast-issuer/members.db"


def room_status(store, room):
    check_id(room)
    with store.write() as db:
        info = db.execute("""
            SELECT expires, closed, sealed, key_digest IS NOT NULL AS protected
            FROM rooms WHERE room=?
        """, (room,)).fetchone()
        if info is None:
            raise ValueError("unknown room")
        members = db.execute("""
            SELECT uid, role, disabled, pending FROM members WHERE room=? ORDER BY uid
        """, (room,)).fetchall()
    return {
        "room": room, "expires": datetime.fromtimestamp(info["expires"], timezone.utc).isoformat(),
        "closed": bool(info["closed"]), "sealed": bool(info["sealed"]),
        "protected": bool(info["protected"]), "pendingKicks": sum(m["pending"] for m in members),
        "members": [{"uid": m["uid"], "role": m["role"], "disabled": bool(m["disabled"])}
                    for m in members],
    }


def operator_store(path):
    # With the systemd layout, only the SFU account may read the admin file.
    # A sudo operator drops root before opening the issuer-owned SQLite files.
    uid = os.getuid()
    if os.geteuid() == 0 and os.path.abspath(path) == DEFAULT_DB:
        operator = pwd.getpwnam("lunacast-issuer")
        uid = int(os.environ.get("SUDO_UID", uid))
        os.setgroups([])
        os.setgid(operator.pw_gid)
        os.setuid(operator.pw_uid)
    return Store(path, operator_uid=uid)


def init_journal(path):
    """Provision once under the SFU account without replacing any prior state."""
    if path.parent.stat().st_mode & 0o077:
        raise ValueError("use a private directory (0700) for the revocation journal")
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as stream:
        stream.write(b"lunacast-revocations-v1\n")
        stream.flush()
        os.fsync(stream.fileno())
    directory = os.open(path.parent, os.O_DIRECTORY | os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def kick(room, uid, floor, admin_token, port=8080):
    """Only a confirmed local SFU response acknowledges a durable pending kick."""
    check_id(room)
    check_id(uid)
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=4)
    try:
        conn.request("POST", f"/rooms/{room}/participants/{uid}/kick",
                     json.dumps({"revoke_below_gen": floor}),
                     {"Authorization": "Bearer " + admin_token, "Content-Type": "application/json"})
        response = conn.getresponse()
        if response.status != 200:
            return False
        reply = json.loads(response.read(16385))
        return (isinstance(reply, dict) and reply.get("ok") is True
                and reply.get("cluster_synced") is True and reply.get("room_id") == room
                and reply.get("uid") == uid and reply.get("revoke_below_gen", 0) >= floor)
    except (http.client.HTTPException, OSError, TypeError, ValueError):
        return False
    finally:
        conn.close()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", default=os.environ.get("MEETING_DB", DEFAULT_DB))
    parser.add_argument("--admin-token-file", type=Path, default=Path("/etc/lunacast/secrets/admin-token"))
    commands = parser.add_subparsers(dest="action", required=True)
    init = commands.add_parser("init")
    init.add_argument("--max-rooms", type=int, default=MAX_ROOMS)
    init.add_argument("--max-members", type=int, default=MAX_MEMBERS)
    commands.add_parser("init-journal").add_argument("path", type=Path)
    commands.add_parser("sync")
    commands.add_parser("status").add_argument("room")
    create = commands.add_parser("create")
    create.add_argument("room")
    create.add_argument("--lifetime", type=int, default=14400, help="Meeting lifetime in seconds")
    create.add_argument("--transport-only", action="store_true", help="Allow the SFU to see media")
    invite = commands.add_parser("invite")
    invite.add_argument("room")
    invite.add_argument("uid")
    invite.add_argument("--role", choices=["viewer", "presenter"], default="viewer")
    revoke = commands.add_parser("revoke")
    revoke.add_argument("room")
    revoke.add_argument("uid")
    commands.add_parser("close").add_argument("room")
    args = parser.parse_args(argv)
    os.umask(0o077)
    if args.action == "init-journal":
        init_journal(args.path)
        return
    token = ""
    if args.action in ("revoke", "close", "sync"):
        try:
            token = args.admin_token_file.read_text(encoding="ascii").strip()
        except (OSError, ValueError):
            pass  # Still commit the denial below, then report a pending kick.
    store = operator_store(args.db)
    if args.action == "init":
        store.initialize(args.max_rooms, args.max_members)
    elif args.action == "status":
        print(json.dumps(room_status(store, args.room), indent=2))
    elif args.action == "create":
        key = store.create(args.room, not args.transport_only, args.lifetime)
        if key:
            print(key)
    elif args.action == "invite":
        print(store.invite(args.room, args.uid, args.role))
    else:
        if args.action != "sync":
            closed = store.revoke(args.room, getattr(args, "uid", None))
            if closed:
                print("Room closed. Use a new room ID and fresh invitations.", file=sys.stderr)
        try:
            if len(token) < 16:
                raise ValueError("invalid local credential")
            pending = store.flush(lambda room, uid, floor: kick(room, uid, floor, token))
        except (ValueError, OSError):
            sys.exit("Cannot contact the local SFU. Pending kicks retained. Retry sync.")
        if pending:
            sys.exit(f"{pending} kick(s) awaiting confirmation. Check the SFU and retry sync.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, sqlite3.Error, ValueError, KeyError) as error:
        sys.exit(f"Meeting management failed ({error})")
