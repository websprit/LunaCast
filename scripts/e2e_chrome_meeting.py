#!/usr/bin/env python3
"""
Headless Chrome Multi-Scenario Video Meeting End-to-End Verification (`web/meeting.html`).

Zero third-party Python dependencies (uses Chrome `--remote-debugging-pipe` CDP).
Exercises the full local & multi-machine LAN HTTPS meeting stack end-to-end:
  1. Pluggable `--tls-cert` / `--tls-key` HTTPS on `0.0.0.0` (with physical LAN IP SANs),
     same-origin `certSha256` delivery, and `/ws` `QMUX-v1` reverse proxy to `127.0.0.1`.
  2. Cross-transport two-party call: Alice joins via LAN/HTTPS WebTransport (`1080p` Simulcast),
     Bob joins via same-origin `wss://.../ws` QMUX proxy (`720p` Simulcast); both verify real
     WebCodecs `decodedVideoFrames >= 2` and `decodedAudioFrames >= 2`.
  3. Dynamic 1080p Screen Share over WebTransport -> SFU -> WSS QMUX (`decodedScreenFrames >= 1`),
     followed by `stopScreenShare()` (`PUBLISH_DONE`) removing Bob's remote screen tile.
  4. Full empty-room teardown + Rejoin (`alice` & `bob` both leave room `standup` so `RoomManager`
     destroys the room, then both rejoin `standup` and rediscover each other via monotonic catalog).
  5. Live zero-downtime TLS certificate hot-reload when `--tls-cert` / `--tls-key` are renewed on disk.

For an existing local cluster SFU set LUNACAST_E2E_SFU_IP to its private IPv4
address and LUNACAST_AUTH_ED25519_SEED_HEX to the matching test signing seed.
The loopback HTTPS portal uses port LUNACAST_E2E_WEB_PORT (default 18743),
which must be allowlisted by the SFU. QUIC, admin and native WSS use ports
4433, 8080 and 8443. Set LUNACAST_E2E_WSS_PORT=0 to use the portal WSS proxy.
"""

from __future__ import annotations

import fcntl
import hashlib
import ipaddress
import json
import os
import secrets
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.request
from pathlib import Path

ROOT_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT_DIR / "scripts"))
sys.path.insert(0, str(ROOT_DIR / "examples"))

from e2e_chrome_webtransport import (  # noqa: E402
    find_chrome_binary,
    terminate_proc,
)
from meeting_dev_server import detect_lan_ipv4, generate_openssl_self_signed  # noqa: E402


def pick_wildcard_free_ports() -> tuple[int, int, int]:
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    t_loop = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    t_wild = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        u.bind(("0.0.0.0", 0))
        t_loop.bind(("127.0.0.1", 0))
        t_wild.bind(("0.0.0.0", 0))
        return u.getsockname()[1], t_loop.getsockname()[1], t_wild.getsockname()[1]
    finally:
        u.close()
        t_loop.close()
        t_wild.close()


class HttpsAwareCdpSession:
    """CDP `--remote-debugging-pipe` session allowing self-signed HTTPS & multi-origin QUIC."""

    def __init__(self, chrome_bin: str, quic_origins: list[str]) -> None:
        self.profile_dir = tempfile.mkdtemp(prefix="lunacast_chrome_meet_")
        self.stderr_path = os.path.join(self.profile_dir, "chrome_stderr.log")
        self._stderr_fp = open(self.stderr_path, "wb+")
        c2b_r, c2b_w = os.pipe()
        b2c_r, b2c_w = os.pipe()
        os.set_inheritable(c2b_r, True)
        os.set_inheritable(b2c_w, True)

        def preexec() -> None:
            hi_in = fcntl.fcntl(c2b_r, fcntl.F_DUPFD, 10)
            hi_out = fcntl.fcntl(b2c_w, fcntl.F_DUPFD, 10)
            os.dup2(hi_in, 3)
            os.dup2(hi_out, 4)
            os.set_inheritable(3, True)
            os.set_inheritable(4, True)
            os.close(hi_in)
            os.close(hi_out)

        args = [
            chrome_bin,
            "--headless=new",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-gpu",
            "--disable-dev-shm-usage",
            "--disable-extensions",
            "--disable-background-networking",
            "--disable-background-timer-throttling",
            "--disable-renderer-backgrounding",
            "--use-fake-device-for-media-stream",
            "--disable-setuid-sandbox",
            "--password-store=basic",
            "--use-mock-keychain",
            "--ignore-certificate-errors",
            "--autoplay-policy=no-user-gesture-required",
            "--no-sandbox",
            f"--user-data-dir={self.profile_dir}",
            f"--origin-to-force-quic-on={','.join(quic_origins)}",
            "--remote-debugging-pipe",
            "about:blank",
        ]
        self.proc = subprocess.Popen(
            args,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=self._stderr_fp,
            pass_fds=(3, 4),
            preexec_fn=preexec,
        )
        os.close(c2b_r)
        os.close(b2c_w)
        self.wfd = c2b_w
        self.rfd = b2c_r
        self.rx_buf = bytearray()
        self.seq = 0

    def stderr_tail(self, limit: int = 2000) -> str:
        try:
            self._stderr_fp.flush()
            with open(self.stderr_path, "rb") as fp:
                data = fp.read()
            if len(data) > limit:
                data = data[-limit:]
            return data.decode("utf-8", errors="replace").strip()
        except OSError:
            return ""

    def close(self) -> None:
        for fd in (self.wfd, self.rfd):
            try:
                os.close(fd)
            except OSError:
                pass
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2)
        try:
            self._stderr_fp.close()
        except OSError:
            pass
        shutil.rmtree(self.profile_dir, ignore_errors=True)

    def call(
        self,
        method: str,
        params: dict | None = None,
        session_id: str | None = None,
        timeout: float = 15.0,
    ) -> dict:
        import select

        self.seq += 1
        req_id = self.seq
        msg: dict = {"id": req_id, "method": method, "params": params or {}}
        if session_id is not None:
            msg["sessionId"] = session_id
        raw = json.dumps(msg).encode("utf-8") + b"\x00"
        view = memoryview(raw)
        sent = 0
        while sent < len(raw):
            sent += os.write(self.wfd, view[sent:])

        deadline = time.monotonic() + timeout
        while True:
            nul_idx = self.rx_buf.find(b"\x00")
            if nul_idx >= 0:
                frame = bytes(self.rx_buf[:nul_idx])
                del self.rx_buf[: nul_idx + 1]
                if not frame:
                    continue
                parsed = json.loads(frame.decode("utf-8"))
                if parsed.get("id") == req_id:
                    if "error" in parsed:
                        raise RuntimeError(f"CDP {method} error: {parsed['error']}")
                    return parsed.get("result", {})
                continue

            rem = deadline - time.monotonic()
            if rem <= 0:
                tail = self.stderr_tail()
                rc = self.proc.poll()
                raise TimeoutError(
                    f"CDP {method} timed out after {timeout}s (chrome_rc={rc}, stderr={tail!r})"
                )
            ready, _, _ = select.select([self.rfd], [], [], min(rem, 0.2))
            if ready:
                chunk = os.read(self.rfd, 65536)
                if not chunk:
                    tail = self.stderr_tail()
                    rc = self.proc.poll()
                    raise EOFError(
                        f"Chrome closed CDP pipe unexpectedly (chrome_rc={rc}, stderr={tail!r})"
                    )
                self.rx_buf.extend(chunk)
            elif self.proc.poll() is not None:
                tail = self.stderr_tail()
                raise EOFError(
                    f"Chrome exited early with rc={self.proc.returncode} (stderr={tail!r})"
                )

    def eval_json(self, sid: str, expr: str) -> object:
        res = self.call(
            "Runtime.evaluate",
            {"expression": expr, "returnByValue": True, "awaitPromise": False},
            session_id=sid,
        )
        return res.get("result", {}).get("value")


def build_direct_opener() -> urllib.request.OpenerDirector:
    unverified = ssl.create_default_context()
    unverified.check_hostname = False
    unverified.verify_mode = ssl.CERT_NONE
    return urllib.request.build_opener(
        urllib.request.ProxyHandler({}),
        urllib.request.HTTPSHandler(context=unverified),
    )


def wait_http_ok(opener: urllib.request.OpenerDirector, url: str, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    last_err = ""
    while time.monotonic() < deadline:
        try:
            with opener.open(url, timeout=1.0) as resp:
                if resp.status == 200:
                    return
        except Exception as exc:  # noqa: BLE001
            last_err = str(exc)
        time.sleep(0.05)
    raise RuntimeError(f"Timed out waiting for {url}: {last_err}")


def fetch_tls_leaf_sha256(host: str, port: int) -> str:
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    with socket.create_connection((host, port), timeout=3.0) as raw:
        with ctx.wrap_socket(raw, server_hostname=host) as tls_sock:
            der = tls_sock.getpeercert(binary_form=True)
            if not der:
                raise RuntimeError("No peer TLS certificate returned")
            return hashlib.sha256(der).hexdigest()


def create_page_session(cdp: HttpsAwareCdpSession, url: str) -> str:
    target_id = cdp.call("Target.createTarget", {"url": "about:blank"}, timeout=25.0)["targetId"]
    sid = cdp.call(
        "Target.attachToTarget", {"targetId": target_id, "flatten": True}
    )["sessionId"]
    cdp.call("Page.enable", session_id=sid)
    cdp.call("Runtime.enable", session_id=sid)
    cdp.call("Page.navigate", {"url": url}, session_id=sid)
    return sid


def eval_await(cdp: HttpsAwareCdpSession, sid: str, expr: str, timeout: float = 15.0) -> object:
    res = cdp.call(
        "Runtime.evaluate",
        {"expression": expr, "returnByValue": True, "awaitPromise": True},
        session_id=sid,
        timeout=timeout,
    )
    if "exceptionDetails" in res:
        raise RuntimeError(f"Page JS exception: {res['exceptionDetails']}")
    return res.get("result", {}).get("value")


def wait_meeting_ready(cdp: HttpsAwareCdpSession, sid: str, timeout: float = 12.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        ready = cdp.eval_json(sid, "Boolean(window.__lunacastMeeting)")
        if ready is True:
            return
        time.sleep(0.05)
    raise RuntimeError("Timed out waiting for window.__lunacastMeeting")


def poll_snapshot(
    cdp: HttpsAwareCdpSession,
    sid: str,
    predicate,
    desc: str,
    timeout: float = 15.0,
) -> dict:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        snap = cdp.eval_json(
            sid, "window.__lunacastMeeting ? window.__lunacastMeeting.snapshot() : null"
        )
        last = snap
        if isinstance(snap, dict) and predicate(snap):
            return snap
        time.sleep(0.1)
    raise RuntimeError(f"Timed out waiting for {desc}; last snapshot={last}")


def verify_group_call(cdp: HttpsAwareCdpSession, web_port: int, access_code: str) -> None:
    """Six pages, three per transport, each publishing two camera layers."""
    users = [f"peer{i}" for i in range(6)]
    sessions = {}
    for i, uid in enumerate(users):
        sid = create_page_session(cdp, f"https://127.0.0.1:{web_port}/meeting.html?room=six&uid={uid}")
        sessions[uid] = sid
        wait_meeting_ready(cdp, sid)
        options = dict(room="six", uid=uid, mode="wt" if i % 2 == 0 else "ws",
                       videoMode="360p", accessCode=access_code)
        eval_await(cdp, sid, f"window.__lunacastMeeting.join({json.dumps(options)})")
    for i, (uid, sid) in enumerate(sessions.items()):
        expected = "WebTransport" if i % 2 == 0 else "WS QMUX-v1"
        snap = poll_snapshot(
            cdp, sid,
            lambda s: (
                s.get("transport") == expected
                and set(s.get("remoteParticipants", [])) == set(users) - {uid}
                and s["stats"]["decodedVideoFrames"] >= 5
                and s["stats"]["decodedAudioFrames"] >= 5
                and cdp.eval_json(
                    sid,
                    "Array.from(document.querySelectorAll('article[data-uid] .tile-sub'))"
                    ".filter(el => el.textContent.includes('×')).length",
                ) == 5
            ),
            f"{uid} discovering five peers and decoding AV via {expected}",
            timeout=20.0,
        )
        print(f"[PASS] {uid} {expected} decodedTiles=5 video={snap['stats']['decodedVideoFrames']} "
              f"audio={snap['stats']['decodedAudioFrames']}")
    for sid in sessions.values():
        eval_await(cdp, sid, "window.__lunacastMeeting.leave()")


def main(*, signing_seed: str | None = None) -> int:
    signal.signal(signal.SIGTERM, lambda _sig, _frm: sys.exit(143))

    chrome_bin = find_chrome_binary()
    if not chrome_bin:
        print("ERROR: Chrome/Chromium binary not found (set CHROME_BIN)", file=sys.stderr)
        return 1

    lunacast_bin = ROOT_DIR / "_build/native/release/build/cmd/lunacast/lunacast.exe"
    wasm_path = ROOT_DIR / "web/lunacast_wasm.wasm"
    if not lunacast_bin.exists() or not wasm_path.exists():
        print("ERROR: Build cmd/lunacast and web/lunacast_wasm.wasm first", file=sys.stderr)
        return 1

    remote = os.environ.get("LUNACAST_E2E_SFU_IP", "")
    if remote:
        if not ipaddress.IPv4Address(remote).is_private:
            raise ValueError("Use an isolated local SFU address")
        quic_port, admin_port = 4433, 8080
        web_port = int(os.environ.get("LUNACAST_E2E_WEB_PORT", "18743"))
        wss_port = int(os.environ.get("LUNACAST_E2E_WSS_PORT", "8443"))
        lan_ip = None
    else:
        quic_port, admin_port, web_port = pick_wildcard_free_ports()
        wss_port = 0
        lan_ip = detect_lan_ipv4()
    sfu_host = remote or "127.0.0.1"
    admin_url = f"http://{sfu_host}:{admin_port}"
    web_endpoints = [f"--wt-url=https://{sfu_host}:{quic_port}/moq"] if remote else [f"--quic-port={quic_port}"]
    if wss_port:
        web_endpoints.append(f"--ws-url=wss://{sfu_host}:{wss_port}/ws")
    alice_host = lan_ip or "127.0.0.1"
    sans = ["127.0.0.1", "localhost"]
    if lan_ip and lan_ip not in sans:
        sans.append(lan_ip)

    # Simulate Certbot / Let's Encrypt `live/` -> `archive/` symlink layout!
    tls_dir = Path(tempfile.mkdtemp(prefix="lunacast_e2e_tls_"))
    os.chmod(tls_dir, 0o700)
    archive_dir = tls_dir / "archive"
    live_dir = tls_dir / "live"
    archive_dir.mkdir(mode=0o700)
    live_dir.mkdir(mode=0o700)
    arch_cert1 = archive_dir / "fullchain1.pem"
    arch_key1 = archive_dir / "privkey1.pem"
    generate_openssl_self_signed(arch_cert1, arch_key1, sans)
    cert_file = live_dir / "fullchain.pem"
    key_file = live_dir / "privkey.pem"
    cert_file.symlink_to(arch_cert1)
    key_file.symlink_to(arch_key1)

    allowed_origins = [
        f"https://127.0.0.1:{web_port}",
        f"https://localhost:{web_port}",
        f"https://[::1]:{web_port}",
    ]
    if lan_ip:
        allowed_origins.append(f"https://{lan_ip}:{web_port}")

    ed_seed_hex = signing_seed or (os.environ["LUNACAST_AUTH_ED25519_SEED_HEX"] if remote else secrets.token_hex(32))
    pub_proc = subprocess.run(
        [str(lunacast_bin), "token", "--print-ed25519-pub"],
        env={"PATH": os.environ.get("PATH", ""), "LUNACAST_AUTH_ED25519_SEED_HEX": ed_seed_hex},
        capture_output=True,
        text=True,
        timeout=5,
        check=True,
    )
    ed_pub_hex = pub_proc.stdout.strip()
    access_code = secrets.token_hex(4)
    srv_env = os.environ.copy()
    srv_env.update(
        {
            "LUNACAST_CLUSTER_SECRET": secrets.token_hex(32),
            "LUNACAST_CERT_SEED": secrets.token_hex(32),
            "LUNACAST_ADMIN_TOKEN": secrets.token_hex(16),
            "LUNACAST_AUTH_JWT_ED25519_PUB": ed_pub_hex,
            "LUNACAST_AUTH_REQUIRED_ROOT": "room",
        }
    )

    sfu_log = tempfile.TemporaryFile(mode="w+", encoding="utf-8")
    web_log = tempfile.TemporaryFile(mode="w+", encoding="utf-8")

    sfu_proc = None if remote else subprocess.Popen(
        [
            str(lunacast_bin),
            "--role=standalone",
            "--workers=1",
            "--high-throughput",
            f"--listen=0.0.0.0:{quic_port}",
            f"--admin-http=127.0.0.1:{admin_port}",
            f"--allowed-origins={','.join(allowed_origins)}",
            "--auto-room-catalog=true",
        ],
        env=srv_env,
        stdout=sfu_log,
        stderr=subprocess.STDOUT,
        text=True,
    )

    web_env = os.environ.copy()
    web_env["LUNACAST_AUTH_ED25519_SEED_HEX"] = ed_seed_hex
    web_env["LUNACAST_MEETING_ACCESS_CODE"] = access_code
    state_file = tls_dir / "identity_ledger.json"
    web_proc = subprocess.Popen(
        [
            sys.executable,
            str(ROOT_DIR / "examples/meeting_dev_server.py"),
            "--host=127.0.0.1" if remote else "--host=0.0.0.0",
            f"--port={web_port}",
            f"--web-dir={ROOT_DIR / 'web'}",
            f"--lunacast-bin={lunacast_bin}",
            *web_endpoints,
            f"--admin-url={admin_url}",
            "--default-room=standup",
            "--tls-mode=https",
            f"--tls-cert={cert_file}",
            f"--tls-key={key_file}",
            f"--identity-state-file={state_file}",
        ],
        env=web_env,
        stdout=web_log,
        stderr=subprocess.STDOUT,
        text=True,
    )

    cdp: HttpsAwareCdpSession | None = None
    opener = build_direct_opener()
    try:
        wait_http_ok(opener, f"{admin_url}/readyz")
        wait_http_ok(opener, f"https://{alice_host}:{web_port}/api/config")
        wait_http_ok(opener, f"https://{alice_host}:{web_port}/meeting.html")
        wait_http_ok(opener, f"https://127.0.0.1:{web_port}/lunacast_wasm.wasm")

        quic_origins = [f"{sfu_host}:{quic_port}"]
        if lan_ip:
            quic_origins.append(f"{lan_ip}:{quic_port}")
        cdp = HttpsAwareCdpSession(chrome_bin, quic_origins)
        print(f"[INFO] {cdp.call('Browser.getVersion')['product']}, SFU={sfu_host}")

        alice_url = f"https://{alice_host}:{web_port}/meeting.html?room=standup&uid=alice"
        bob_url = f"https://127.0.0.1:{web_port}/meeting.html?room=standup&uid=bob"

        alice_sid = create_page_session(cdp, alice_url)
        wait_meeting_ready(cdp, alice_sid)
        # Offset Bob's page timeOrigin by >350ms (> 250ms hard_snap_us) to prove per-publisher SlewClock isolation!
        time.sleep(0.36)
        bob_sid = create_page_session(cdp, bob_url)
        wait_meeting_ready(cdp, bob_sid)

        # Record the actual SDK calls that submitted media tracks.
        for sid in [alice_sid, bob_sid]:
            eval_await(cdp, sid, """
                (async () => {
                  const {LunaCastSession} = await import('./lunacast_client.js');
                  const send = LunaCastSession.prototype.publishTrack;
                  window.publishedTrackNames = [];
                  LunaCastSession.prototype.publishTrack = async function(...args) {
                    const result = await send.apply(this, args);
                    window.publishedTrackNames.push(args[1]);
                    return result;
                  };
                })()
            """)

        # 1. Cross-transport LAN HTTPS WebTransport (`alice`, 1080p) <-> Same-Origin WSS Proxy (`bob`, 720p).
        eval_await(
            cdp,
            alice_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "alice", mode: "wt", videoMode: "1080p", accessCode: "{access_code}" }})',
        )
        eval_await(
            cdp,
            bob_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "bob", mode: "ws", videoMode: "720p", accessCode: "{access_code}" }})',
        )

        alice_av = poll_snapshot(
            cdp,
            alice_sid,
            lambda s: (
                s.get("joined")
                and s.get("transport") == "WebTransport"
                and "bob" in s.get("remoteParticipants", [])
                and s.get("stats", {}).get("decodedVideoFrames", 0) >= 2
                and s.get("stats", {}).get("decodedAudioFrames", 0) >= 2
            ),
            "Alice (LAN HTTPS WT) decoding Bob's video + Opus audio",
            timeout=15.0,
        )
        bob_av = poll_snapshot(
            cdp,
            bob_sid,
            lambda s: (
                s.get("joined")
                and s.get("transport") == "WS QMUX-v1"
                and "alice" in s.get("remoteParticipants", [])
                and s.get("stats", {}).get("decodedVideoFrames", 0) >= 2
                and s.get("stats", {}).get("decodedAudioFrames", 0) >= 2
            ),
            "Bob (Same-Origin WSS Proxy) decoding Alice's 1080p video + Opus audio",
            timeout=15.0,
        )
        print(
            f"[PASS] WebTransport <-> WSS {'native' if wss_port else 'proxy'} AV: "
            f"alice(decV={alice_av['stats']['decodedVideoFrames']}, decA={alice_av['stats']['decodedAudioFrames']}), "
            f"bob(decV={bob_av['stats']['decodedVideoFrames']}, decA={bob_av['stats']['decodedAudioFrames']})"
        )

        for sid, top in [(alice_sid, "video-1080p"), (bob_sid, "video-720p")]:
            names = cdp.eval_json(sid, "window.publishedTrackNames")
            if not {"video-360p", top}.issubset(names):
                raise RuntimeError(f"Missing Simulcast tracks for {top}")
            if not cdp.eval_json(sid, "performance.getEntriesByType('resource').some(r => r.name.endsWith('/lunacast_wasm.wasm'))"):
                raise RuntimeError("Missing Wasm-GC SDK request")
        print("[PASS] Wasm-GC SDK and Simulcast publication (360p+1080p, 360p+720p)")

        # 2. Dynamic 1080p Screen Share + `PUBLISH_DONE` unpublish across WT -> WSS.
        eval_await(cdp, alice_sid, "window.__lunacastMeeting.startScreenShare(true)")
        bob_scr = poll_snapshot(
            cdp,
            bob_sid,
            lambda s: (
                "alice" in s.get("remoteScreens", [])
                and s.get("stats", {}).get("decodedScreenFrames", 0) >= 1
            ),
            "Bob decoding Alice's 1080p screen share over WSS proxy",
            timeout=15.0,
        )
        print(
            f"[PASS] Dynamic 1080p Screen Share Decoded: "
            f"bob remoteScreens={bob_scr['remoteScreens']}, decScreen={bob_scr['stats']['decodedScreenFrames']}"
        )

        eval_await(cdp, alice_sid, "window.__lunacastMeeting.stopScreenShare()")
        bob_scr_gone = poll_snapshot(
            cdp,
            bob_sid,
            lambda s: len(s.get("remoteScreens", [])) == 0,
            "Bob removing Alice's screen share tile after PUBLISH_DONE",
            timeout=10.0,
        )
        print(f"[PASS] Screen Share Unpublish Cleanup: bob remoteScreens={bob_scr_gone['remoteScreens']}")

        # 3. Full empty-room destroy + Rejoin monotonic catalog recovery!
        eval_await(cdp, alice_sid, "window.__lunacastMeeting.leave()")
        poll_snapshot(
            cdp,
            bob_sid,
            lambda s: "alice" not in s.get("remoteParticipants", []),
            "Bob removing Alice after leave",
            timeout=10.0,
        )
        eval_await(cdp, bob_sid, "window.__lunacastMeeting.leave()")

        # Both participants rejoin the emptied room `standup` with RFC 9605 SFrame E2EE enabled!
        # 3a. Verify fail-closed key mismatch rejection (Bob uses wrong E2EE key -> 0 decoded frames, auth failures > 0).
        e2ee_secret = secrets.token_hex(24)
        eval_await(
            cdp,
            alice_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "alice", mode: "wt", videoMode: "720p", accessCode: "{access_code}", e2eeKey: "{e2ee_secret}" }})',
        )
        eval_await(
            cdp,
            bob_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "bob", mode: "wt", videoMode: "720p", accessCode: "{access_code}", e2eeKey: "wrong-passphrase" }})',
        )
        mismatch_bob = poll_snapshot(
            cdp,
            bob_sid,
            lambda s: (
                s.get("joined")
                and s.get("e2eeEnabled") is True
                and s.get("e2eeScheme") == "sframe-rfc9605"
                and s.get("stats", {}).get("e2eeAuthFailures", 0) >= 2
                and s.get("stats", {}).get("decodedVideoFrames", 0) == 0
                and s.get("stats", {}).get("decodedAudioFrames", 0) == 0
            ),
            "Bob rejecting Alice's RFC 9605 SFrame ciphertext under mismatched passphrase (0 frames leaked)",
            timeout=15.0,
        )
        print(
            f"[PASS] SFrame E2EE Key Mismatch Rejection: bob authFailures={mismatch_bob['stats']['e2eeAuthFailures']}, "
            f"decV={mismatch_bob['stats']['decodedVideoFrames']}, decA={mismatch_bob['stats']['decodedAudioFrames']}"
        )

        # 3b. Verify bidirectional cleartext downgrade protection: Bob joins WITHOUT `e2eeKey` while Alice uses SFrame.
        #     Bob drops Alice's SFrame tracks cleanly (`e2eeAuthFailures >= 2`, 0 decoded frames), AND Alice rejects
        #     Bob's unencrypted cleartext tracks (`e2eeAuthFailures` increments, 0 Bob frames decoded)!
        alice_fail_before = eval_await(cdp, alice_sid, "window.__lunacastMeeting.snapshot()")["stats"]["e2eeAuthFailures"]
        eval_await(cdp, bob_sid, "window.__lunacastMeeting.leave()")
        eval_await(
            cdp,
            bob_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "bob", mode: "wt", videoMode: "720p", accessCode: "{access_code}", e2eeKey: "" }})',
        )
        cleartext_bob = poll_snapshot(
            cdp,
            bob_sid,
            lambda s: (
                s.get("joined")
                and s.get("e2eeEnabled") is False
                and s.get("stats", {}).get("e2eeAuthFailures", 0) >= 2
                and s.get("stats", {}).get("decodedVideoFrames", 0) == 0
                and s.get("stats", {}).get("decodedAudioFrames", 0) == 0
            ),
            "Unencrypted Bob dropping Alice's SFrame tracks without feeding ciphertext into WebCodecs",
            timeout=15.0,
        )
        downgrade_alice = poll_snapshot(
            cdp,
            alice_sid,
            lambda s: (
                s.get("joined")
                and s.get("e2eeEnabled") is True
                and s.get("stats", {}).get("e2eeAuthFailures", 0) > alice_fail_before
                and s.get("stats", {}).get("decodedVideoFrames", 0) == 0
                and s.get("stats", {}).get("decodedAudioFrames", 0) == 0
            ),
            "SFrame-enabled Alice rejecting Bob's unencrypted cleartext downgrade tracks",
            timeout=15.0,
        )
        print(
            f"[PASS] SFrame Bidirectional Downgrade Rejection: bobDrop={cleartext_bob['stats']['e2eeAuthFailures']}, "
            f"aliceReject={downgrade_alice['stats']['e2eeAuthFailures'] - alice_fail_before}"
        )

        # 3c. Now Bob rejoins with the matching E2EE passphrase -> full bidirectional RFC 9605 SFrame AV decode!
        eval_await(cdp, bob_sid, "window.__lunacastMeeting.leave()")
        eval_await(
            cdp,
            bob_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "bob", mode: "wt", videoMode: "720p", accessCode: "{access_code}", e2eeKey: "{e2ee_secret}" }})',
        )
        rejoin_bob = poll_snapshot(
            cdp,
            bob_sid,
            lambda s: (
                s.get("joined")
                and s.get("e2eeEnabled") is True
                and s.get("e2eeScheme") == "sframe-rfc9605"
                and s.get("e2eeCipherSuite") == "AES_128_GCM_SHA256_128"
                and "alice" in s.get("remoteParticipants", [])
                and s.get("stats", {}).get("e2eeEncryptedFrames", 0) >= 4
                and s.get("stats", {}).get("e2eeDecryptedFrames", 0) >= 4
                and s.get("stats", {}).get("e2eeAuthFailures", 0) == 0
                and s.get("stats", {}).get("decodedVideoFrames", 0) >= 2
                and s.get("stats", {}).get("decodedAudioFrames", 0) >= 2
            ),
            "Bob rediscovering & RFC 9605 SFrame decrypting Alice's AV after empty-room rejoin",
            timeout=15.0,
        )
        rejoin_alice = poll_snapshot(
            cdp,
            alice_sid,
            lambda s: (
                s.get("joined")
                and s.get("e2eeEnabled") is True
                and s.get("e2eeScheme") == "sframe-rfc9605"
                and s.get("e2eeFingerprint") == rejoin_bob.get("e2eeFingerprint")
                and s.get("stats", {}).get("e2eeDecryptedFrames", 0) >= 2
            ),
            "Alice confirming matching SFrame fingerprint & decrypting Bob's AV",
            timeout=15.0,
        )
        print(
            f"[PASS] Empty-Room Rejoin + RFC 9605 SFrame ({rejoin_bob['e2eeCipherSuite']}): "
            f"enc={rejoin_bob['stats']['e2eeEncryptedFrames']}, "
            f"dec={rejoin_bob['stats']['e2eeDecryptedFrames']}, decV={rejoin_bob['stats']['decodedVideoFrames']}, "
            f"aliceDec={rejoin_alice['stats']['e2eeDecryptedFrames']}"
        )

        if remote:
            for sid in [alice_sid, bob_sid]:
                eval_await(cdp, sid, "window.__lunacastMeeting.rotateE2eeRatchet()")
            for sid in [alice_sid, bob_sid]:
                start = cdp.eval_json(sid, "window.__lunacastMeeting.snapshot().stats.e2eeDecryptedFrames")
                poll_snapshot(
                    cdp, sid,
                    lambda s: s["e2eeEpoch"] == 1 and s["stats"]["e2eeDecryptedFrames"] >= start + 5,
                    "continued SFrame decryption after ratchet",
                )
            print("[PASS] SFrame epoch 1 ratchet and continued bidirectional decryption")
            for sid in [alice_sid, bob_sid]:
                eval_await(cdp, sid, "window.__lunacastMeeting.leave()")
            verify_group_call(cdp, web_port, access_code)

        # 4. Zero-downtime TLS certificate hot-reload via Let's Encrypt `live/` symlink retargeting!
        fp_before = fetch_tls_leaf_sha256("127.0.0.1", web_port)
        prev_cert_mtime_ns = arch_cert1.stat().st_mtime_ns
        prev_key_mtime_ns = arch_key1.stat().st_mtime_ns
        arch_cert2 = archive_dir / "fullchain2.pem"
        arch_key2 = archive_dir / "privkey2.pem"
        generate_openssl_self_signed(arch_cert2, arch_key2, ["localhost", "127.0.0.1"])
        bumped_ns = max(time.time_ns(), prev_cert_mtime_ns, prev_key_mtime_ns) + 1_000_000_000
        os.utime(arch_key2, ns=(bumped_ns, bumped_ns))
        os.utime(arch_cert2, ns=(bumped_ns, bumped_ns))
        key_link_tmp = live_dir / "privkey.pem.next"
        cert_link_tmp = live_dir / "fullchain.pem.next"
        key_link_tmp.symlink_to(arch_key2)
        cert_link_tmp.symlink_to(arch_cert2)
        os.replace(key_link_tmp, key_file)
        os.replace(cert_link_tmp, cert_file)
        fp_after = fetch_tls_leaf_sha256("127.0.0.1", web_port)
        if fp_before == fp_after:
            raise RuntimeError(f"TLS hot-reload did not pick up renewed certificate ({fp_before})")
        print(f"[PASS] Zero-Downtime TLS Cert Hot-Reload: {fp_before[:12]}... -> {fp_after[:12]}...")

        print("CHROME_MEETING_E2E_OK")
        return 0
    except Exception:
        if cdp is not None:
            for name, sid in [("alice", locals().get("alice_sid")), ("bob", locals().get("bob_sid"))]:
                if sid:
                    try:
                        err_txt = cdp.eval_json(
                            sid, "document.getElementById('lobbyError')?.textContent || ''"
                        )
                        log_txt = cdp.eval_json(sid, "document.getElementById('log')?.textContent || ''")
                        snap = cdp.eval_json(
                            sid, "window.__lunacastMeeting ? window.__lunacastMeeting.snapshot() : null"
                        )
                        print(
                            f"\n--- {name} snapshot ---\n{snap}\n--- {name} lobbyError ---\n{err_txt}\n--- {name} log ---\n{log_txt}",
                            file=sys.stderr,
                        )
                    except Exception:  # noqa: BLE001
                        pass
        for label, fobj in [("sfu", sfu_log), ("web", web_log)]:
            try:
                fobj.seek(0)
                out = fobj.read()
                if out:
                    print(f"\n--- {label} server output ---\n{out[-4000:]}", file=sys.stderr)
            except Exception:  # noqa: BLE001
                pass
        raise
    finally:
        if cdp is not None:
            cdp.close()
        terminate_proc(web_proc)
        if sfu_proc is not None:
            terminate_proc(sfu_proc)
        sfu_log.close()
        web_log.close()
        shutil.rmtree(tls_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
