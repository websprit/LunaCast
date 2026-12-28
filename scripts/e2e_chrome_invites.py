"""Invitation regression with fake media. An opt-in deployed call uses normal browser TLS."""
from __future__ import annotations

from contextlib import ExitStack
import argparse
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import re
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlsplit

from e2e_chrome_meeting import (
    ROOT_DIR, HttpsAwareCdpSession, build_direct_opener, create_page_session,
    eval_await, find_chrome_binary, generate_openssl_self_signed, terminate_proc, wait_http_ok,
)
from meeting_dev_server import MeetingDevHandler

sys.path.insert(0, str(ROOT_DIR / "deploy/meeting"))
from issuer import Application, Store  # noqa: E402
from manage import kick  # noqa: E402

BINARY = ROOT_DIR / "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class TestPortal(MeetingDevHandler):
    """Borrow only the local test fixture's static files and WS bridge."""
    def __init__(self, conn, addr, server):
        web = ROOT_DIR / "web"
        app = server.application
        super().__init__(
            conn, addr, server, directory=str(web), web_root=web, scheme="https",
            listen_port=server.server_port, lunacast_bin="", static_wt_url="", static_ws_url="",
            quic_port=4433, admin_url="", upstream_ws_addr=("127.0.0.1", server.ws_port),
            cert_cache=None, default_room="", allowed_hosts={app.host}, allowed_origins={app.origin},
            csp_connect_src=f"'self' wss://{app.host} {app.audience}", access_code="",
        )

    def api(self):
        def response(status, headers):
            self.send_response(int(status.split()[0]))
            for k, v in headers:
                self.send_header(k, v)
            self.end_headers()
        env = {
            "wsgi.url_scheme": "https", "wsgi.input": self.rfile,
            "HTTP_HOST": self.headers["Host"], "REQUEST_METHOD": self.command,
            "PATH_INFO": self.path, "CONTENT_TYPE": self.headers.get("Content-Type", ""),
            "CONTENT_LENGTH": self.headers.get("Content-Length", ""),
        }
        if "Origin" in self.headers:
            env["HTTP_ORIGIN"] = self.headers["Origin"]
        for data in self.server.application(env, response):
            self.wfile.write(data)

    def do_GET(self):
        if self.path == "/api/config":
            self.api()
        elif self.path == "/ws":
            self._proxy_websocket()
        else:
            self.send_head_and_copy()

    def send_head_and_copy(self):
        with_file = self.send_head()
        if with_file:
            with with_file:
                self.copyfile(with_file, self.wfile)

    do_POST = api


def deployed_site(site):
    url = urlsplit(site)
    if (not url.hostname or not re.fullmatch(r"[a-z0-9.-]+", url.hostname)
            or site != "https://" + url.hostname + url.path
            or not re.fullmatch(r"(?:/[A-Za-z0-9_-]+)*(?:/meeting\.html|/)?", url.path)):
        raise ValueError("Expected a canonical HTTPS portal without query or fragment")
    origin = "https://" + url.hostname
    entry = url.path if url.path not in ("", "/") else "/meeting.html"
    if not entry.endswith(("/", "/meeting.html")):
        entry += "/"
    return origin, origin + entry


def deployed_call(site, room, mode, wait_for_revocation, peer_site=None, both_presenters=False):
    """Only pass short-lived testing invitations via stdin. Never store media or tokens."""
    first_origin, first_page = deployed_site(site)
    second_origin, second_page = deployed_site(peer_site or site)
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,32}", room):
        raise ValueError("Expected a test room")
    key, first_code, second_code = (sys.stdin.readline().strip() for _ in range(3))
    if not re.fullmatch(r"[a-f0-9]{64}", key) or not all(
            re.fullmatch(r"[A-Za-z0-9_-]{43}", value) for value in (first_code, second_code)):
        raise ValueError("Supply a test media key, alice invitation and bob invitation on three lines")
    chrome = HttpsAwareCdpSession(find_chrome_binary(), [], trusted_https=True)
    try:
        for origin in {first_origin, second_origin}:
            chrome.call("Browser.grantPermissions", {
                "origin": origin, "permissions": ["audioCapture", "videoCapture"],
            })

        def wait(sid, condition, step, *, expect_disconnect=False):
            until = time.monotonic() + 40
            while time.monotonic() < until:
                if chrome.eval_json(sid, "Boolean(" + condition + ")"):
                    return
                if not expect_disconnect and chrome.eval_json(
                    sid, "document.querySelector('#lobbyError')?.hidden === false"
                ):
                    detail = chrome.eval_json(sid, "document.querySelector('#lobbyError').textContent")
                    detail = re.sub(r"[A-Za-z0-9._-]{32,}", "[redacted]", str(detail))[:180]
                    raise RuntimeError("Lobby rejected " + step + " (" + detail + ")")
                time.sleep(0.15)
            info = chrome.eval_json(sid, """({
                transport: document.querySelector('#badgeTransport')?.textContent,
                busy: document.querySelector('#btnJoin')?.disabled,
                joined: document.querySelector('#meetingPanel')?.hidden === false,
                devices: window.captureState,
                decoded: window.decodedFrames,
                visibility: document.visibilityState,
                events: document.querySelector('#log')?.textContent.slice(0, 500),
            })""")
            detail = re.sub(r"[A-Za-z0-9._-]{32,}", "[redacted]", str(info))
            raise RuntimeError("Timed out waiting for " + step + ". " + detail)

        def join(page, uid, code, transport):
            sid = create_page_session(chrome, page + f"?room={room}&uid={uid}")
            wait(sid, "document.querySelector('#btnJoin')?.disabled === false", "verified configuration")
            chrome.call("Page.bringToFront", session_id=sid)
            if not eval_await(chrome, sid, """(() => {
                window.el = id => document.getElementById(id);
                // The UI counts received objects before decryption. Require
                // real WebCodecs output too, without retaining media frames.
                window.decodedFrames = {AudioDecoder: 0, VideoDecoder: 0};
                for (const name of Object.keys(window.decodedFrames)) {
                    window[name] = class extends window[name] {
                        constructor(init) {
                            super({...init, output(frame) {
                                window.decodedFrames[name]++;
                                init.output(frame);
                            }});
                        }
                    };
                }
                const capture = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
                navigator.mediaDevices.getUserMedia = async options => {
                    window.captureState = "pending";
                    try {
                        const stream = await capture(options);
                        window.captureState = "ready";
                        return stream;
                    } catch (error) {
                        window.captureState = error.name;
                        throw error;
                    }
                };
                return isSecureContext && !window.__lunacastMeeting && location.origin + location.pathname;
            })()""") == page:
                raise RuntimeError("Insecure or redirected portal")
            try:
                eval_await(chrome, sid, f"""(() => {{
                  if (location.origin + location.pathname !== {json.dumps(page)}) return;
                  el('accessCodeInput').value = {json.dumps(code)};
                  el('e2eeKeyInput').value = {json.dumps(key)};
                  el('transportSelect').value = {json.dumps(transport)};
                  el('videoModeSelect').value = "360p";
                  el('joinForm').requestSubmit();
                }})()""")
            except Exception:
                raise RuntimeError("Invitation submission failed") from None
            wait(sid, "!el('meetingPanel').hidden && !el('badgeE2ee').hidden && !el('accessCodeInput').value",
                 uid + " encrypted join")
            return sid

        alice = join(first_page, "alice", first_code, mode)
        bob = join(second_page, "bob", second_code, "ws")
        receiving = ("Number(el('statVideoRx').textContent) > 0 && Number(el('statAudioRx').textContent) > 0"
                     " && window.decodedFrames.VideoDecoder > 0 && window.decodedFrames.AudioDecoder > 0")
        wait(bob, receiving, "encrypted media from alice")
        if both_presenters:
            wait(alice, receiving, "encrypted media from bob")
            print("CHROME_BIDIRECTIONAL_INVITES_OK")
        elif not chrome.eval_json(bob, """el('btnToggleScreen').hidden && el('localTile').hidden &&
                window.captureState === undefined && !el('localVideo').srcObject"""):
            raise RuntimeError("Viewer unexpectedly requested media or has publishing controls")
        for sid, role in [(alice, "presenter"), (bob, "second presenter" if both_presenters else "viewer")]:
            wt = chrome.eval_json(sid, "el('badgeTransport').textContent.startsWith('WebTransport')")
            print(role, "WebTransport" if wt else "WSS", chrome.eval_json(sid, "window.decodedFrames"))
        if wait_for_revocation:
            # The operator uses a separate SSH session. No administrative
            # credential or control endpoint belongs in the browser.
            print("CHROME_READY_FOR_REVOCATION", flush=True)
            for sid, uid, code, page in [(alice, "alice", first_code, first_page),
                                         (bob, "bob", second_code, second_page)]:
                wait(sid, """el('meetingPanel').hidden && !el('lobbyError').hidden &&
                     !el('localVideo').srcObject""", uid + " removal", expect_disconnect=True)
                try:
                    denied = eval_await(chrome, sid, f"""(async () => {{
                        if (location.origin + location.pathname !== {json.dumps(page)}) return false;
                        const response = await fetch(new URL("./api/token", location.href), {{
                            method: "POST", mode: "same-origin", credentials: "omit", redirect: "error", cache: "no-store",
                            headers: {{"Content-Type": "application/json"}},
                            body: JSON.stringify({{room: {json.dumps(room)}, uid: {json.dumps(uid)},
                                                 accessCode: {json.dumps(code)}}}),
                        }});
                        return response.status === 403 && !(await response.json()).token;
                    }})()""")
                except Exception:
                    raise RuntimeError("Could not check revoked invitation") from None
                if not denied:
                    raise RuntimeError("Expected a 403 for the revoked invitation")
            print("CHROME_DEPLOYED_REVOCATION_OK")
        else:
            for sid in (alice, bob):
                chrome.eval_json(sid, "el('btnLeave').click()")
                wait(sid, "el('meetingPanel').hidden", "leave")
        print("CHROME_DEPLOYED_ENCRYPTED_AV_OK")
    finally:
        chrome.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--site")
    parser.add_argument("--peer-site", help="Optional second HTTPS portal for bob, including its path")
    parser.add_argument("--both-presenters", action="store_true",
                        help="Use two presenter invitations and require encrypted media in both directions")
    parser.add_argument("--room")
    parser.add_argument("--mode", choices=("auto", "ws", "wt"), default="auto")
    parser.add_argument("--wait-for-revocation", action="store_true",
                        help="On --site wait for the operator to revoke alice in a disposable protected room")
    parser.add_argument("--realtime-renewal", action="store_true",
                        help="Let both local clients renew their 10-minute tickets on the real timer")
    args = parser.parse_args()
    if args.site:
        if not args.room:
            parser.error("Specify a disposable --room on --site")
        return deployed_call(args.site, args.room, args.mode, args.wait_for_revocation,
                             args.peer_site, args.both_presenters)
    if args.wait_for_revocation or args.peer_site or args.both_presenters:
        parser.error("Deployed call options require --site")
    with ExitStack() as stack:
        temp = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        seed = temp / "signing"
        seed.write_text(secrets.token_hex(32))
        seed.chmod(0o600)
        pub = subprocess.check_output(
            [BINARY, "token", "--print-ed25519-pub", f"--secret-file={seed}"], env={}, text=True,
        ).strip()
        admin, admin_port = secrets.token_hex(32), free_port()
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), TestPortal))
        server.ws_port = free_port()
        origin = f"https://127.0.0.1:{server.server_port}"
        store = Store(temp / "members.db")
        store.initialize()
        key = store.create("team")
        presenter = store.invite("team", "alice", "presenter")
        viewer = store.invite("team", "bob", "viewer")
        server.application = Application(store, origin, BINARY, seed)
        cert, tls_key = temp / "cert.pem", temp / "tls.key"
        generate_openssl_self_signed(cert, tls_key, ["127.0.0.1"])
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, tls_key)
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        journal = temp / "journal"
        journal.write_bytes(b"lunacast-revocations-v1\n")
        proc = subprocess.Popen([
            BINARY, "--role=standalone", "--workers=1", "--listen=127.0.0.1:0",
            f"--admin-http=127.0.0.1:{admin_port}", f"--ws-listen=127.0.0.1:{server.ws_port}",
            "--auto-room-catalog=true", f"--revocation-file={journal}",
            f"--allowed-origins={origin}", "--require-origin=true", "--auth-required-root=room",
            f"--auth-issuer={origin}", f"--auth-audience={server.application.audience}",
            "--drain-grace-ms=100",
        ], env={"LUNACAST_ADMIN_TOKEN": admin, "LUNACAST_AUTH_JWT_ED25519_PUB": pub},
            stdout=subprocess.DEVNULL)
        stack.callback(terminate_proc, proc)
        wait_http_ok(build_direct_opener(), f"http://127.0.0.1:{admin_port}/readyz")
        chrome = HttpsAwareCdpSession(find_chrome_binary(), [])
        stack.callback(chrome.close)
        # Require both fake devices. The synthetic audio fallback has no track
        # whose enabled and readyState properties can be verified on renewal.
        chrome.call("Browser.grantPermissions", {
            "origin": origin, "permissions": ["audioCapture", "videoCapture"],
        })
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)

        def wait(sid, cond, timeout=12):
            until = time.monotonic() + timeout
            while time.monotonic() < until:
                if chrome.eval_json(sid, f"Boolean({cond})"):
                    return
                time.sleep(0.05)
            message = chrome.eval_json(sid, "document.getElementById('lobbyError')?.textContent")
            raise RuntimeError(f"Timeout waiting for {cond}. Lobby message {message}")

        def lobby(uid):
            url = origin + f"/meeting.html?room=team&uid={uid}&wt=untrusted&code=ignored#e2ee=ignored"
            sid = create_page_session(chrome, url)
            wait(sid, "document.getElementById('btnJoin')?.disabled === false")
            clean = eval_await(chrome, sid, """(() => {
              window.el = id => document.getElementById(id);
              window.captured = 0;
              const getMedia = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
              navigator.mediaDevices.getUserMedia = (...args) => { captured++; return getMedia(...args); };
              const timer = window.setTimeout.bind(window);
              window.renewCount = 0;
              window.setTimeout = (cb, ms, ...args) => {
                if (ms > 510000 && ms <= 540000) {
                  window.renew = cb;
                  window.renewCount++;
                }
                return timer(cb, ms, ...args);
              };
              el("transportSelect").value = "ws";
              el("videoModeSelect").value = "360p";
              return !window.__lunacastMeeting && !location.hash && !location.search.includes("code") &&
                !location.search.includes("wt") && !el("accessCodeInput").value && !el("e2eeKeyInput").value;
            })()""")
            assert clean, "production page enabled debug controls or imported URL secrets"
            return sid

        def submit(sid, invitation, media_key):
            eval_await(chrome, sid, f"""(() => {{
              el("accessCodeInput").value = {json.dumps(invitation)};
              el("e2eeKeyInput").value = {json.dumps(media_key)};
              el("joinForm").requestSubmit();
            }})()""")

        alice, bob = lobby("alice"), lobby("bob")
        # A different member's code must fail even with the correct shared key.
        for code, media_key in [(viewer, key), (presenter, ""), (presenter, "0" * 64)]:
            submit(alice, code, media_key)
            wait(alice, "!el('btnJoin').disabled && !el('lobbyError').hidden")
            assert chrome.eval_json(alice, "captured === 0 && el('meetingPanel').hidden")
        submit(alice, presenter, key)
        wait(alice, "window.renew && captured > 0 && !el('badgeE2ee').hidden")
        submit(bob, viewer, key)
        wait(bob, "window.renew && Number(el('statVideoRx').textContent) > 0")
        assert chrome.eval_json(bob, "captured === 0 && el('btnToggleScreen').hidden && el('localTile').hidden")
        assert chrome.eval_json(alice, "el('btnRotateE2eeRatchet').hidden && !el('e2eeKeyInput').value")
        # In CI invoke just the scheduled callback. Exercise wall time on demand.
        eval_await(chrome, alice, """(() => {
          window.beforeRenewal = el("localVideo").srcObject;
          el("btnToggleMic").click(); el("btnToggleCam").click();
        })()""")
        if args.realtime_renewal:
            print("Waiting for normal renewal on both clients", flush=True)
            wait(alice, "window.renewCount >= 2 && !el('meetingPanel').hidden", 610)
            wait(bob, "window.renewCount >= 2 && !el('meetingPanel').hidden", 40)
        else:
            chrome.eval_json(alice, "window.renew()")
            wait(alice, "window.renewCount >= 2 && !el('meetingPanel').hidden")
        assert chrome.eval_json(alice, """["btnToggleMic","btnToggleCam"].every(
            id => el(id).getAttribute("aria-pressed") === "false")""")
        # A muted button alone does not establish the privacy of new tracks.
        tracks = chrome.eval_json(alice, """(() => {
            const stream = el("localVideo").srcObject;
            window.afterRenewal = stream;
            const describe = s => s?.getTracks().map(t => [t.kind, t.readyState, t.enabled]) || [];
            return {old: describe(beforeRenewal), current: describe(stream), same: stream === beforeRenewal};
        })()""")
        assert not tracks["same"] and all(t[1] == "ended" for t in tracks["old"]), tracks
        assert sorted(tracks["current"]) == [["audio", "live", False], ["video", "live", False]], tracks
        assert chrome.eval_json(bob, "captured === 0 && !el('localVideo').srcObject")
        store.revoke("team", "alice")
        # A pending kick must already deny the next authorization.
        chrome.eval_json(bob, "window.renew()")
        wait(bob, "!el('lobbyError').hidden && el('meetingPanel').hidden")
        assert store.flush(lambda *args: kick(*args, admin, admin_port)) == 0
        wait(alice, "el('meetingPanel').hidden")
        assert chrome.eval_json(alice, """!el("localVideo").srcObject &&
            afterRenewal.getTracks().every(track => track.readyState === "ended")""")
        print("CHROME_INVITATIONS_OK")


if __name__ == "__main__":
    main()
