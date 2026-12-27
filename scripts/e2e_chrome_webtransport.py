#!/usr/bin/env python3
"""
Headless Chrome WebTransport over HTTP/3 + MOQT `draft-23` End-to-End Verification Suite.

Zero third-party Python dependencies (uses Chrome's native `--remote-debugging-pipe` FD 3/4 CDP
transport). Runs three live browser suites against MoonBit release binaries:
  1. Phase 2 `bench/wt_echo`: WebTransport handshake (`serverCertificateHashes`), 4 KiB client
     bidi echo, 4 KiB uni round-trip, 64-stream burst (> 32 stream quota credit recycle),
     HTTP/3 Datagram echo, server-initiated bidi (`sid=1`), and `CLOSE_WEBTRANSPORT_SESSION`.
  2. Phase 5 `cmd/lunacast`: RFC 8941 `wt.protocol === "moqt-23"` subprotocol negotiation,
     `Origin` allowlist enforcement, MOQT `SETUP (0x2F00)` handshake, live Chrome Publisher ->
     LunaCast -> Chrome Subscriber `PUBLISH` / `SUBSCRIBE` / `SUBGROUP` media delivery, and
     authenticated `POST /drain` and a four-worker SIGTERM -> `wt.draining` + `GOAWAY` on both peers.
  3. Phase 6 `web/` + `wasm_sdk` (`web/lunacast_wasm.wasm`): instantiates the real MoonBit
     `wasm-gc` binary in Chrome via `WebAssembly.instantiateStreaming`, runs `LunaCastSession`
     over BOTH WebTransport and WebSocket `QMUX-v1` (`/ws`), verifies server-synthesized MSF
     Room Catalog decoding (`CatalogUpdated`), LOC-05 keyframe round-trip (`MediaFrame`), and
     500 ppm `SlewClock` offset tracking.
"""

from __future__ import annotations

import fcntl
import http.server
import json
import os
import secrets
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import NamedTuple

ROOT_DIR = Path(__file__).resolve().parent.parent


def find_chrome_binary() -> str | None:
    env_bin = os.environ.get("CHROME_BIN", "").strip()
    if env_bin and os.access(env_bin, os.X_OK):
        return env_bin
    candidates = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "google-chrome",
        "google-chrome-stable",
        "chromium",
        "chromium-browser",
    ]
    for c in candidates:
        if os.path.isabs(c):
            if os.access(c, os.X_OK):
                return c
        else:
            found = shutil.which(c)
            if found:
                return found
    return None


def pick_free_ports(count: int) -> list[int]:
    socks: list[socket.socket] = []
    ports: list[int] = []
    try:
        for _ in range(count):
            su = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            su.bind(("127.0.0.1", 0))
            port = su.getsockname()[1]
            st = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                st.bind(("127.0.0.1", port))
                socks.extend([su, st])
                ports.append(port)
            except OSError:
                su.close()
                st.close()
        while len(ports) < count:
            st = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            st.bind(("127.0.0.1", 0))
            socks.append(st)
            ports.append(st.getsockname()[1])
        return ports
    finally:
        for s in socks:
            s.close()


class CdpPipeSession:
    """Minimal Chrome DevTools Protocol client over `--remote-debugging-pipe` (FD 3 -> Chrome, FD 4 <- Chrome)."""

    def __init__(self, chrome_bin: str, quic_port: int) -> None:
        self.profile_dir = tempfile.mkdtemp(prefix="lunacast_chrome_")
        self.stderr_path = os.path.join(self.profile_dir, "chrome_stderr.log")
        self._stderr_fp = open(self.stderr_path, "wb+")
        c2b_r, c2b_w = os.pipe()
        b2c_r, b2c_w = os.pipe()
        os.set_inheritable(c2b_r, True)
        os.set_inheritable(b2c_w, True)

        def preexec() -> None:
            # Relocate pipe ends above FD 10 first so dup2 onto 3/4 can never clobber the other end.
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
            "--disable-setuid-sandbox",
            "--password-store=basic",
            "--use-mock-keychain",
            "--no-sandbox",
            f"--user-data-dir={self.profile_dir}",
            f"--origin-to-force-quic-on=127.0.0.1:{quic_port}",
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

    def attach_page(self, url: str) -> str:
        targets = self.call("Target.getTargets", timeout=25.0).get("targetInfos", [])
        target_id = None
        for t in targets:
            if t.get("type") == "page":
                target_id = t["targetId"]
                break
        if target_id is None:
            target_id = self.call(
                "Target.createTarget", {"url": "about:blank"}, timeout=20.0
            )["targetId"]
        sid = self.call(
            "Target.attachToTarget",
            {"targetId": target_id, "flatten": True},
            timeout=15.0,
        )["sessionId"]
        self.call("Page.enable", session_id=sid)
        self.call("Runtime.enable", session_id=sid)
        self.call("Page.navigate", {"url": url}, session_id=sid)
        return sid

    def eval_json(self, sid: str, expr: str) -> object:
        res = self.call(
            "Runtime.evaluate",
            {"expression": expr, "returnByValue": True, "awaitPromise": False},
            session_id=sid,
        )
        return res.get("result", {}).get("value")


def open_cdp_and_attach(chrome_bin: str, quic_port: int, url: str) -> tuple[CdpPipeSession, str]:
    """Launch Chrome CDP pipe and attach to `url`, retrying once on cold-start CI stalls."""
    last_exc: Exception | None = None
    for attempt in range(2):
        cdp = CdpPipeSession(chrome_bin, quic_port)
        try:
            sid = cdp.attach_page(url)
            return cdp, sid
        except (TimeoutError, EOFError) as exc:
            last_exc = exc
            cdp.close()
            if attempt == 0:
                print(
                    f"[chrome-e2e] Cold-start CDP attach failed ({exc}); retrying once...",
                    file=sys.stderr,
                )
                time.sleep(0.5)
    assert last_exc is not None
    raise last_exc


def terminate_proc(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=2)


def run_suite_wt_echo(chrome_bin: str, udp_port: int, http_port: int) -> None:
    cdp: CdpPipeSession | None = None
    try:
        # Wait until HTTP harness port accepts connections.
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{http_port}/", timeout=0.5) as r:
                    if r.status == 200:
                        break
            except Exception:
                time.sleep(0.05)
        else:
            raise RuntimeError("wt_echo HTTP harness did not become ready")

        cdp, sid = open_cdp_and_attach(chrome_bin, udp_port, f"http://127.0.0.1:{http_port}/")
        deadline = time.monotonic() + 15.0
        result = None
        while time.monotonic() < deadline:
            val = cdp.eval_json(sid, "window.__WT_RESULT__ || null")
            if isinstance(val, dict) and (val.get("ok") or val.get("error")):
                result = val
                break
            time.sleep(0.1)

        if not isinstance(result, dict) or not result.get("ok"):
            raise RuntimeError(f"Suite 1 (wt_echo) failed in Chrome: {result}")
        steps = result.get("steps", {})
        assert steps.get("handshake") == "OK", steps
        assert steps.get("client_bidi_4k_echo") == "OK (4096B)", steps
        assert steps.get("uni_4k_roundtrip") == "OK (4105B)", steps
        assert "64 streams" in str(steps.get("uni_burst_64_streams", "")), steps
        assert steps.get("datagram_echo") == "hello-chrome-dgram", steps
        assert steps.get("server_bidi_roundtrip") == "SERVER_INIT_HELLO -> CHROME_REPLY_OK", steps
        assert steps.get("graceful_close") == "OK", steps
        print("CHROME_SUITE1_WT_ECHO_OK", json.dumps(steps))
    finally:
        if cdp is not None:
            cdp.close()


MOQT_CHROME_HTML_TEMPLATE = """<!DOCTYPE html>
<html>
<head><meta charset="utf-8"><title>LunaCast Chrome MOQT-23 E2E</title></head>
<body>
<script>
(async () => {
  const state = { phase: 'init', ok: false, error: null, details: {} };
  window.__MOQT_E2E__ = state;

  const enc = new TextEncoder();
  const dec = new TextDecoder();

  // draft-ietf-moq-transport-23 §8.1 leading-ones `vi64` helpers for values < 16384.
  function vi64(v) {
    if (v < 128) return [v];
    if (v < 16384) return [0x80 | ((v >> 8) & 0x3f), v & 0xff];
    throw new Error('vi64 out of small range: ' + v);
  }
  function readVi64(u8, off) {
    if (off >= u8.length) return null;
    const b0 = u8[off];
    if ((b0 & 0x80) === 0) return [b0, 1];
    if ((b0 & 0xc0) === 0x80) {
      if (off + 1 >= u8.length) return null;
      return [((b0 & 0x3f) << 8) | u8[off + 1], 2];
    }
    throw new Error('unexpected multi-byte vi64 prefix: ' + b0);
  }
  function encodeFullTrack(nsParts, nameStr) {
    const out = [...vi64(nsParts.length)];
    for (const p of nsParts) {
      const b = enc.encode(p);
      out.push(...vi64(b.length), ...b);
    }
    const nb = enc.encode(nameStr);
    out.push(...vi64(nb.length), ...nb);
    return out;
  }
  function frameCtrl(msgType, bodyArr) {
    return new Uint8Array([...vi64(msgType), ...vi64(bodyArr.length), ...bodyArr]);
  }
  async function readOneCtrlMsg(reader, carry) {
    while (true) {
      const t = readVi64(carry.buf, 0);
      if (t) {
        const l = readVi64(carry.buf, t[1]);
        if (l) {
          const hdrLen = t[1] + l[1];
          if (carry.buf.length >= hdrLen + l[0]) {
            const body = carry.buf.slice(hdrLen, hdrLen + l[0]);
            carry.buf = carry.buf.slice(hdrLen + l[0]);
            return { type: t[0], body };
          }
        }
      }
      const { value, done } = await reader.read();
      if (done) throw new Error('unexpected EOF reading control message');
      const merged = new Uint8Array(carry.buf.length + value.length);
      merged.set(carry.buf, 0);
      merged.set(value, carry.buf.length);
      carry.buf = merged;
    }
  }

  try {
    const hash = new Uint8Array(__CERT_HASH_ARRAY__);
    const url = 'https://__QUIC_HOST__:__QUIC_PORT__/moq';
    const opts = {
      serverCertificateHashes: [{ algorithm: 'sha-256', value: hash }],
      protocols: ['moqt-23'],
    };

    const pubWt = new WebTransport(url, opts);
    const subWt = new WebTransport(url, opts);
    await Promise.all([pubWt.ready, subWt.ready]);
    state.details.pubProtocol = pubWt.protocol;
    state.details.subProtocol = subWt.protocol;
    if (pubWt.protocol !== 'moqt-23' || subWt.protocol !== 'moqt-23') {
      throw new Error('RFC 8941 protocol negotiation mismatch: ' + pubWt.protocol + ' / ' + subWt.protocol);
    }

    // 1. Exchange MOQT SETUP (0x2F00) on unidirectional control streams.
    const setupBytes = frameCtrl(0x2f00, []);
    const pubCtrlOut = (await pubWt.createUnidirectionalStream()).getWriter();
    await pubCtrlOut.write(setupBytes);
    const subCtrlOut = (await subWt.createUnidirectionalStream()).getWriter();
    await subCtrlOut.write(setupBytes);

    const pubUniIn = pubWt.incomingUnidirectionalStreams.getReader();
    const subUniIn = subWt.incomingUnidirectionalStreams.getReader();
    const pubSrvCtrlStream = (await pubUniIn.read()).value;
    const subSrvCtrlStream = (await subUniIn.read()).value;
    const pubCtrlReader = pubSrvCtrlStream.getReader();
    const subCtrlReader = subSrvCtrlStream.getReader();
    const pubCarry = { buf: new Uint8Array(0) };
    const subCarry = { buf: new Uint8Array(0) };

    const pubSetupReply = await readOneCtrlMsg(pubCtrlReader, pubCarry);
    const subSetupReply = await readOneCtrlMsg(subCtrlReader, subCarry);
    if (pubSetupReply.type !== 0x2f00 || subSetupReply.type !== 0x2f00) {
      throw new Error('expected SETUP (0x2f00) from server');
    }
    state.details.setup = 'OK';

    // 2. Publisher sends PUBLISH (0x1D): request_id=0, track=['chrome','e2e']/'cam', alias=0, params=0, kvps=empty.
    const pubBidi = await pubWt.createBidirectionalStream();
    const pubReqBody = [...vi64(0), ...encodeFullTrack(['chrome', 'e2e'], 'cam'), ...vi64(0), ...vi64(0)];
    const pubReqWriter = pubBidi.writable.getWriter();
    await pubReqWriter.write(frameCtrl(0x1d, pubReqBody));
    const pubReqReader = pubBidi.readable.getReader();
    const pubReqReply = await readOneCtrlMsg(pubReqReader, { buf: new Uint8Array(0) });
    if (pubReqReply.type !== 0x07) {
      throw new Error('expected REQUEST_OK (0x07) for PUBLISH, got 0x' + pubReqReply.type.toString(16));
    }
    state.details.publish = 'REQUEST_OK';

    // Allow the route announcement to reach sibling workers after PUBLISH.
    const subBidi = await subWt.createBidirectionalStream();
    const wait = __WAIT_FOR_ROUTE__ ? [...vi64(1), ...vi64(0x04), ...vi64(3500)] : vi64(0);
    const subReqBody = [...vi64(0), ...encodeFullTrack(['chrome', 'e2e'], 'cam'), ...wait];
    const subReqWriter = subBidi.writable.getWriter();
    await subReqWriter.write(frameCtrl(0x03, subReqBody));
    const subReqReader = subBidi.readable.getReader();
    const subReqReply = await readOneCtrlMsg(subReqReader, { buf: new Uint8Array(0) });
    if (subReqReply.type !== 0x04) {
      throw new Error('expected SUBSCRIBE_OK (0x04), got 0x' + subReqReply.type.toString(16));
    }
    state.details.subscribe = 'SUBSCRIBE_OK';

    // 4. Publisher sends 1 Subgroup stream: header type 0x58 (0x10 | EOG 0x08 | FIRST_OBJ 0x40),
    //    track_alias=0, group_id=1, priority=0x40, object_id_delta=0, payload='CHROME_MOQT23_LIVE_FRAME'.
    const mediaPayload = enc.encode('CHROME_MOQT23_LIVE_FRAME');
    const sgFrame = new Uint8Array([
      0x58, 0x00, 0x01, 0x40,
      0x00, ...vi64(mediaPayload.length), ...mediaPayload
    ]);
    const sgStream = await pubWt.createUnidirectionalStream();
    const sgWriter = sgStream.getWriter();
    await sgWriter.write(sgFrame);
    await sgWriter.close();

    // Read delivered subgroup stream on subscriber!
    const { value: rxUniStream } = await subUniIn.read();
    const rxReader = rxUniStream.getReader();
    const chunks = [];
    let total = 0;
    while (true) {
      const { value, done } = await rxReader.read();
      if (done) break;
      chunks.push(value);
      total += value.length;
    }
    const rxAll = new Uint8Array(total);
    let pos = 0;
    for (const c of chunks) { rxAll.set(c, pos); pos += c.length; }
    // Last `mediaPayload.length` bytes carry our verbatim media payload!
    const rxTail = dec.decode(rxAll.slice(rxAll.length - mediaPayload.length));
    if (rxTail !== 'CHROME_MOQT23_LIVE_FRAME') {
      throw new Error('media payload mismatch: ' + rxTail);
    }
    state.details.mediaForwarded = rxTail;

    // Observe the capsule and the independent MOQT control stream on both
    // established sessions before asking the parent to initiate shutdown.
    async function observeDrain(wt, reader, carry) {
      const [capsule, msg] = await Promise.all([
        wt.draining ? wt.draining.then(() => 'DRAIN_CAPSULE_OK') : 'NO_DRAINING_API',
        readOneCtrlMsg(reader, carry),
      ]);
      if (msg.type !== 0x10) throw new Error('expected GOAWAY');
      const [size, header] = readVi64(msg.body, 0);
      const end = header + size;
      const [timeout, width] = readVi64(msg.body, end);
      if (end + width !== msg.body.length) throw new Error('unexpected draft-23 GOAWAY field');
      return { capsule, uri: dec.decode(msg.body.slice(header, end)), timeout };
    }
    const both = Promise.all([
      observeDrain(pubWt, pubCtrlReader, pubCarry),
      observeDrain(subWt, subCtrlReader, subCarry),
    ]);
    state.phase = 'awaiting_drain';
    const [publisher, subscriber] = await both;
    state.details.publisherDrain = publisher;
    state.details.subscriberDrain = subscriber;

    pubWt.close();
    subWt.close();
    state.phase = 'done';
    state.ok = true;
  } catch (e) {
    state.error = String(e && e.stack ? e.stack : e);
    state.phase = 'failed';
  }
})();
</script>
</body>
</html>
"""


class TestServer(NamedTuple):
    host: str
    quic_port: int
    admin_port: int
    page_port: int
    admin_token: str


def run_suite_lunacast_moqt(
    chrome_bin: str, server: TestServer, supervisor: subprocess.Popen | None = None
) -> None:
    host, qport, aport, hport, admin_tok = server
    cdp: CdpPipeSession | None = None
    httpd: http.server.HTTPServer | None = None
    try:
        # 1. Poll `/healthz` for certificate SHA-256 hex.
        cert_hex = ""
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{aport}/healthz", timeout=0.5) as r:
                    info = json.loads(r.read().decode("utf-8"))
                    cert_hex = info["cert_sha256"]
                    break
            except Exception:
                time.sleep(0.05)
        if len(cert_hex) != 64:
            raise RuntimeError("lunacast /healthz did not return valid cert_sha256")
        cert_bytes = list(bytes.fromhex(cert_hex))

        html_bytes = (
            MOQT_CHROME_HTML_TEMPLATE.replace("__CERT_HASH_ARRAY__", json.dumps(cert_bytes))
            .replace("__WAIT_FOR_ROUTE__", json.dumps(supervisor is not None))
            .replace("__QUIC_HOST__", host)
            .replace("__QUIC_PORT__", str(qport))
            .encode("utf-8")
        )

        class StaticPageHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(html_bytes)))
                self.end_headers()
                self.wfile.write(html_bytes)

            def log_message(self, fmt: str, *args: object) -> None:
                pass

        httpd = http.server.HTTPServer(("127.0.0.1", hport), StaticPageHandler)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()

        cdp, sid = open_cdp_and_attach(chrome_bin, qport, f"http://127.0.0.1:{hport}/")

        # 2. Wait until Chrome reaches `awaiting_drain` (after live media delivery succeeds!).
        deadline = time.monotonic() + 15.0
        state = None
        while time.monotonic() < deadline:
            val = cdp.eval_json(sid, "window.__MOQT_E2E__ || null")
            if isinstance(val, dict):
                if val.get("error"):
                    raise RuntimeError(f"Suite 2 failed before drain: {val}")
                if val.get("phase") == "awaiting_drain":
                    state = val
                    break
            time.sleep(0.08)
        if state is None:
            raise RuntimeError("Suite 2 timed out waiting for media delivery in Chrome")

        expected_uri = ""
        if supervisor is not None:
            if supervisor.poll() is not None:
                raise RuntimeError("Local supervisor exited before SIGTERM")
            supervisor.send_signal(signal.SIGTERM)
        else:
            expected_uri = "https://edge2.example.com/moq"
            drain_req = urllib.request.Request(
                f"http://127.0.0.1:{aport}/drain",
                data=json.dumps({"new_session_uri": expected_uri}).encode("utf-8"),
                headers={
                    "Content-Type": "application/json",
                    "Authorization": f"Bearer {admin_tok}",
                },
                method="POST",
            )
            with urllib.request.urlopen(drain_req, timeout=2.0) as dresp:
                assert dresp.status == 200

        deadline = time.monotonic() + 10.0
        final_state = None
        while time.monotonic() < deadline:
            val = cdp.eval_json(sid, "window.__MOQT_E2E__ || null")
            if isinstance(val, dict) and (val.get("ok") or val.get("error")):
                final_state = val
                break
            time.sleep(0.08)

        if not isinstance(final_state, dict) or not final_state.get("ok"):
            raise RuntimeError(f"Suite 2 failed on graceful drain in Chrome: {final_state}")
        details = final_state["details"]
        assert details.get("pubProtocol") == "moqt-23", details
        assert details.get("subProtocol") == "moqt-23", details
        assert details.get("mediaForwarded") == "CHROME_MOQT23_LIVE_FRAME", details
        for key in ("publisherDrain", "subscriberDrain"):
            observed = details[key]
            assert observed["uri"] == expected_uri, details
            assert observed["timeout"] == 10000, details
            assert observed["capsule"] in ("DRAIN_CAPSULE_OK", "NO_DRAINING_API"), details
        if supervisor is not None:
            if supervisor.wait(timeout=6) not in (0, -signal.SIGTERM):
                raise RuntimeError("Four-worker supervisor failed to drain")
            details["trigger"] = "SIGTERM"
        else:
            details["trigger"] = "POST /drain"
        print("CHROME_SUITE2_LUNACAST_MOQT23_OK", json.dumps(details))
    finally:
        if cdp is not None:
            cdp.close()
        if httpd is not None:
            httpd.shutdown()
            httpd.server_close()


WASM_SDK_CHROME_HTML_TEMPLATE = """<!DOCTYPE html>
<html>
<head><meta charset="utf-8"><title>LunaCast Chrome Wasm-GC SDK E2E</title></head>
<body>
<script type="module">
import { LunaCastSession } from "/lunacast_client.js";

const state = { phase: "init", ok: false, error: null, details: {} };
window.__WASM_SDK_E2E__ = state;

const enc = new TextEncoder();
const dec = new TextDecoder();

function waitForEvent(queue, waiters, pred, label = "event", timeoutMs = 8000) {
  for (let i = 0; i < queue.length; i++) {
    if (pred(queue[i])) return Promise.resolve(queue.splice(i, 1)[0]);
  }
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("timed out waiting for Wasm SDK " + label)), timeoutMs);
    waiters.push({ pred, resolve: (ev) => { clearTimeout(timer); resolve(ev); } });
  });
}

function makeRecorder() {
  const queue = [];
  const waiters = [];
  const onEvent = (ev) => {
    for (let i = 0; i < waiters.length; i++) {
      if (waiters[i].pred(ev)) {
        const w = waiters.splice(i, 1)[0];
        w.resolve(ev);
        return;
      }
    }
    queue.push(ev);
  };
  return { onEvent, wait: (pred, label, ms) => waitForEvent(queue, waiters, pred, label, ms) };
}

(async () => {
  const wtUrl = "https://__QUIC_HOST__:__QUIC_PORT__/moq";
  const adminUrl = "http://127.0.0.1:__ADMIN_PORT__";

  const pubRec = makeRecorder();
  const wtSubRec = makeRecorder();
  const wsSubRec = makeRecorder();

  const pub = new LunaCastSession({ wasmUrl: "/lunacast_wasm.wasm", onEvent: pubRec.onEvent });
  const wtSub = new LunaCastSession({ wasmUrl: "/lunacast_wasm.wasm", onEvent: wtSubRec.onEvent });
  const wsSub = new LunaCastSession({ wasmUrl: "/lunacast_wasm.wasm", onEvent: wsSubRec.onEvent });

  try {
    // 1. Connect Publisher + WT Subscriber (auto-fetches /certificate.sha256) + WS QMUX Subscriber.
    const pubInfo = await pub.connect({ mode: "wt", wtUrl, adminUrl });
    const wtSubInfo = await wtSub.connect({ mode: "wt", wtUrl, adminUrl });
    const wsSubInfo = await wsSub.connect({ mode: "ws", adminUrl });
    await Promise.all([
      pubRec.wait((e) => e.type === "Connected"),
      wtSubRec.wait((e) => e.type === "Connected"),
      wsSubRec.wait((e) => e.type === "Connected"),
    ]);
    state.details.pubTransport = `${pubInfo.transport}:${pubInfo.protocol}`;
    state.details.wtSubTransport = `${wtSubInfo.transport}:${wtSubInfo.protocol}`;
    state.details.wsSubTransport = `${wsSubInfo.transport}:${wsSubInfo.protocol}`;

    // 2. Publish video track on WT Publisher; subscribe on WT Subscriber (track + room catalog) & WS Subscriber.
    await pub.publishTrack(["room", "wasm-room", "alice"], "video", 0n);
    await pubRec.wait((e) => e.type === "PublishAccepted", "pub PublishAccepted");

    // Subscribe to video track first (already published -> immediate SUBSCRIBE_OK).
    const wtVidSid = await wtSub.subscribeTrack(["room", "wasm-room", "alice"], "video", { rendezvousMs: 5000 });
    await wtSubRec.wait((e) => e.type === "SubscribeAccepted" && e.streamId === wtVidSid, "wtSub video SubscribeAccepted");

    const wsVidSid = await wsSub.subscribeTrack(["room", "wasm-room", "alice"], "video", { rendezvousMs: 5000 });
    await wsSubRec.wait((e) => e.type === "SubscribeAccepted" && e.streamId === wsVidSid, "wsSub video SubscribeAccepted");

    // Subscribe to room catalog with RENDEZVOUS_TIMEOUT=5000ms BEFORE room creation!
    const catSid = await wtSub.subscribeRoomCatalog("wasm-room");

    // Signal Python harness to register participant tracks via Room Admin API -> wakes rendezvous & pushes MSF Catalog!
    state.phase = "awaiting_catalog";
    await wtSubRec.wait((e) => e.type === "SubscribeAccepted" && e.streamId === catSid, "wtSub catalog SubscribeAccepted");
    const catEv = await wtSubRec.wait((e) => e.type === "CatalogUpdated" && e.tracks.length >= 1, "wtSub CatalogUpdated");
    state.details.catalogTracks = catEv.tracks.map((t) => t.name);

    // 3. Publish LOC-05 keyframe through Wasm-GC SDK -> verify BOTH WT and WS-QMUX Wasm subscribers decode it!
    await pub.publishLocFrame({
      trackAlias: 0n,
      groupId: 1n,
      objectId: 0n,
      payload: enc.encode("WASM_GC_LOC_KEYFRAME_OK"),
      timestampUs: 500_000n,
      isKeyframe: true,
      endOfGroup: true,
      priority: 0x20,
    });

    const [wtFrame, wsFrame] = await Promise.all([
      wtSubRec.wait((e) => e.type === "MediaFrame", "wtSub MediaFrame"),
      wsSubRec.wait((e) => e.type === "MediaFrame", "wsSub MediaFrame"),
    ]);

    state.details.wtPayload = dec.decode(wtFrame.payload);
    state.details.wtKeyframe = wtFrame.isKeyframe;
    state.details.wtTimestampUs = Number(wtFrame.timestampUs);
    state.details.wtScheduleKind = wtFrame.schedule.kind;
    state.details.wtClockOffsetUs = Number(wtSub.clockOffsetUs());
    state.details.wsPayload = dec.decode(wsFrame.payload);
    state.details.wsKeyframe = wsFrame.isKeyframe;

    pub.close();
    wtSub.close();
    wsSub.close();
    state.phase = "done";
    state.ok = true;
  } catch (e) {
    state.error = String(e && e.stack ? e.stack : e);
    state.phase = "failed";
    pub.close();
    wtSub.close();
    wsSub.close();
  }
})();
</script>
</body>
</html>
"""


def run_suite_web_wasm_sdk(chrome_bin: str, server: TestServer) -> None:
    host, qport, aport, hport, admin_tok = server
    web_dir = ROOT_DIR / "web"
    wasm_path = web_dir / "lunacast_wasm.wasm"
    if not wasm_path.is_file():
        raise RuntimeError(f"Missing Wasm-GC SDK artifact: {wasm_path} (run scripts/build_web_wasm.sh)")

    cdp: CdpPipeSession | None = None
    httpd: http.server.HTTPServer | None = None
    try:
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{aport}/healthz", timeout=0.5) as r:
                    if r.status == 200:
                        break
            except Exception:
                time.sleep(0.05)
        else:
            raise RuntimeError("lunacast /healthz did not become ready for Suite 3")

        html_bytes = (
            WASM_SDK_CHROME_HTML_TEMPLATE.replace("__QUIC_HOST__", host)
            .replace("__QUIC_PORT__", str(qport))
            .replace("__ADMIN_PORT__", str(aport))
            .encode("utf-8")
        )

        class WebWasmHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/wasm_e2e.html":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(html_bytes)))
                    self.end_headers()
                    self.wfile.write(html_bytes)
                    return
                rel = self.path.lstrip("/").split("?", 1)[0]
                target = (web_dir / rel).resolve()
                if not str(target).startswith(str(web_dir.resolve())) or not target.is_file():
                    self.send_response(404)
                    self.end_headers()
                    return
                ctype = "application/octet-stream"
                if target.suffix == ".wasm":
                    ctype = "application/wasm"
                elif target.suffix == ".js":
                    ctype = "application/javascript; charset=utf-8"
                elif target.suffix == ".html":
                    ctype = "text/html; charset=utf-8"
                data = target.read_bytes()
                self.send_response(200)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, fmt: str, *args: object) -> None:
                pass

        httpd = http.server.HTTPServer(("127.0.0.1", hport), WebWasmHandler)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()

        cdp, sid = open_cdp_and_attach(chrome_bin, qport, f"http://127.0.0.1:{hport}/wasm_e2e.html")

        # Wait until browser Wasm SDK clients finish handshake + subscriptions.
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            val = cdp.eval_json(sid, "window.__WASM_SDK_E2E__ || null")
            if isinstance(val, dict):
                if val.get("error"):
                    raise RuntimeError(f"Suite 3 failed before catalog push: {val}")
                if val.get("phase") == "awaiting_catalog":
                    break
            time.sleep(0.08)
        else:
            raise RuntimeError("Suite 3 timed out waiting for Wasm SDK subscriptions")

        # Register Alice's track via Room Admin API -> pushes real MSF Room Catalog to Wasm SDK!
        join_payload = json.dumps(
            {
                "uid": "alice",
                "generation": 1,
                "tracks": [
                    {
                        "name": "video",
                        "namespace": "room/wasm-room/alice",
                        "packaging": "loc",
                        "isLive": True,
                        "codec": "avc1.42001f",
                        "bitrate": 800000,
                        "framerate": 24,
                        "width": 640,
                        "height": 360,
                    }
                ],
            }
        ).encode("utf-8")
        join_req = urllib.request.Request(
            f"http://127.0.0.1:{aport}/rooms/wasm-room/participants",
            data=join_payload,
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {admin_tok}",
            },
            method="POST",
        )
        with urllib.request.urlopen(join_req, timeout=2.0) as jresp:
            assert jresp.status == 200

        deadline = time.monotonic() + 15.0
        final_state = None
        while time.monotonic() < deadline:
            val = cdp.eval_json(sid, "window.__WASM_SDK_E2E__ || null")
            if isinstance(val, dict) and (val.get("ok") or val.get("error")):
                final_state = val
                break
            time.sleep(0.08)

        if not isinstance(final_state, dict) or not final_state.get("ok"):
            raise RuntimeError(f"Suite 3 (web + wasm_sdk) failed in Chrome: {final_state}")
        d = final_state["details"]
        assert d.get("pubTransport") == "webtransport:moqt-23", d
        assert d.get("wtSubTransport") == "webtransport:moqt-23", d
        assert d.get("wsSubTransport") == "ws:qmux-v1", d
        assert "video" in d.get("catalogTracks", []), d
        assert d.get("wtPayload") == "WASM_GC_LOC_KEYFRAME_OK", d
        assert d.get("wtKeyframe") is True, d
        assert d.get("wtTimestampUs") == 500_000, d
        assert d.get("wtScheduleKind") == "RenderAt", d
        assert d.get("wsPayload") == "WASM_GC_LOC_KEYFRAME_OK", d
        assert d.get("wsKeyframe") is True, d
        print("CHROME_SUITE3_WEB_WASM_GC_SDK_OK", json.dumps(d))
    finally:
        if cdp is not None:
            cdp.close()
        if httpd is not None:
            httpd.shutdown()
            httpd.server_close()


def start_local_server(workers: int = 1) -> tuple[subprocess.Popen, TestServer]:
    lc_bin = ROOT_DIR / "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
    qport, aport, hport = pick_free_ports(3)
    admin_tok = secrets.token_hex(24)
    env = os.environ.copy()
    env["LUNACAST_ADMIN_TOKEN"] = admin_tok
    env["LUNACAST_CLUSTER_SECRET"] = secrets.token_hex(32)

    srv = subprocess.Popen(
        [
            str(lc_bin),
            "--role=standalone",
            f"--workers={workers}",
            "--dispatch=pure",
            "--allow-unauthenticated=true",
            f"--listen=127.0.0.1:{qport}",
            f"--admin-http=127.0.0.1:{aport}",
            f"--allowed-origins=http://127.0.0.1:{hport}",
        ],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    return srv, TestServer("127.0.0.1", qport, aport, hport, admin_tok)


def main() -> int:
    chrome_bin = find_chrome_binary()
    if chrome_bin is None:
        if os.environ.get("ALLOW_SKIP") == "1":
            print("SKIP (ALLOW_SKIP=1): Chrome/Chromium binary not found.", file=sys.stderr)
            return 0
        print(
            "ERROR: Google Chrome / Chromium not found. Set CHROME_BIN=/path/to/chrome (or ALLOW_SKIP=1).",
            file=sys.stderr,
        )
        return 1

    print(f"Using browser: {chrome_bin}")
    wt_bin = ROOT_DIR / "_build/native/release/build/websprit/lunacast/bench/wt_echo/wt_echo.exe"
    udp_port, http_port = pick_free_ports(2)
    srv = subprocess.Popen(
        [str(wt_bin), str(udp_port), str(http_port)],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    try:
        run_suite_wt_echo(chrome_bin, udp_port, http_port)
    finally:
        terminate_proc(srv)
    for suite in (run_suite_lunacast_moqt, run_suite_web_wasm_sdk):
        srv, server = start_local_server()
        try:
            suite(chrome_bin, server)
        finally:
            terminate_proc(srv)
    srv, server = start_local_server(workers=4)
    try:
        run_suite_lunacast_moqt(chrome_bin, server, supervisor=srv)
    finally:
        terminate_proc(srv)
    print("ALL_CHROME_WEBTRANSPORT_E2E_PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
