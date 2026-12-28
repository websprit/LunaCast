#!/usr/bin/env python3
"""
Headless Chrome Multi-Scenario Video Meeting End-to-End Verification (`web/meeting.html`).

Zero third-party Python dependencies (uses Chrome `--remote-debugging-pipe` CDP).
Exercises the full local & multi-machine LAN HTTPS meeting stack end-to-end:
  1. Pluggable `--tls-cert` / `--tls-key` HTTPS on loopback (optional LAN IP SANs),
     same-origin `certSha256` delivery, and `/ws` `QMUX-v1` reverse proxy to `127.0.0.1`.
  2. Cross-transport two-party call: Alice joins via HTTPS WebTransport (`1080p` Simulcast),
     Bob joins via same-origin `wss://.../ws` QMUX proxy (`720p` Simulcast); both verify real
     WebCodecs `decodedVideoFrames >= 2` and `decodedAudioFrames >= 2`.
  3. Dynamic 1080p Screen Share over WebTransport -> SFU -> WSS QMUX (`decodedScreenFrames >= 1`),
     followed by `stopScreenShare()` (`PUBLISH_DONE`) removing Bob's remote screen tile.
  4. Full empty-room teardown + Rejoin (`alice` & `bob` both leave room `standup` so `RoomManager`
     destroys the room, then both rejoin `standup` and rediscover each other via monotonic catalog).
  5. Live zero-downtime TLS certificate hot-reload when `--tls-cert` / `--tls-key` are renewed on disk.

By default all listeners use 127.0.0.1 with one worker. Set
LUNACAST_E2E_LOOPBACK_WORKERS=4 to exercise the loopback cross-worker setup.
To test on a private LAN, explicitly set LUNACAST_E2E_BIND_HOST=0.0.0.0
without a loopback worker count. The admin listener always stays on loopback.
For an existing local cluster SFU set LUNACAST_E2E_SFU_IP to its private IPv4
address and LUNACAST_AUTH_ED25519_SEED_HEX to the matching test signing seed.
The loopback HTTPS portal uses port LUNACAST_E2E_WEB_PORT (default 18743),
which must be allowlisted by the SFU. QUIC, admin and native WSS use ports
4433, 8080 and 8443. Set LUNACAST_E2E_WSS_PORT=0 to use the portal WSS proxy.
Set LUNACAST_E2E_DROP_RATCHET_IDR=1 to drop the first authenticated video IDR
after rotation at each receiver during the cluster ratchet check.
"""

from __future__ import annotations

import csv
import fcntl
import hashlib
import http.client
import ipaddress
import json
import math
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
from collections import Counter
from pathlib import Path

ROOT_DIR = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT_DIR / "scripts"))
sys.path.insert(0, str(ROOT_DIR / "examples"))

from e2e_chrome_webtransport import (  # noqa: E402
    find_chrome_binary,
    terminate_proc,
)
from meeting_dev_server import HEX64_RE, detect_lan_ipv4, generate_openssl_self_signed  # noqa: E402


def meeting_bind_host(host: str, remote: str, loopback_workers: str) -> str:
    if loopback_workers and (remote or loopback_workers not in {"1", "4"}):
        raise ValueError("Select 1 or 4 loopback workers without a remote SFU")
    if host in {"127.0.0.1", "localhost"}:
        return "127.0.0.1"
    if host == "0.0.0.0" and not remote and not loopback_workers:
        return host
    raise ValueError("E2E requires loopback or --bind=0.0.0.0 without a remote SFU or loopback workers")


def pick_meeting_ports(host: str) -> tuple[int, int, int]:
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    t_loop = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    t_wild = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        u.bind((host, 0))
        t_loop.bind(("127.0.0.1", 0))
        t_wild.bind((host, 0))
        return u.getsockname()[1], t_loop.getsockname()[1], t_wild.getsockname()[1]
    finally:
        u.close()
        t_loop.close()
        t_wild.close()


class HttpsAwareCdpSession:
    """CDP `--remote-debugging-pipe` session allowing self-signed HTTPS & multi-origin QUIC."""

    def __init__(self, chrome_bin: str, quic_origins: list[str], netlog: Path | None = None,
                 *, trusted_https: bool = False) -> None:
        if trusted_https and (netlog or quic_origins):
            raise ValueError("Deployed calls use Chrome's default trust and transport settings")
        self.netlog = netlog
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
            *([f"--log-net-log={netlog}"] if netlog else []),
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-gpu",
            "--disable-dev-shm-usage",
            "--disable-extensions",
            "--disable-background-networking",
            "--disable-background-timer-throttling",
            "--disable-renderer-backgrounding",
            "--use-fake-device-for-media-stream",
            *(["--use-fake-ui-for-media-stream"] if trusted_https else []),
            *([] if trusted_https else ["--disable-setuid-sandbox"]),
            "--password-store=basic",
            "--use-mock-keychain",
            *([] if trusted_https else ["--ignore-certificate-errors"]),
            "--autoplay-policy=no-user-gesture-required",
            *([] if trusted_https else ["--no-sandbox"]),
            f"--user-data-dir={self.profile_dir}",
            *([f"--origin-to-force-quic-on={','.join(quic_origins)}"] if quic_origins else []),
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
        if self.netlog and self.proc.poll() is None:
            # Give Chrome a chance to drain its asynchronous NetLog writer.
            try:
                self.call("Browser.close", timeout=3)
                self.proc.wait(timeout=5)
            except (OSError, RuntimeError, subprocess.TimeoutExpired):
                pass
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


def wait_http_ok(opener: urllib.request.OpenerDirector, url: str, timeout: float = 10.0, *,
                 process: subprocess.Popen | None = None, require_pin: bool = False) -> None:
    started = time.monotonic()
    deadline = started + timeout
    attempts = 0
    last_err = "no response"
    while True:
        if process is not None and (rc := process.poll()) is not None:
            raise RuntimeError(f"Server exited with code {rc} while waiting for {url} ({last_err})")
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        attempts += 1
        try:
            # /api/config may spend 1.5s getting the pin from the SFU.
            with opener.open(url, timeout=min(3.0, remaining)) as resp:
                if resp.status != 200:
                    last_err = f"HTTP {resp.status}"
                elif require_pin and not valid_config_pin(resp.read(8192)):
                    last_err = "portal returned no valid certificate pin"
                else:
                    elapsed = time.monotonic() - started
                    print(f"[INFO] Ready {url} after {elapsed:.2f}s ({attempts} probes)", flush=True)
                    return
        except (OSError, http.client.HTTPException, ValueError) as exc:
            reason = getattr(exc, "reason", exc)
            last_err = f"{type(reason).__name__}: {reason}"
        time.sleep(max(0.0, min(0.05, deadline - time.monotonic())))
    raise RuntimeError(f"Timed out waiting for {url} after {time.monotonic() - started:.2f}s "
                       f"({attempts} probes, last error: {last_err})")


def valid_config_pin(body: bytes) -> bool:
    config = json.loads(body)
    pin = config.get("certSha256") if isinstance(config, dict) else None
    return isinstance(pin, str) and HEX64_RE.fullmatch(pin) is not None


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


def check_ratchet_recovery(cdp: HttpsAwareCdpSession, sid: str) -> None:
    deadline = time.monotonic() + 4
    try:
        while True:
            stats = eval_await(cdp, sid, "window.ratchetLoss.stats")
            if (stats["short_refresh"] and stats["draws"] >= 2) or time.monotonic() >= deadline:
                break
            time.sleep(0.05)
    finally:
        eval_await(cdp, sid, "window.ratchetLoss.restore()")
    print("CHROME_RATCHET_LOSS", json.dumps(stats))
    if (not stats["short_refresh"] or stats["skipped"] < 1 or stats["draws"] < 2 or
            stats["first_draw_ms"] is None or stats["first_draw_ms"] >= 1000):
        raise RuntimeError("Missing video recovery after dropping the first IDR under the new key")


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


def verify_auto_camera_toggle(cdp, publisher, receiver):
    """An intentional camera pause must not look like packet loss on an active call."""
    cdp.call("Page.bringToFront", session_id=receiver)
    toggle = "document.getElementById('btnToggleCam').click()"
    snapshot = "window.__lunacastMeeting.snapshot()"
    eval_await(cdp, publisher, toggle)
    time.sleep(1.5)
    start = cdp.eval_json(receiver, snapshot)
    for _ in range(6):
        time.sleep(3)
        now = cdp.eval_json(receiver, snapshot)
        badge = cdp.eval_json(receiver, "document.getElementById('badgeTransport').textContent")
        if now["transport"] != "WebTransport" or "WebTransport (" not in badge:
            raise RuntimeError("Auto misclassified a muted camera as a stalled connection")
    if (now["stats"]["decodedVideoFrames"] != start["stats"]["decodedVideoFrames"]
            or now["stats"]["decodedAudioFrames"] <= start["stats"]["decodedAudioFrames"] + 100):
        raise RuntimeError("Expected an audio-only interval while the remote camera was off")
    eval_await(cdp, publisher, toggle)
    poll_snapshot(cdp, receiver, lambda s: (
        s["transport"] == "WebTransport"
        and s["stats"]["decodedVideoFrames"] > now["stats"]["decodedVideoFrames"] + 12
    ), "Auto resuming the remote camera on the original transport", timeout=15.0)
    print("[PASS] Auto kept WebTransport during an intentional camera pause and recovered video")


def verify_auto_handoff(cdp, sid, original):
    """Freeze only the WT camera decoder. Keep the media and ticket endpoints real."""
    if original["transport"] != "WebTransport":
        raise RuntimeError("Auto fixture requires initial WebTransport")
    cdp.call("Page.bringToFront", session_id=sid)
    start = time.monotonic()
    eval_await(cdp, sid, """
      (() => {
        document.getElementById('btnToggleMic').click();
        document.getElementById('btnToggleCam').click();
        const decode = VideoDecoder.prototype.decode;
        VideoDecoder.prototype.decode = function(frame) {
          if (window.__lunacastMeeting.snapshot().transport === 'WebTransport') return;
          VideoDecoder.prototype.decode = decode;
          return decode.call(this, frame);
        };
      })()
    """)
    resumed = poll_snapshot(cdp, sid, lambda s: (
        s["joined"] and s["transport"] == "WS QMUX-v1" and s["publishedMedia"]
        and s["stats"]["decodedVideoFrames"] >= 12 and s["stats"]["decodedAudioFrames"] >= 15
    ), "Auto recovering encrypted audio and video via WSS", timeout=15.0)
    elapsed = time.monotonic() - start
    if (resumed["uid"] != original["uid"] or resumed["room"] != original["room"]
            or resumed["e2eeFingerprint"] != original["e2eeFingerprint"]
            or resumed["e2eeEpoch"] != original["e2eeEpoch"]
            or resumed["stats"]["e2eeAuthFailures"] or not resumed["stats"]["e2eeDecryptedFrames"]):
        raise RuntimeError("Auto changed membership or failed media authentication")
    if not cdp.eval_json(sid, """['btnToggleMic', 'btnToggleCam'].every(id =>
        document.getElementById(id).getAttribute('aria-pressed') === 'false') &&
        [...document.getElementById('localVideo').srcObject.getTracks()].every(t => !t.enabled)"""):
        raise RuntimeError("Auto unmuted a media device during handoff")
    print(f"[PASS] Auto recovered video via WSS in {elapsed:.2f}s with SFrame and both devices muted")


def confirm_camera_inputs(published, submitted, layers):
    """Match encoded input to a rendition without guessing which reference frames got painted."""
    source = {}
    for entry in published:
        previous = source.setdefault(entry["id"], entry)
        if previous != entry:
            raise RuntimeError("Ambiguous camera payload across source layers")
    transitions = []
    for chunk in submitted:
        frame = source.get(chunk["id"])
        if frame is None:
            raise RuntimeError("Camera decoder received an unrecognized payload")
        if not transitions or transitions[-1][0] != frame["track"]:
            transitions.append((frame["track"], frame["key"] and chunk["key"]))
    expected = ["video-" + layer["size"].split("x")[1] + "p" for layer in layers]
    if [track for track, _ in transitions] != expected:
        raise RuntimeError(f"Decoder layer sequence {transitions} differs from painted layers {expected}")
    for layer, (track, key) in zip(layers, transitions):
        if not key:
            raise RuntimeError(f"Layer {track} did not start with a keyframe")
        layer.update(track=track, key=key)
    return len(submitted)


def wait_camera_layer(cdp: HttpsAwareCdpSession, sid: str, step: int, publisher: str) -> dict:
    """Wait out the SFU's upgrade cooldown, with video still playing throughout."""
    expected = ["1920x1080", "640x360", "1920x1080"][:step]
    deadline = time.monotonic() + 12
    while True:
        stats = eval_await(cdp, sid, "window.simulcastProbe.stats")
        layers = stats["layers"]
        if (stats["decoderErrors"] or len(stats["requests"]) > 1 or
                len(stats["aliases"]) > 1 or stats["maxGapMs"] >= 1500 or
                time.monotonic() >= deadline):
            break
        if len(layers) >= step and layers[-1]["draws"] >= 3:
            if ([layer["size"] for layer in layers] == expected and
                    all(layer["draws"] >= 3 for layer in layers) and
                    len(stats["requests"]) == 1 and
                    stats["aliases"] == [stats["requests"][0]["alias"]]):
                submitted = eval_await(cdp, sid, "window.simulcastProbe.frames()")
                published = eval_await(cdp, publisher, "window.simulcastProbe.frames()")
                stats["matchedInputs"] = confirm_camera_inputs(published, submitted, layers)
                return stats
            break
        time.sleep(0.05)
    raise RuntimeError(f"Expected continuous keyframe switches {expected} on one subscription: {stats}")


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


NETEM_TAIL_MS = 1000


class NetemProgressError(RuntimeError):
    """Carry valid measurements from a call that fell below the output thresholds."""

    def __init__(self, errors, measurements):
        super().__init__(", ".join(errors))
        self.measurements = measurements


def netem_measurements(tx: dict, rx: dict, start_ms: float, end_ms: float,
                       *, sample_seconds: int = 5, require_output: bool = False) -> dict:
    """Match a single sender's LOC timestamps to the other tab's WebCodecs outputs.

    Both pages use the same Chrome clock via performance.timeOrigin + now().
    Decode skew compares source timestamps at nearby audio and video decoder
    callbacks. Neither measurement includes audio-device or display buffering.
    Legacy counts and delays cover events inside the live sample. Matched
    counts follow just the sample's publications through a fixed drain period.
    """
    def percentile(values, pct):
        if not values:
            return None
        return round(sorted(values)[math.ceil(len(values) * pct / 100) - 1], 2)

    result = {"opus_output_pts_drift_max_ms": round(rx["opusDriftUs"] / 1000, 2)}
    if rx["invalidOpusOutput"]:
        raise RuntimeError("Expected a 20 ms decoded Opus frame per submitted packet")
    errors, outputs = [], {}
    # Keep the original five-second thresholds and scale them for longer calls.
    for kind, minimum_fps in (("audio", 25), ("video", 10)):
        sent = dict(tx["sent"][kind])
        received = dict(rx["received"][kind])
        if len(sent) != len(tx["sent"][kind]) or len(received) != len(rx["received"][kind]):
            raise RuntimeError(f"Ambiguous {kind} timestamps in the netem call")
        frames = [(pts, at) for pts, at in rx["decoded"][kind] if start_ms <= at <= end_ms]
        span = frames[-1][1] - frames[0][1] if frames else 0
        if len(frames) < minimum_fps * sample_seconds or span < 600 * sample_seconds:
            errors.append(f"Insufficient {kind} decoding progress under impairment: {len(frames)}")
        publications = sorted(pts for pts, at in sent.items() if start_ms <= at <= end_ms)
        if not publications:
            errors.append(f"No {kind} publications in sample")
        arrived = sum(start_ms <= at <= end_ms for at in received.values())

        def continuity(events, upstream, name):
            if len(dict(events)) != len(events):
                raise RuntimeError(f"Duplicate {kind} {name} output")
            matched, callbacks = {}, []
            for pts, at in events:
                if not start_ms <= at <= end_ms + NETEM_TAIL_MS:
                    continue
                # CDP takes separate tab snapshots. Ignore new publications
                # made while waiting for the last frames of the sample.
                if at > end_ms and not start_ms <= sent.get(pts, -1) <= end_ms:
                    continue
                if pts not in sent or not sent[pts] <= upstream.get(pts, -1) <= at:
                    raise RuntimeError(f"Unmatched or noncausal {kind} timestamp in {name}: {pts}")
                if at <= end_ms:
                    callbacks.append(at)
                if sent[pts] >= start_ms:
                    matched[pts] = at - sent[pts]
            # Count missing frames in source order. Measure stalls in callback
            # order, including silence at either end of the live sample.
            consecutive = longest = 0
            for pts in publications:
                consecutive = 0 if pts in matched else consecutive + 1
                longest = max(longest, consecutive)
            times = [start_ms, *callbacks, end_ms]
            gaps = [b - a for a, b in zip(times, times[1:])]
            # Keep the first tied maximum. Count activity in the same live
            # interval, excluding both boundary callbacks and the drain.
            gap_index = gaps.index(max(gaps))
            left, right = times[gap_index:gap_index + 2]
            gap_activity = {
                "start_ms": round(left - start_ms, 2),
                "end_ms": round(right - start_ms, 2),
                "published": sum(left < at < right for at in sent.values()),
                "received": sum(left < at < right for at in received.values()),
                "decoded": sum(left < at < right for _, at in rx["decoded"][kind]),
            }
            if require_output and name != "decode":
                # Neither callbacks for earlier publications nor draining
                # the last publications can mask inadequate live progress.
                minimum = minimum_fps * sample_seconds
                if min(len(callbacks), len(matched)) < minimum or max(gaps) >= 1000:
                    errors.append(
                        f"Insufficient {kind} output: {len(callbacks)} live, {len(matched)} matched, "
                        f"minimum {minimum}, longest gap {max(gaps):.2f} ms"
                    )
            count_key = {"draw": "matched_drawn", "queue": "matched_queued", "decode": "matched_decoded"}[name]
            metrics = {
                f"{name}_callbacks": len(callbacks),
                count_key: len(matched),
                f"matched_{name}_pct": round(100 * len(matched) / len(publications), 2) if publications else None,
                f"matched_publish_to_{name}_p99_ms": percentile(matched.values(), 99),
                f"matched_publish_to_{name}_max_ms": round(max(matched.values()), 2) if matched else None,
                "max_consecutive_missed": longest,
                f"{name}_gap_p99_ms": percentile(gaps, 99),
                f"{name}_gap_max_ms": round(max(gaps), 2),
                f"{name}_gap_activity": gap_activity,
                f"{name}_stalls_200ms": sum(gap >= 200 for gap in gaps),
                f"{name}_stalls_1s": sum(gap >= 1000 for gap in gaps),
            }
            if name == "draw":
                # Count before rounding. The denominator for timely coverage
                # is every publication, including pictures kept only for decode.
                metrics["drawn_before_350ms"] = sum(delay < 350 for delay in matched.values())
            return metrics

        decoded = rx["decoded"][kind]
        measured = continuity(decoded, received, "decode")
        delays = [at - sent[pts] for pts, at in frames]
        delivery = [received[pts] - sent[pts] for pts, _ in frames]
        result[kind] = {
            "published": len(publications), "received": arrived, "decoded": len(frames),
            "drop_late": sum(start_ms <= at <= end_ms for at in rx["dropLate"][kind]),
            "publish_to_receive_p50_ms": percentile(delivery, 50),
            "publish_to_receive_p99_ms": percentile(delivery, 99),
            "publish_to_decode_p50_ms": percentile(delays, 50),
            "publish_to_decode_p99_ms": percentile(delays, 99),
            **measured,
            "output": continuity(rx["output"][kind], dict(decoded), "draw" if kind == "video" else "queue"),
        }
        if "sizes" in tx:
            payload_bytes = sum(n for n, at in tx["sizes"][kind] if start_ms <= at <= end_ms)
            result[kind]["published_payload_kbps"] = round(payload_bytes * 8 / (end_ms - start_ms), 1)
        outputs[kind] = frames
    # Measure camera silence at the sender, including both sample edges, even
    # when decoding stalls. Older probes lack resolution and keyframe sizes.
    times = [start_ms, *(at for _, at in tx["sent"]["video"] if start_ms <= at <= end_ms), end_ms]
    result["video"]["publish_gap_max_ms"] = round(max(b - a for a, b in zip(times, times[1:])), 2)
    if "uplink" in tx:
        # Concurrent streams can finish out of order. A split header write
        # alone is not progress until the payload completes and FIN starts.
        written = sorted(f["written"] for f in tx["trace"]["frames"]
                         if f.get("admitted") and not f.get("error") and f.get("fin")
                         and "written" in f and start_ms <= f["written"] <= end_ms)
        gaps = [start_ms, *written, end_ms]
        stats = dict(tx["uplink"], write_gap_max_ms=round(max(b - a for a, b in zip(gaps, gaps[1:])), 2))
        result["video"]["uplink"] = stats
        if not stats["held"] or stats["peak"] < 25 or not stats["probes"]:
            errors.append("Uplink injection did not exercise the camera pause threshold")
        if result["video"]["publish_gap_max_ms"] >= 320:
            errors.append("Video publication gap reached 320 ms during uplink injection")
        if stats["write_gap_max_ms"] >= 320:
            errors.append("Video write gap reached 320 ms during uplink injection")
    if "videoResolutions" in rx:
        result["video"]["decoded_resolutions"] = dict(Counter(
            f"{w}x{h}" for w, h, at in rx["videoResolutions"] if start_ms <= at <= end_ms
        ))
    if "keyframe" in tx.get("sizes", {}):
        result["video"]["keyframe_payload_max_bytes"] = max(
            (n for n, at in tx["sizes"]["keyframe"] if start_ms <= at <= end_ms), default=None
        )
    # Both callback lists are chronological. Keep the first sample on
    # ties and advance just once through the audio for long calls.
    audio_pts = {}
    for pts, at in outputs["audio"]:
        audio_pts.setdefault(at, pts)
    times = list(audio_pts)
    skew = []
    if times:
        i = 0
        for pts, at in outputs["video"]:
            while i + 1 < len(times) and abs(times[i + 1] - at) < abs(times[i] - at):
                i += 1
            skew.append(abs(audio_pts[times[i]] - pts) / 1000)
    result["decode_av_skew_p95_ms"] = percentile(skew, 95)
    result["keyframes"] = {
        key: sum(start_ms <= at <= end_ms for at in rx["keyframes"][key])
        for key in ("received", "late", "decoded")
    }
    if "playback" in rx:
        # Include join-time lifecycle calls to diagnose a suspended context.
        # Only decoder callbacks and queue admissions use the live window.
        playback = rx["playback"]
        states = {}
        for at, state in playback["callbacks"]:
            if start_ms <= at <= end_ms:
                states[state] = states.get(state, 0) + 1
        result["audio_context"] = {
            "resume_calls_total": playback["resumes"],
            "suspend_calls_total": playback["suspends"],
            "callbacks_by_state": states,
            "worklet_posts": sum(start_ms <= at <= end_ms for at in playback["worklet"]),
            "buffer_starts": sum(start_ms <= at <= end_ms for at in playback["fallback"]),
        }
    if errors:
        raise NetemProgressError(errors, result)
    return result


def netem_diagnostics(probe: dict, start_ms: float, end_ms: float) -> dict:
    """Summarize a single tab's local submissions and remote playback without logging raw events."""
    def count(times):
        return sum(start_ms <= at <= end_ms for at in times)

    stats = {}
    for kind in ("audio", "video"):
        outputs = [at for _, at in probe["decoded"][kind] if start_ms <= at <= end_ms]
        stats[kind] = {
            "submitted": count(at for _, at in probe["sent"][kind]),
            "received": count(at for _, at in probe["received"][kind]),
            "drop_late": count(probe["dropLate"][kind]),
            "decoder_inputs": count(probe["decoderInputs"][kind]),
            "decoded": len(outputs),
            "decode_span_ms": round(outputs[-1] - outputs[0], 2) if outputs else 0,
        }
    stats["keyframes"] = {key: count(probe["keyframes"][key])
                          for key in ("submitted", "received", "late", "decoded")}
    return stats


def report_netem_call(users, probes, start_ms, end_ms, sample_seconds, failures=(), *, require_output=False):
    """Always process both receive directions. Invalid probes cannot supply matched latencies."""
    report, errors = {}, list(failures)
    for i, uid in enumerate(users):
        try:
            report[uid] = netem_measurements(probes[1-i], probes[i], start_ms, end_ms,
                                             sample_seconds=sample_seconds, require_output=require_output)
        except NetemProgressError as exc:
            report[uid] = exc.measurements
            errors.append(f"{uid}: {exc}")
        except RuntimeError as exc:
            errors.append(f"{uid}: {exc}")
    timing = {"sample_ms": round(end_ms - start_ms), "tail_ms": NETEM_TAIL_MS, "require_output": require_output}
    if errors:
        diagnostics = {uid: netem_diagnostics(probe, start_ms, end_ms)
                       for uid, probe in zip(users, probes)}
        print("CHROME_NETEM_SFRAME_FAILED", json.dumps({
            **timing, **diagnostics, "measurements": report, "errors": errors,
        }), file=sys.stderr)
        raise RuntimeError(" / ".join(errors))
    print("CHROME_NETEM_SFRAME_OK", json.dumps({**timing, **report}))


def report_netem_handshake(uid, joined, timing):
    """Log timings separately from the uninterrupted-call and playback checks."""
    # Only export durations and known states. Browser errors and URLs can
    # contain the endpoint or session material.
    def duration(value):
        return round(value, 2) if isinstance(value, (int, float)) and math.isfinite(value) else None

    opens = []
    if timing is not None:
        for item in timing["opens"]:
            status = item["status"]
            opens.append({
                "status": status if status in ("ready", "rejected", "pending") else "unknown",
                "elapsed_ms": duration(item.get("elapsedMs")),
            })
    print("CHROME_NETEM_HANDSHAKE", json.dumps({
        "uid": uid, "joined": joined,
        "join_ms": duration(timing.get("joinMs")) if timing is not None else None,
        "attempts": len(opens) if timing is not None else None,
        "rejections": sum(o["status"] == "rejected" for o in opens) if timing is not None else None,
        "ready_ms": next((o["elapsed_ms"] for o in opens if o["status"] == "ready"), None),
        "opens": opens if timing is not None else None,
    }), flush=True)


def verify_netem_handshakes(cdp, web_port, wt_url, batches, mode="sdk"):
    """Probe pinned WebTransport openings before any MOQT writes."""
    probe = """
        let transport, timer;
        const start = performance.now();
        const measured = status => [Math.round(performance.now() - start), status, 1];
        try {
          const timeout = new Promise((_, reject) => {
            timer = setTimeout(() => reject(new DOMException('expired', 'TimeoutError')), 8000);
          });
          transport = new WebTransport(url, {
            protocols: [MOQT_PROTO],
            serverCertificateHashes: [{algorithm: 'sha-256', value: pin}],
          });
          transport.closed.catch(() => {});
          await Promise.race([transport.ready, timeout]);
          // A delayed timer must not turn a late readiness callback into a pass.
          return measured(performance.now() - start >= 8000 ? 'TimeoutError' : 'ready');
        } catch (err) {
          return measured(err.name);
        } finally {
          clearTimeout(timer);
          try { transport?.close(); } catch {}
        }
    """ if mode == "direct" else """
        const session = new LunaCastSession();
        let pending, attempts = 0;
        Object.defineProperty(session, 'pendingTransport', {
          get() { return pending; },
          set(value) { if (value) attempts++; pending = value; }
        });
        const start = performance.now();
        const measured = status => [Math.round(performance.now() - start), status, attempts];
        try {
          await session._connectWt(url, '', pin, 8000, true);
          return measured('ready');
        } catch (err) {
          return measured(err.message === 'WebTransport handshake timed out' ? 'TimeoutError' : err.name);
        } finally {
          session.close({notify: false});
        }
    """
    script = """(async url => {
      const {LunaCastSession, MOQT_PROTO, fetchServerCertHash} = await import('./lunacast_client.js');
      const {bytes: pin} = await fetchServerCertHash(location.origin);
      return Promise.all(Array.from({length: 4}, async () => {
    """ + probe + """
      }));
    })(""" + json.dumps(wt_url) + ")"
    sid = None
    failures = 0
    for i in range(batches):
        start = time.monotonic()
        try:
            if sid is None:
                sid = create_page_session(cdp, f"https://127.0.0.1:{web_port}/meeting.html?room=netem&uid=verify")
                wait_meeting_ready(cdp, sid)
            result = eval_await(cdp, sid, script, timeout=15)
            if (not isinstance(result, list) or len(result) != 4
                    or any(not isinstance(row, list) or len(row) != 3 for row in result)):
                raise RuntimeError("Incomplete handshake batch")
        except (RuntimeError, EOFError, OSError) as exc:
            # No per-session timings survived this batch. Retain its duration
            # and failure type, without logging CDP errors or inventing opens.
            sid = None
            elapsed = round((time.monotonic() - start) * 1000)
            result = [[elapsed, type(exc).__name__, None] for _ in range(4)]
        print("HS_BATCH", i, json.dumps(result), flush=True)
        failures += sum(status != "ready" or (mode == "direct" and attempts != 1)
                        for _, status, attempts in result)
        if i + 1 < batches:
            time.sleep(0.08)
    if failures:
        raise RuntimeError(f"{failures}/{4 * batches} WebTransport handshake probes failed")


def isolated_repair(probe):
    """Require the exact held P5 to unlock P6 while all following deltas are still held."""
    held = probe.get("heldVideo", [])
    if len(held) < 2 or any(at is None for _, at in held):
        return None
    try:
        info = probe["isolated"]
        p5, p6 = probe["delayed"], info["next"]
        wire = dict(probe["wireVideo"])
        start = wire[p5]
        times = dict(successor=wire[p6], request=info["request"], authenticated=dict(probe["repairs"])[p5],
                     decoded=dict(probe["decoded"]["video"])[p5], nextDraw=dict(probe["output"]["video"])[p6],
                     release=min(at for _, at in held[1:]), original=held[0][1], duplicate=info["duplicate"])
    except KeyError:
        return None
    points = [start, *times.values()]
    if points != sorted(points) or times["nextDraw"] >= min(start + 340, times["release"]):
        return None
    return {k: round(v - start, 2) for k, v in times.items()}


def merge_authenticated_repairs(probe):
    """Retain original arrivals and use the first usable copy for decode causality."""
    wire = probe["received"]["video"]
    recovered = probe["repairs"]
    arrival = dict(wire)
    if len(arrival) != len(wire) or len(dict(recovered)) != len(recovered):
        raise RuntimeError("Ambiguous original or repaired timestamp")
    # The hold experiment intercepts a complete original before decryption.
    # Only an explicit timeout release or authenticated repair makes it usable.
    held = probe.get("heldVideo", [])
    if len(dict(held)) != len(held):
        raise RuntimeError("Ambiguous held timestamp")
    for pts, released in held:
        if type(pts) is not int or pts not in arrival:
            raise RuntimeError("Held frame without an original")
        original = arrival.pop(pts)
        if released is not None:
            if not math.isfinite(released) or released < original:
                raise RuntimeError("Invalid held frame release")
            arrival[pts] = released
    for pts, at in recovered:
        if type(pts) is not int or not math.isfinite(at):
            raise RuntimeError("Invalid repair observation")
        arrival[pts] = min(at, arrival.get(pts, math.inf))
    probe["wireVideo"] = wire
    probe["received"]["video"] = sorted(arrival.items(), key=lambda item: item[1])


def write_netem_frame_trace(path: Path, probes: list[dict], start_ms: float, end_ms: float):
    """Join single-layer video by LOC timestamp. Include rejected and undrawn frames."""
    stages = ("publish", "start", "opened", "write", "written", "closed", "received", "input", "decoded", "draw")
    if any("wireVideo" in p for p in probes):
        stages += ("wire", "recovered")

    def relative(at):
        return round(at - start_ms, 2) if at is not None and start_ms <= at <= end_ms + NETEM_TAIL_MS else ""

    with path.open("x", newline="", encoding="utf-8") as out:
        writer = csv.writer(out)
        writer.writerow(["sender", "receiver", "pts_us", "keyframe", "bytes", "queued", "in_flight",
                         "admitted", "error", "late", *(stage + "_ms" for stage in stages)])
        for i, tx in enumerate(probes):
            rx = probes[1-i]
            received = dict(rx["received"]["video"])
            wire, recovered = dict(rx.get("wireVideo", [])), dict(rx.get("repairs", []))
            inputs = dict(rx["trace"]["inputs"])
            late = set(rx["trace"]["late"])
            decoded = dict(rx["decoded"]["video"])
            drawn = dict(rx["output"]["video"])
            for frame in tx["trace"]["frames"]:
                if not start_ms <= frame["publish"] <= end_ms:
                    continue
                pts = frame["pts"]
                times = dict(frame, received=received.get(pts), input=inputs.get(pts),
                             decoded=decoded.get(pts), draw=drawn.get(pts),
                             wire=wire.get(pts), recovered=recovered.get(pts))
                writer.writerow([f"sender{i+1}", f"sender{2-i}", int(pts), int(frame["key"]), int(frame["bytes"]),
                                 int(frame["queued"]), int(frame["inFlight"]),
                                 int(frame["admitted"]) if "admitted" in frame else "", int(frame.get("error", False)),
                                 int(pts in late) if relative(received.get(pts)) != "" else "",
                                 *(relative(times.get(stage)) for stage in stages)])


KEY_BUDGET_COUNTERS = ("keyTargets", "keyReduced", "keyCritical", "keyBytes",
                       "keyParityZero", "keyParityOne", "keyParityTwo")
KEY_FEC_COUNTERS = ("videoBytes", "parityBytes", "paritySent", "parityReceived", "budgetSkipped",
                    "pressureSkipped", "protected", "partial", "recovered", "duplicates", "invalid", "expired")
IDR_COUNTERS = ("keyParityThree", "keyNarrow", "deliveryReduced", "thirdSent", "recoveredThree",
                "ackSent", "ackBytes", "ackReceived", "ackDelayMs", "ackInvalid")
ADAPTIVE_PRESETS = {"adaptive": "adaptive-fetch", "sliding": "adaptive-sliding", "idr": "adaptive-idr"}
KEY_FEC_MODES = ("full", *ADAPTIVE_PRESETS)
ADAPTIVE_COUNTERS = ("adaptiveEarly", "adaptiveDeferred")
SLIDING_COUNTERS = ("videoBytes", "parityBytes", "paritySent", "parityReceived", "overlappingSent",
                    "recovered", "duplicates", "invalid", "pressureSkipped", "budgetSkipped", "expired",
                    "decodedBeforeWire", "drawnBeforeWire")


def sliding_counters_ok(report):
    """Cumulative per-sender payload credit, independent of keyframe credit."""
    # Only the second equation of an admitted pair overlaps its predecessor.
    return (all(type(report.get(k)) is int and report[k] >= 0 for k in SLIDING_COUNTERS)
            and 0 < report["parityBytes"] * 100 <= 8 * report["videoBytes"]
            and 2 * report["overlappingSent"] <= report["paritySent"] > 0
            and report["parityReceived"] > 0 and not report["invalid"]
            and report["drawnBeforeWire"] <= report["decodedBeforeWire"] <= report["recovered"]
            <= report["parityReceived"])


def verify_sliding(uid, probe, failures):
    stats = probe.get("slidingFec")
    if not isinstance(stats, dict):
        failures.append(f"{uid} missing sliding parity instrumentation")
        return
    # Use the complete original stream, never the earlier merged receive timestamp.
    wire = dict(probe["received"]["video"])
    decoded = dict(probe["decoded"]["video"])
    drawn = dict(probe["output"]["video"])
    repairs = probe.get("slidingRepairs", [])
    if len(dict(repairs)) != len(repairs) or len(repairs) != stats.get("recovered"):
        failures.append(f"{uid} inconsistent sliding recovery timestamps")
    report = dict(stats, decodedBeforeWire=0, drawnBeforeWire=0)
    for pts, at in repairs:
        if pts in decoded and pts in wire and at <= decoded[pts] < wire[pts]:
            report["decodedBeforeWire"] += 1
            if pts in drawn and decoded[pts] <= drawn[pts] < wire[pts]:
                report["drawnBeforeWire"] += 1
    if not sliding_counters_ok(report):
        failures.append(f"{uid} missing or invalid sliding parity evidence or exceeded byte budget")
    if all(type(report.get(k)) is int for k in SLIDING_COUNTERS):
        print("CHROME_NETEM_SLIDING", uid, json.dumps({k: report[k] for k in SLIDING_COUNTERS}))


def key_counters_ok(report, mode, hold):
    """Check each publisher independently, before rounding or summing across tabs."""
    if mode == "budget" or mode in KEY_FEC_MODES:
        if not report["keyTargets"] or not report["keyBytes"] or (
                max(report["keyReduced"], report["keyCritical"]) > report["keyTargets"]):
            return False
    elif any(report[k] for k in KEY_BUDGET_COUNTERS):
        return False
    if report["held"] != int(bool(hold)) or report["heldRecovered"] != report["held"]:
        return False
    if mode not in KEY_FEC_MODES:
        return not any(report[k] for k in KEY_FEC_COUNTERS)
    third = 0
    if mode == "idr":
        third = report["thirdSent"]
        if not (0 < report["ackSent"] <= report["ackBytes"] and not report["ackInvalid"]
                and 0 < report["ackReceived"] <= report["ackDelayMs"] <= 2000 * report["ackReceived"]
                and report["deliveryReduced"] <= min(report["ackReceived"], report["keyTargets"])
                and third <= min(report["keyParityThree"], report["protected"], report["paritySent"] // 3)
                and report["recoveredThree"] <= min(report["recovered"], report["parityReceived"] // 3)
                and (hold != 3 or (third and report["recoveredThree"]))):
            return False
    return (0 < report["parityBytes"] * 100 <= 8 * report["videoBytes"]
            and 0 < report["protected"] <= report["paritySent"] <= 2 * report["protected"] + third
            and report["parityReceived"] > 0 and report["invalid"] == 0
            and report["recovered"] <= min(report["partial"], report["parityReceived"])
            and (not hold or (report["duplicates"] > 0 and report["recovered"] > 0)))


def key_hold_lead(event, hold):
    """Milliseconds between the verified canvas draw and release of the same IDR's tail."""
    if not (type(event.get("pts")) is int and event["pts"] >= 0
            and type(event.get("missing")) is int and event["missing"] == hold
            and type(event.get("bytes")) is int and 0 < event["bytes"] <= 720 * hold):
        return None
    times = [event.get(k) for k in ("authenticated", "decoded", "drawn", "release", "original")]
    if not all(type(v) in (float, int) and 0 <= v < 2**53 for v in times):
        return None
    auth, decoded, draw, release, original = times
    return release - draw if auth <= decoded <= draw < release <= original else None


def verify_key_recovery(users, probes, reports, mode, hold, failures):
    """Verify the sender budget and correlate a withheld tail with that exact receiver IDR."""
    if len(users) != 2 or len(probes) != 2 or len(reports) != 2:
        failures.append("Incomplete keyframe peer pair")
        return
    counters = KEY_BUDGET_COUNTERS + KEY_FEC_COUNTERS
    if mode == "idr":
        counters += IDR_COUNTERS + ("ackSkipped", "keyOversized")
    required = counters if mode in KEY_FEC_MODES else KEY_BUDGET_COUNTERS if mode == "budget" else ()
    for i, (uid, stats) in enumerate(zip(users, reports)):
        # Lifetime totals for byte credit, including any credit earned before the sample.
        report = {k: stats.get(k, 0) for k in counters}
        if any(k not in stats for k in required) or any(type(v) is not int or v < 0 for v in report.values()):
            failures.append(f"{uid} missing or invalid keyframe counters")
            continue
        report.update(held=0, heldRecovered=0)
        if hold:
            tx = probes[1-i].get("delayedKey", {})
            probe = probes[i]
            pts = tx.get("pts")
            event = dict(**tx, authenticated=dict(probe.get("repairs", [])).get(pts),
                         decoded=dict(probe["decoded"]["video"]).get(pts),
                         drawn=dict(probe["output"]["video"]).get(pts),
                         original=dict(probe.get("wireVideo", [])).get(pts))
            report["held"] = int(tx.get("missing") == hold and bool(tx.get("bytes")))
            report["heldRecovered"] = int(pts in probe.get("keyDuplicates", []) and key_hold_lead(event, hold) is not None)
            if not report["heldRecovered"]:
                failures.append(f"{uid} did not authenticate, decode and draw the held IDR before tail release")
            print("CHROME_NETEM_KEY_HOLD", uid, json.dumps(event))
        if not key_counters_ok(report, mode, hold):
            failures.append(f"{uid} invalid keyframe protection or exceeded byte budget")
        print("CHROME_NETEM_KEY", uid, json.dumps(report))


def capture_group_trace(cdp, sessions, trace, *, endpoint=None, window=None):
    # Snapshot each page in one JS turn so a new request cannot land
    # between reading its event list and its stream byte counts.
    script = ("({events: window.netemGroupEvents, writes: window.netemGroupWrites, "
              "at: performance.timeOrigin + performance.now()})")
    pages = [eval_await(cdp, sid, script) for sid in sessions]
    events = [tuple(event) for page in pages for event in page["events"]]
    events.sort(key=lambda event: event[0])
    snapshots = [page["at"] for page in pages]
    # A failed warmup has no sample. Timestamp it relative to the last
    # observation so pre-sample events keep their negative offsets.
    start, end = window if window is not None else (max(snapshots),) * 2
    trace.update(start_ms=start, end_ms=end, events=events)
    if endpoint is not None:
        trace.update(endpoint=endpoint, snapshots=snapshots, writes=[page["writes"] for page in pages])


def verify_netem_call(cdp, web_port, access_code, wt_url, sample_seconds=5, require_output=False,
                      *, frame_trace: Path | None = None, group_trace: dict | None = None,
                      uplink_close_ms=0,
                      trace_quic: bool = False, media_trace: dict | None = None,
                      camera_resolution="720p", camera_pacing=False, measure_quality=False,
                      fec_pct=0, fec_hold=None, video_delivery_ms=500, fec_window=0, repair_ms=0,
                      refresh_ms=0, repair_hold=None, temporal_layers=1, key_recovery="off", key_hold=0):
    """Exercise two real WebTransport connections over an impaired UDP proxy."""
    users = ["sender1", "sender2"]
    sessions = []
    passphrase = secrets.token_hex(12)
    if group_trace is not None:
        install = (ROOT_DIR / "scripts/chrome_group_trace.js").read_text(encoding="utf-8")
    if measure_quality:
        quality = (ROOT_DIR / "scripts/chrome_quality.js").read_text(encoding="utf-8")
        channel = secrets.token_hex(16)
    for uid in users:
        sid = create_page_session(cdp, f"https://127.0.0.1:{web_port}/meeting.html?room=netem&uid={uid}")
        sessions.append(sid)
        wait_meeting_ready(cdp, sid)
        if group_trace is not None:
            eval_await(cdp, sid, install + "(" + json.dumps(uid) + "," + json.dumps(trace_quic) + ")")
        if measure_quality:
            eval_await(cdp, sid, quality + "(" + json.dumps(uid) + "," + json.dumps(channel) + ")")
        # One camera layer prevents two renditions sharing a capture timestamp.
        options = dict(room="netem", uid=uid, mode="wt", videoMode="single720",
                       accessCode=access_code, e2eeKey=passphrase,
                       cameraResolution=camera_resolution, cameraPacing=camera_pacing,
                       cameraFecPct=fec_pct, videoDeliveryMs=video_delivery_ms,
                       cameraFecWindow=fec_window, repairMs=repair_ms, refreshMs=refresh_ms,
                       temporalLayers=temporal_layers, keyRecovery=key_recovery, keyHold=key_hold,
                       traceVideo=bool(frame_trace or media_trace is not None or repair_hold or key_hold or uplink_close_ms))
        if camera_resolution == "adaptive-ramp" and repair_ms == 100 and key_recovery in ADAPTIVE_PRESETS:
            # Exercise the lobby's own preset mapping, without a hidden recovery override.
            options["lobbyPreset"] = ADAPTIVE_PRESETS[options.pop("keyRecovery")]
        join_script = """
            (async (opts) => {
              const {LunaCastSession} = await import('./lunacast_client.js');
              const clock = () => performance.timeOrigin + performance.now();
              if (opts.videoDeliveryMs !== 500) {
                const subscribe = LunaCastSession.prototype.subscribeTrack;
                LunaCastSession.prototype.subscribeTrack = function(ns, name, options) {
                  if (/^video-720p(-h265)?-sframe$/.test(name)) {
                    probe.deliveryMs = opts.videoDeliveryMs;
                    options = {...options, deliveryTimeoutMs: opts.videoDeliveryMs};
                  }
                  return subscribe.call(this, ns, name, options);
                };
              }
              const probe = window.netemProbe = {
                handshake: {opens: []},
                endpoints: [], sizes: {audio: [], video: [], keyframe: []}, videoResolutions: [],
                sent: {audio: [], video: []}, received: {audio: [], video: []},
                decoded: {audio: [], video: []}, output: {audio: [], video: []},
                playback: {resumes: 0, suspends: 0, callbacks: [], worklet: [], fallback: []},
                opusDriftUs: 0, invalidOpusOutput: false,
                dropLate: {audio: [], video: []}, decoderInputs: {audio: [], video: []},
                keyframes: {submitted: [], received: [], late: [], decoded: []},
              };
              if (opts.cameraFecPct || opts.repairMs) {
                probe.repairs = [];
                probe.slidingRepairs = [];
                window.__lunacastMeeting.onCameraFecRecovered = ({pts, at, sliding}) => {
                  probe.repairs.push([pts, at]);
                  if (sliding) probe.slidingRepairs.push([pts, at]);
                };
              }
              const keyframePts = new Set();
              window.WebTransport = class extends WebTransport {
                constructor(url, options) {
                  const attempt = {status: 'pending'};
                  probe.handshake.opens.push(attempt);
                  const start = performance.now();
                  const settle = status => {
                    attempt.elapsedMs = performance.now() - start;
                    attempt.status = status;
                  };
                  try {
                    super(url, options);
                  } catch (err) {
                    settle('rejected');
                    throw err;
                  }
                  probe.endpoints.push(url);
                  // Observe the same ready promise without awaiting or replacing it.
                  this.ready.then(() => settle('ready'), () => settle('rejected'));
                  // Keep only time and numeric codes. Reasons can contain
                  // arbitrary remote text. A rejected close may lack a code.
                  this.closed.then(info => {
                    if (attempt.status === 'ready') probe.transportClose = {
                      afterMs: Math.round(performance.now() - start), code: info?.closeCode ?? null,
                    };
                  }, () => {
                    if (attempt.status === 'ready') probe.transportClose = {
                      afterMs: Math.round(performance.now() - start), rejected: true,
                    };
                  });
                }
                close(info) {
                  if (!probe.transportClose && info) probe.localCloseCode = info.closeCode ?? 0;
                  return super.close(info);
                }
              };
              // Trace only this test page. The SDK passes the same Uint8Array
              // from publishLocFrame to the queued action. Stream creation
              // runs synchronously up to the first await in _execUniAction.
              const trace = opts.traceVideo ? (probe.trace = {frames: [], inputs: [], late: []}) : null;
              delete opts.traceVideo;
              const pending = trace && new WeakMap();
              let allowance = 0, profile = 0;
              const {keyShardLayout, CameraKeyBudget} = await import('./camera_send.js');
              if (opts.keyHold) {
                const {CameraKeyFec} = await import('./key_fec.js');
                const estimate = CameraKeyBudget.prototype.parity;
                CameraKeyBudget.prototype.parity = function(...args) {
                  allowance = estimate.apply(this, args);
                  profile = this.profile;
                  return allowance;
                };
                const duplicate = CameraKeyFec.prototype.duplicate;
                probe.keyDuplicates = [];
                CameraKeyFec.prototype.duplicate = function(ev, ...args) {
                  const ignored = duplicate.call(this, ev, ...args);
                  if (ignored && !ev.keyRecovered) probe.keyDuplicates.push(Number(ev.timestampUs));
                  return ignored;
                };
              }
              if (trace) {
                let opening;
                const execute = LunaCastSession.prototype._execUniAction;
                LunaCastSession.prototype._execUniAction = function(act) {
                  opening = pending.get(act.payload);
                  if (opening?.obj === 5 && probe.hold === 'publisher') {
                    probe.hold = null;
                    probe.delayed = opening.pts;
                    opening = undefined;
                    return new Promise(done => setTimeout(done, 843)).then(() => this._execUniAction(act));
                  }
                  if (opening?.key && probe.keyHold && !probe.delayedKey && this.keyFec?.accepted &&
                      this.keyFec.credit >= (probe.keyHold === 3 ? 340000 : 230000) &&
                      opening.allowance >= probe.keyHold) {
                    const {count, size} = keyShardLayout(opening.bytes, opening.profile);
                    opening.holdBytes = opening.bytes - (count - probe.keyHold) * size;
                    probe.delayedKey = {pts: opening.pts, missing: probe.keyHold, bytes: opening.holdBytes};
                  }
                  if (opening) opening.start = clock();
                  try { return execute.call(this, act); }
                  finally { opening = undefined; }
                };
                const create = WebTransport.prototype.createUnidirectionalStream;
                WebTransport.prototype.createUnidirectionalStream = function(...args) {
                  const row = opening;
                  const promise = create.apply(this, args);
                  if (!row) return promise;
                  const failed = () => { row.error = true; };
                  // Observe the original promises. Completion is local to
                  // WebTransport and cannot establish packet delivery.
                  promise.then(stream => {
                    row.opened = clock();
                    const get = stream.getWriter;
                    stream.getWriter = function() {
                      const writer = get.call(this);
                      for (const method of ['write', 'close']) {
                        const send = writer[method];
                        writer[method] = function(...data) {
                          if (method === 'write') row.write ??= clock();
                          if (method === 'close') row.fin = true;
                          // Delay only the requested ciphertext shards on the actual
                          // WT stream. The receiver gets the prefix and real parity streams.
                          let result;
                          if (method === 'write' && row.holdBytes && data[0].length >= row.bytes) {
                            const split = data[0].length - row.holdBytes;
                            result = send.call(this, data[0].subarray(0, split)).then(async () => {
                              await new Promise(resolve => setTimeout(resolve, 843));
                              probe.delayedKey.release = clock();
                              await send.call(this, data[0].subarray(split));
                            });
                          } else result = send.apply(this, data);
                          result.then(() => {
                            row[method === 'write' ? 'written' : 'closed'] = clock();
                          }, failed);
                          return result;
                        };
                      }
                      return writer;
                    };
                  }, failed);
                  return promise;
                };
              }
              const publish = LunaCastSession.prototype.publishLocFrame;
              LunaCastSession.prototype.publishLocFrame = function(frame) {
                const at = clock();
                if (!frame.isAudio && frame.isKeyframe) {
                  probe.keyframes.submitted.push(at);
                  // Two submissions may share a clock tick. Record the exact payload here.
                  probe.sizes.keyframe.push([frame.payload.byteLength, at]);
                }
                const kind = frame.isAudio ? 'audio' : 'video';
                probe.sent[kind].push([Number(frame.timestampUs), at]);
                probe.sizes[kind].push([frame.payload.byteLength, at]);
                if (!trace || frame.isAudio) return publish.call(this, frame);
                const row = {pts: Number(frame.timestampUs), publish: at, key: !!frame.isKeyframe,
                             group: Number(frame.groupId), obj: Number(frame.objectId),
                             bytes: frame.payload.byteLength, queued: this.uniQueue.length,
                             inFlight: this.uniInFlight};
                if (opts.keyHold && row.key) Object.assign(row, {allowance, profile});
                trace.frames.push(row);
                pending.set(frame.payload, row);
                const result = publish.call(this, frame);
                result.then(r => { row.admitted = r.sent; }, () => { row.error = true; });
                return result;
              };
              const connect = LunaCastSession.prototype.connect;
              LunaCastSession.prototype.connect = function(opts) {
                const handle = this.onEvent;
                let latestWitnessGroup = -1n;
                this.onEvent = ev => {
                  if (ev.type === 'MediaFrame' && /^(audio|video)-/.test(ev.track.name)) {
                    const kind = ev.track.name.startsWith('audio') ? 'audio' : 'video';
                    const at = clock(), pts = Number(ev.timestampUs);
                    probe.received[kind].push([pts, at]);
                    // Arm on a fresh P5. A reordered P6 or P7 may already
                    // have reached this tab by the time P5 arrives.
                    if (kind === "video" && ev.objectId > 5n && ev.groupId > latestWitnessGroup) {
                      latestWitnessGroup = ev.groupId;
                    }
                    if (kind === "video" && ev.objectId === 5n && (probe.hold === "subscriber" ||
                        (probe.hold === "isolated" && ev.groupId > latestWitnessGroup))) {
                      if (probe.hold === "isolated") {
                        probe.isolated = {group: String(ev.groupId), until: at + 340};
                      }
                      probe.hold = null;
                      probe.delayed = pts;
                      probe.heldVideo = [[pts, null]];
                      ev.receivedAtMs = performance.now();
                      setTimeout(() => {
                        probe.heldVideo[0][1] = clock();
                        handle.call(this, ev);
                      }, 843);
                      return;
                    }
                    const isolated = probe.isolated;
                    if (kind === "video" && isolated && String(ev.groupId) === isolated.group) {
                      if (ev.objectId === 6n) isolated.next = pts;
                      if (ev.objectId > 6n && at < isolated.until) {
                        const held = [pts, null];
                        probe.heldVideo.push(held);
                        ev.receivedAtMs = performance.now();
                        setTimeout(() => {
                          held[1] = clock();
                          handle.call(this, ev);
                        }, Math.ceil(isolated.until - at));
                        return;
                      }
                    }
                    if (ev.schedule.kind === 'DropLate') {
                      probe.dropLate[kind].push(at);
                      if (trace && kind === 'video') trace.late.push(pts);
                    }
                    if (kind === 'video' && ev.isKeyframe) {
                      keyframePts.add(pts);
                      probe.keyframes.received.push(at);
                      if (ev.schedule.kind === 'DropLate') probe.keyframes.late.push(at);
                    }
                  }
                  return handle.call(this, ev);
                };
                return connect.call(this, opts);
              };
              // Only count successfully drawn remote decoder outputs. A late
              // reference can restore the decoder without reaching the canvas.
              const decoded = new WeakSet();
              const draw = CanvasRenderingContext2D.prototype.drawImage;
              CanvasRenderingContext2D.prototype.drawImage = function(frame, ...args) {
                const result = draw.call(this, frame, ...args);
                if (decoded.delete(frame)) probe.output.video.push([frame.timestamp, clock()]);
                return result;
              };
              window.VideoDecoder = class extends VideoDecoder {
                constructor(init) {
                  super({...init, output: frame => {
                    const at = clock();
                    decoded.add(frame);
                    probe.decoded.video.push([frame.timestamp, at]);
                    probe.videoResolutions.push([frame.displayWidth, frame.displayHeight, at]);
                    if (keyframePts.delete(frame.timestamp)) probe.keyframes.decoded.push(at);
                    init.output(frame);
                  }});
                }
                decode(chunk) {
                  super.decode(chunk);
                  const at = clock();
                  probe.decoderInputs.video.push(at);
                  if (trace) trace.inputs.push([chunk.timestamp, at]);
                }
              };
              // Chrome timestamps Opus output by cumulative sample count, even
              // across lost inputs. Pair each 20 ms output with its packet in
              // decoder order to preserve the original LOC timestamp.
              // Track PCM submissions inside the synchronous decoder callback.
              // This measures queue admission, not physical speaker playback.
              let audioPts, playbackContext;
              const playback = probe.playback;
              window.AudioContext = class extends AudioContext {
                constructor(...args) { super(...args); playbackContext = this; }
                suspend() { playback.suspends++; return super.suspend(); }
                resume() { playback.resumes++; return super.resume(); }
              };
              const queued = path => {
                if (audioPts === undefined) return;
                const at = clock();
                probe.output.audio.push([audioPts, at]);
                path.push(at);
              };
              const post = MessagePort.prototype.postMessage;
              MessagePort.prototype.postMessage = function(...args) {
                const pcm = audioPts !== undefined && args[0] instanceof Float32Array;
                const result = post.apply(this, args);
                if (pcm) queued(playback.worklet);
                return result;
              };
              const start = AudioBufferSourceNode.prototype.start;
              AudioBufferSourceNode.prototype.start = function(...args) {
                const result = start.apply(this, args);
                queued(playback.fallback);
                return result;
              };
              window.AudioDecoder = class extends AudioDecoder {
                constructor(init) {
                  const pending = [];
                  super({...init, output: frame => {
                    const pts = pending.shift();
                    if (pts === undefined || frame.numberOfFrames !== 960 || frame.sampleRate !== 48000) {
                      probe.invalidOpusOutput = true;
                    } else {
                      const at = clock();
                      probe.decoded.audio.push([pts, at]);
                      playback.callbacks.push([at, playbackContext?.state ?? "absent"]);
                      probe.opusDriftUs = Math.max(probe.opusDriftUs, Math.abs(pts - frame.timestamp));
                    }
                    audioPts = pts;
                    try { init.output(frame); } finally { audioPts = undefined; }
                  }});
                  this.pending = pending;
                }
                decode(chunk) {
                  super.decode(chunk);
                  this.pending.push(chunk.timestamp);
                  probe.decoderInputs.audio.push(clock());
                }
              };
              // Exercise the actual lobby preset for the adaptive slow start.
              if (opts.cameraResolution === 'adaptive-ramp') {
                const menu = document.getElementById('videoModeSelect');
                const preset = opts.lobbyPreset ?? (opts.repairMs === 100 ? 'adaptive-repair' : opts.cameraResolution);
                menu.value = preset;
                if (menu.value !== preset) throw Error('Missing adaptive preset');
                if (opts.repairMs === 100) delete opts.repairMs;
                delete opts.lobbyPreset;
                delete opts.videoMode;
                delete opts.cameraResolution;
              }
              const joinStarted = performance.now();
              try {
                await window.__lunacastMeeting.join(opts);
              } finally {
                probe.handshake.joinMs = performance.now() - joinStarted;
              }
              return probe.handshake;
            })(""" + json.dumps(options) + ")"
        timing = None
        try:
            timing = eval_await(cdp, sid, join_script)
            joined = eval_await(cdp, sid, "window.__lunacastMeeting.snapshot().joined")
        except Exception:
            # Preserve a thrown join or a lost CDP connection. Missing browser
            # timings must not be counted as zero attempts or zero latency.
            if timing is None:
                try:
                    timing = eval_await(cdp, sid, "window.netemProbe?.handshake", timeout=1)
                except Exception:
                    pass
            report_netem_handshake(uid, False, timing)
            raise
        report_netem_handshake(uid, joined, timing)
        if not joined:
            reason = eval_await(cdp, sid, "document.getElementById('lobbyError').textContent")
            raise RuntimeError(f"{uid} could not join netem meeting: {reason}")
    try:
        for i, sid in enumerate(sessions):
            poll_snapshot(
                cdp, sid, lambda s: s["joined"] and s["transport"] == "WebTransport"
                and s["remoteParticipants"] == [users[1 - i]] and s["e2eeEnabled"]
                and s["stats"]["decodedVideoFrames"] >= 2 and s["stats"]["decodedAudioFrames"] >= 2,
                f"{users[i]} decoding encrypted media over impaired WebTransport", timeout=20,
            )
    except RuntimeError:
        if group_trace is not None:
            try:
                capture_group_trace(cdp, sessions, group_trace, endpoint=wt_url if trace_quic else None)
            except Exception as err:
                # Still collect SFU events if the browser is unresponsive.
                at = time.time() * 1000
                group_trace.update(start_ms=at, end_ms=at, events=[])
                print("Incomplete warmup trace", type(err).__name__, file=sys.stderr)
        for uid, sid in zip(users, sessions):
            try:
                probe = eval_await(cdp, sid, "window.netemProbe")
                print("CHROME_NETEM_KEYFRAMES", uid, netem_diagnostics(probe, 0, math.inf)["keyframes"])
            except Exception as err:
                print("Missing warmup diagnostics", uid, type(err).__name__, file=sys.stderr)
        raise
    if video_delivery_ms != 500:
        for uid, sid in zip(users, sessions):
            if eval_await(cdp, sid, "window.netemProbe.deliveryMs") != video_delivery_ms:
                raise RuntimeError(f"{uid} did not subscribe with the requested video timeout")
    initial_extra = {}
    for uid, sid in zip(users, sessions):
        if repair_ms or temporal_layers > 1:
            initial_extra[uid] = eval_await(cdp, sid, "window.__lunacastMeeting.snapshot()")
        if key_hold:
            eval_await(cdp, sid, "window.netemProbe.keyHold=" + str(key_hold))
        if repair_hold == "isolated":
            # Match the admitted FETCH to this gap, even if another group
            # also generated a single-successor request during the call.
            eval_await(cdp, sid, """
                (async () => {
                  const {CameraRepair} = await import('./camera_repair.js');
                  const {request, duplicate} = CameraRepair.prototype;
                  CameraRepair.prototype.request = function(ev, objectId, ...args) {
                    const before = this.stats.singleSuccessor;
                    const result = request.call(this, ev, objectId, ...args);
                    const held = window.netemProbe.isolated;
                    if (held && String(ev.groupId) === held.group && objectId === 5n &&
                        ev.objectId === 6n && this.stats.singleSuccessor > before) {
                      held.request = performance.timeOrigin + performance.now();
                    }
                    return result;
                  };
                  CameraRepair.prototype.duplicate = function(ev) {
                    const result = duplicate.call(this, ev);
                    const {isolated, delayed} = window.netemProbe;
                    if (result && !ev.fetched && isolated && ev.objectId === 5n &&
                        String(ev.groupId) === isolated.group && Number(ev.timestampUs) === delayed) {
                      isolated.duplicate = performance.timeOrigin + performance.now();
                    }
                    return result;
                  };
                })()
            """)
        if repair_hold:
            eval_await(cdp, sid, "window.netemProbe.hold=" + json.dumps(repair_hold))
    if fec_pct:
        initial_fec = {}
        for uid, sid in zip(users, sessions):
            stats = eval_await(cdp, sid, "window.__lunacastMeeting.snapshot().cameraFec")
            if not stats:
                raise RuntimeError(f"{uid} has no FEC instrumentation")
            initial_fec[uid] = stats
            if fec_hold:
                eval_await(cdp, sid, """
                    (async kind => {
                      const {CameraFec} = await import('./camera_fec.js');
                      const held = window.netemProbe.heldVideo = [];
                      const {holdOriginal, release} = CameraFec.prototype;
                      CameraFec.prototype.holdOriginal = function(ev) {
                        const blocked = holdOriginal.call(this, ev);
                        if (blocked) held.push([Number(ev.timestampUs), null]);
                        return blocked;
                      };
                      CameraFec.prototype.release = function(recovered) {
                        // A release after repair only exercises duplicate suppression.
                        if (this.held && !recovered) {
                          held.at(-1)[1] = performance.timeOrigin + performance.now();
                        }
                        return release.call(this, recovered);
                      };
                      window.__lunacastMeeting.holdCameraFec(kind);
                    })(""" + json.dumps(fec_hold) + ")")
    if uplink_close_ms:
        install = (ROOT_DIR / "scripts/chrome_uplink.js").read_text(encoding="utf-8")
        for sid in sessions:
            eval_await(cdp, sid, install + f"({uplink_close_ms}, {sample_seconds * 1000})")
    now = "performance.timeOrigin + performance.now()"
    start_ms = eval_await(cdp, sessions[0], now)
    if uplink_close_ms:
        for sid in sessions:
            eval_await(cdp, sid, f"window.uplinkStart={start_ms}")
    time.sleep(sample_seconds)
    end_ms = eval_await(cdp, sessions[0], now)
    time.sleep(NETEM_TAIL_MS / 1000)
    probes, failures = [], []
    key_reports = []
    for uid, sid in zip(users, sessions):
        snap = eval_await(cdp, sid, "window.__lunacastMeeting.snapshot()")
        # Capture the lifetime counter and its callback list in one JS turn.
        probe = eval_await(cdp, sid, "({...window.netemProbe, slidingFec: window.__lunacastMeeting.snapshot().slidingFec})"
                           if key_recovery == "sliding" else "window.netemProbe")
        if uplink_close_ms and probe.get("uplink", {}).get("hold_ms") != uplink_close_ms:
            failures.append(f"{uid} missing uplink injection counters")
        if "transportClose" in probe or "localCloseCode" in probe:
            closed = probe.get("transportClose", {})
            diag = {k: v for k, v in (("after_ms", closed.get("afterMs")), ("code", closed.get("code")),
                                      ("local_code", probe.get("localCloseCode"))) if type(v) is int}
            diag["rejected"] = closed.get("rejected") is True
            print("CHROME_NETEM_CLOSED", uid, json.dumps(diag))
        if key_recovery != "off":
            report = snap.get("cameraKey")
            if report is None:
                failures.append(f"{uid} missing keyframe instrumentation")
            key_reports.append(report or {})
        if key_recovery == "sliding":
            verify_sliding(uid, probe, failures)
        elif snap.get("slidingFec") is not None:
            failures.append(f"{uid} unexpected sliding parity in the control call")
        for active, key, label in [(repair_ms, "cameraRepair", "REPAIR"),
                                   (temporal_layers > 1, "cameraTemporal", "TEMPORAL")]:
            if not active:
                continue
            stats = snap.get(key)
            if not stats or not initial_extra[uid].get(key):
                failures.append(f"{uid} missing {label} instrumentation (joined={snap['joined']})")
                if key == "cameraRepair":
                    merge_authenticated_repairs(probe)
                continue
            baseline = initial_extra[uid][key]
            if key == "cameraRepair" and key_recovery in ADAPTIVE_PRESETS and not all(
                    type(stats.get(k)) is int and type(baseline.get(k)) is int
                    and stats[k] >= baseline[k] >= 0 for k in ADAPTIVE_COUNTERS):
                failures.append(f"{uid} missing or invalid adaptive FETCH counters")
                merge_authenticated_repairs(probe)
                continue
            totals = {k: v - baseline[k] for k, v in stats.items()}
            if key == "cameraRepair" and key_recovery in ADAPTIVE_PRESETS and (
                    sum(totals[k] for k in ADAPTIVE_COUNTERS) > totals["requests"]):
                failures.append(f"{uid} adaptive FETCH counters exceed issued requests")
            print("CHROME_NETEM_" + label, uid, json.dumps(totals))
            if totals["invalid"]:
                failures.append(f"{uid} invalid {label} observations")
            if key == "cameraRepair":
                merge_authenticated_repairs(probe)
                if repair_hold and (not totals["duplicates"] or not totals["recovered"]
                                    or (repair_hold == "publisher" and not totals["served"])):
                    failures.append(f"{uid} did not repair and deduplicate the held reference")
            elif not totals["base"] or not totals["enhancement"]:
                failures.append(f"{uid} missing temporal layer")
        if fec_pct and not snap.get("cameraFec"):
            merge_authenticated_repairs(probe)
            failures.append(f"{uid} lost FEC instrumentation (joined={snap['joined']})")
        elif fec_pct:
            stats = snap["cameraFec"]
            merge_authenticated_repairs(probe)
            totals = {k: v - initial_fec[uid][k] for k, v in stats.items()
                      if type(v) is int and k != "pct"}
            print("CHROME_NETEM_FEC", uid, json.dumps(dict(
                ready=stats["ready"], lifetimeParityBytes=stats["parityBytes"],
                lifetimeVideoBytes=stats["videoBytes"], **totals)))
            if (not stats["ready"] or not totals["parityReceived"] or totals["invalid"]
                    or stats["parityBytes"] * 100 > stats["videoBytes"] * fec_pct):
                failures.append(f"{uid} has inactive repair, invalid parity or exceeded the FEC budget")
            if fec_hold and not (totals["heldRecovered"] and totals["duplicates"]):
                failures.append(f"{uid} did not recover the held {fec_hold} and deduplicate its original")
        if measure_quality:
            score = eval_await(cdp, sid, f"window.netemQuality.finish({start_ms}, {end_ms})")
            if not score["samples"] or not all(math.isfinite(score[k]) for k in ("psnr_db", "ssim")):
                failures.append(f"{uid} has no aligned video quality samples")
            print("CHROME_NETEM_QUALITY", uid, json.dumps(score))
        if (not snap["joined"] or not snap["e2eeEnabled"] or snap["transport"] != "WebTransport"
                or probe["endpoints"] != [wt_url] or snap["stats"]["e2eeAuthFailures"]
                or not snap["stats"]["e2eeDecryptedFrames"] or not snap["stats"]["e2eeEncryptedFrames"]):
            # Keep retries distinct from failed authentication without
            # recording endpoint URLs, certificates or session material.
            failures.append(
                f"Expected an uninterrupted encrypted netem call for {uid} "
                f"(joined={snap['joined']}, WT={snap['transport'] == 'WebTransport'}, "
                f"opens={len(probe['endpoints'])}, "
                f"single_expected_open={probe['endpoints'] == [wt_url]}, "
                f"unexpected_endpoint={any(url != wt_url for url in probe['endpoints'])}, "
                f"encrypted={snap['e2eeEnabled']}, auth_errors={snap['stats']['e2eeAuthFailures']}, "
                f"rx={snap['stats']['e2eeDecryptedFrames']}, tx={snap['stats']['e2eeEncryptedFrames']})"
            )
        probes.append(probe)
    if key_recovery != "off":
        verify_key_recovery(users, probes, key_reports, key_recovery, key_hold, failures)
    if repair_hold:
        for i, probe in enumerate(probes):
            rx = probes[1-i] if repair_hold == "publisher" else probe
            pts = probe.get("delayed")
            if pts is None or pts not in dict(rx["repairs"]) or pts not in dict(rx["decoded"]["video"]):
                failures.append(f"{users[i]} held P5 was not repaired and decoded")
            if repair_hold == "isolated":
                evidence = isolated_repair(rx)
                if evidence is None:
                    failures.append(f"{users[i]} missing single-successor P5 repair before later frames resumed")
                else:
                    print("CHROME_NETEM_ISOLATED", users[i], json.dumps(evidence))
    if media_trace is not None:
        media_trace.update(start_ms=start_ms, end_ms=end_ms, endpoint=wt_url,
                           frames=[p["trace"]["frames"] for p in probes],
                           received=[p["received"]["video"] for p in probes],
                           wire=[p.get("wireVideo", p["received"]["video"]) for p in probes],
                           recovered=[p.get("repairs", []) for p in probes],
                           draws=[p["output"]["video"] for p in probes])
    if group_trace is not None:
        capture_group_trace(cdp, sessions, group_trace, endpoint=wt_url if trace_quic else None,
                            window=(start_ms, end_ms))
    if frame_trace is not None:
        write_netem_frame_trace(frame_trace, probes, start_ms, end_ms)
    report_netem_call(users, probes, start_ms, end_ms, sample_seconds, failures, require_output=require_output)
    for sid in sessions:
        eval_await(cdp, sid, "window.__lunacastMeeting.leave()")


def main(*, signing_seed: str | None = None, netem_port: int | None = None,
         sample_seconds: int = 5, require_output: bool = False, handshake_batches: int = 0,
         handshake_mode: str = "sdk", frame_trace: Path | None = None,
         group_trace: dict | None = None, netlog: Path | None = None,
         media_trace: dict | None = None, camera_resolution="720p", camera_pacing=False,
         measure_quality=False, fec_pct=0, fec_hold=None, video_delivery_ms=500,
         fec_window=0, repair_ms=0, refresh_ms=0, repair_hold=None, temporal_layers=1, repair_fanout=None,
         key_recovery="off", key_hold=0, uplink_close_ms=0) -> int:
    signal.signal(signal.SIGTERM, lambda _sig, _frm: sys.exit(143))

    chrome_bin = find_chrome_binary()
    if not chrome_bin:
        print("ERROR: Chrome/Chromium binary not found (set CHROME_BIN)", file=sys.stderr)
        return 1

    lunacast_bin = ROOT_DIR / "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
    wasm_path = ROOT_DIR / "web/lunacast_wasm.wasm"
    if not lunacast_bin.exists() or not wasm_path.exists():
        print("ERROR: Build cmd/lunacast and web/lunacast_wasm.wasm first", file=sys.stderr)
        return 1

    remote = os.environ.get("LUNACAST_E2E_SFU_IP", "")
    loopback_workers = os.environ.get("LUNACAST_E2E_LOOPBACK_WORKERS", "")
    bind_host = meeting_bind_host(os.environ.get("LUNACAST_E2E_BIND_HOST", "127.0.0.1"), remote,
                                  loopback_workers)
    if remote:
        if not ipaddress.IPv4Address(remote).is_private:
            raise ValueError("Use an isolated local SFU address")
        quic_port, admin_port = 4433, 8080
        web_port = int(os.environ.get("LUNACAST_E2E_WEB_PORT", "18743"))
        wss_port = int(os.environ.get("LUNACAST_E2E_WSS_PORT", "8443"))
        lan_ip = None
    else:
        quic_port, admin_port, web_port = pick_meeting_ports(bind_host)
        wss_port = 0
        lan_ip = detect_lan_ipv4() if bind_host == "0.0.0.0" else None
    # The local rejoin fixture owns a disposable UDP proxy, on loopback only.
    rejoin = os.environ.get("LUNACAST_E2E_REJOIN")
    listen_port = quic_port
    if rejoin:
        if remote or not loopback_workers or bind_host != "127.0.0.1":
            raise ValueError("Rejoin testing requires a local loopback SFU")
        quic_port, listen_port = map(int, rejoin.split(","))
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
    access_code = secrets.token_hex(16)
    revocations = tls_dir / "revocations.log"
    revocations.write_bytes(b"lunacast-revocations-v1\n")
    revocations.chmod(0o600)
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

    sfu_proc = None
    sfu_args = [
        str(lunacast_bin),
        "--role=standalone",
        f"--workers={loopback_workers or 1}",
        "--high-throughput",
        f"--listen={bind_host}:{listen_port}",
        f"--revocation-file={revocations}",
        f"--admin-http=127.0.0.1:{admin_port}",
        f"--allowed-origins={','.join(allowed_origins)}",
        "--auto-room-catalog=true",
    ]

    web_env = os.environ.copy()
    web_env["LUNACAST_AUTH_ED25519_SEED_HEX"] = ed_seed_hex
    web_env["LUNACAST_MEETING_ACCESS_CODE"] = access_code
    state_file = tls_dir / "identity_ledger.json"

    def start_portal(endpoints: list[str]):
        return subprocess.Popen(
            [
                sys.executable,
                str(ROOT_DIR / "examples/meeting_dev_server.py"),
                "--development-only",
                f"--host={bind_host}",
                f"--port={web_port}",
                f"--web-dir={ROOT_DIR / 'web'}",
                f"--lunacast-bin={lunacast_bin}",
                *endpoints,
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

    web_proc = start_portal(web_endpoints)
    cdp: HttpsAwareCdpSession | None = None
    running_netem = False
    opener = build_direct_opener()
    try:
        # Bind the HTTPS port before workers request ephemeral loopback ports.
        # Static files need no SFU, so this isolates TLS from pin retrieval.
        wait_http_ok(opener, f"https://{alice_host}:{web_port}/meeting.html", process=web_proc)
        wait_http_ok(opener, f"https://127.0.0.1:{web_port}/lunacast_wasm.wasm", process=web_proc)
        if not remote:
            sfu_proc = subprocess.Popen(sfu_args, env=srv_env, stdout=sfu_log, stderr=subprocess.STDOUT, text=True)
        wait_http_ok(opener, f"{admin_url}/readyz", process=sfu_proc)
        wait_http_ok(opener, f"https://{alice_host}:{web_port}/api/config", process=web_proc, require_pin=True)

        quic_origins = [f"{sfu_host}:{quic_port}"]
        if remote and netem_port:
            quic_origins.append(f"{sfu_host}:{netem_port}")
        if lan_ip:
            quic_origins.append(f"{lan_ip}:{quic_port}")
        cdp = HttpsAwareCdpSession(chrome_bin, quic_origins, netlog=netlog)
        print(f"[INFO] {cdp.call('Browser.getVersion')['product']}, SFU={sfu_host}")
        if repair_fanout is not None:
            from chrome_repair_fanout import verify_repair_fanout
            running_netem = True
            repair_fanout.update(verify_repair_fanout(
                cdp, web_port, access_code, f"https://{sfu_host}:{quic_port}/moq", mode=key_recovery))
            return 0

        alice_url = f"https://{alice_host}:{web_port}/meeting.html?room=standup&uid=alice"
        bob_url = f"https://127.0.0.1:{web_port}/meeting.html?room=standup&uid=bob"

        alice_sid = create_page_session(cdp, alice_url)
        wait_meeting_ready(cdp, alice_sid)
        # Offset Bob's page timeOrigin by >350ms (> 250ms hard_snap_us) to prove per-publisher SlewClock isolation!
        time.sleep(0.36)
        bob_sid = create_page_session(cdp, bob_url)
        wait_meeting_ready(cdp, bob_sid)

        if os.environ.get("LUNACAST_E2E_PUBLICATION_TIMEOUT") == "1":
            # The next normal join uses the same page, room and publisher identity.
            timeout_probe = (ROOT_DIR / "scripts/chrome_publication.js").read_text(encoding="utf-8")
            opts = dict(room="standup", uid="alice", mode="wt", videoMode="720p", accessCode=access_code)
            state = eval_await(cdp, alice_sid, timeout_probe + "(" + json.dumps(opts) + ")", timeout=20)
            print("CHROME_PUBLICATION_TIMEOUT", json.dumps(state))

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

        probe = (ROOT_DIR / "scripts/chrome_simulcast.js").read_text(encoding="utf-8")
        eval_await(cdp, alice_sid, probe + "('publisher')")
        # 1. Cross-transport HTTPS WebTransport (`alice`, 1080p) <-> Same-Origin WSS Proxy (`bob`, 720p).
        eval_await(
            cdp,
            alice_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "alice", mode: "wt", videoMode: "1080p", accessCode: "{access_code}" }})',
        )
        # A 3.2 Mbps JWT funds Alice's 2.5 Mbps camera plus audio and upgrade
        # headroom. The higher priority screen share leaves only the 360p layer.
        eval_await(cdp, bob_sid, probe + "('subscriber')")
        eval_await(
            cdp,
            bob_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "bob", mode: "ws", videoMode: "720p", maxBitrateBps: 3200000, accessCode: "{access_code}" }})',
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

        if rejoin:
            # The MoonBit harness stops only Alice's UDP path. Bob stays
            # connected. Take the reference counters *after* rejoining so
            # buffered samples from the first session cannot pass this test.
            print("REJOIN_DISCONNECT", flush=True)
            if input() != "offline":
                raise RuntimeError("Missing simulated outage")
            eval_await(cdp, alice_sid, "window.__lunacastMeeting.leave()")
            print("REJOIN_RESTORE", flush=True)
            if input() != "online":
                raise RuntimeError("Missing simulated recovery")
            eval_await(cdp, alice_sid,
                       'window.__lunacastMeeting.join(' + json.dumps(dict(
                           room="standup", uid="alice", mode="wt", videoMode="1080p",
                           accessCode=access_code)) + ')', timeout=30)
            current = "window.__lunacastMeeting.snapshot()"
            after = cdp.eval_json(alice_sid, current)
            if not after["joined"] or not {"video-360p", "video-1080p"}.issubset(after["publishedMedia"]) or not any(
                    name.startswith("audio") for name in after["publishedMedia"]):
                raise RuntimeError("Rejoin did not confirm audio and both camera tracks. " +
                                   cdp.eval_json(alice_sid, "document.getElementById('lobbyError').textContent"))
            for sid, other in [(alice_sid, "bob"), (bob_sid, "alice")]:
                before = cdp.eval_json(sid, current)["stats"]
                resumed = poll_snapshot(cdp, sid, lambda s: s["joined"]
                    and s["remoteParticipants"] == [other]
                    and s["stats"]["decodedAudioFrames"] >= before["decodedAudioFrames"] + 30
                    and s["stats"]["decodedVideoFrames"] >= before["decodedVideoFrames"] + 10
                    and s["stats"]["txVideoFrames"] > before["txVideoFrames"]
                    and s["stats"]["txAudioFrames"] > before["txAudioFrames"],
                    "sustained bidirectional media after an interrupted leave")
                print(f"[PASS] Media from {other} resumed after rejoin " +
                      f"audio=+{resumed['stats']['decodedAudioFrames'] - before['decodedAudioFrames']} " +
                      f"video=+{resumed['stats']['decodedVideoFrames'] - before['decodedVideoFrames']}")
            print("CHROME_REJOIN_OK", flush=True)
            return 0

        # 2. Dynamic 1080p Screen Share + `PUBLISH_DONE` unpublish across WT -> WSS.
        wait_camera_layer(cdp, bob_sid, 1, alice_sid)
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

        wait_camera_layer(cdp, bob_sid, 2, alice_sid)
        eval_await(cdp, alice_sid, "window.__lunacastMeeting.stopScreenShare()")
        bob_scr_gone = poll_snapshot(
            cdp,
            bob_sid,
            lambda s: len(s.get("remoteScreens", [])) == 0,
            "Bob removing Alice's screen share tile after PUBLISH_DONE",
            timeout=10.0,
        )
        print(f"[PASS] Screen Share Unpublish Cleanup: bob remoteScreens={bob_scr_gone['remoteScreens']}")
        print("CHROME_SIMULCAST_OK", json.dumps(wait_camera_layer(cdp, bob_sid, 3, alice_sid)))
        eval_await(cdp, bob_sid, "window.simulcastProbe.restore()")
        eval_await(cdp, alice_sid, "window.simulcastProbe.restore()")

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
        rejoin_mode = "wt" if remote else "auto"
        eval_await(
            cdp,
            bob_sid,
            f'window.__lunacastMeeting.join({{ room: "standup", uid: "bob", mode: "{rejoin_mode}", videoMode: "720p", accessCode: "{access_code}", e2eeKey: "{e2ee_secret}" }})',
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
            drop_idr = os.environ.get("LUNACAST_E2E_DROP_RATCHET_IDR") == "1"
            if drop_idr:
                install = (ROOT_DIR / "scripts/chrome_ratchet_loss.js").read_text(encoding="utf-8")
                for sid in [alice_sid, bob_sid]:
                    eval_await(cdp, sid, install)
                # Let both encoders leave the short refresh after the rate cut.
                time.sleep(1.4)
            for sid in [alice_sid, bob_sid]:
                eval_await(cdp, sid, "window.__lunacastMeeting.rotateE2eeRatchet()")
            for sid in [alice_sid, bob_sid]:
                start = cdp.eval_json(sid, "window.__lunacastMeeting.snapshot().stats.e2eeDecryptedFrames")
                poll_snapshot(
                    cdp, sid,
                    lambda s: s["e2eeEpoch"] == 1 and s["stats"]["e2eeDecryptedFrames"] >= start + 5,
                    "continued SFrame decryption after ratchet",
                )
                if drop_idr:
                    check_ratchet_recovery(cdp, sid)
            print("[PASS] SFrame epoch 1 ratchet and continued bidirectional decryption")
            for sid in [alice_sid, bob_sid]:
                eval_await(cdp, sid, "window.__lunacastMeeting.leave()")
            verify_group_call(cdp, web_port, access_code)
        else:
            verify_auto_camera_toggle(cdp, alice_sid, bob_sid)
            verify_auto_handoff(cdp, bob_sid, rejoin_bob)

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

        if remote and netem_port:
            # Serve a new portal configured and pinned to the proxy. Its CSP
            # permits just that WebTransport endpoint, like a normal meeting.
            terminate_proc(web_proc)
            netem_url = f"https://{sfu_host}:{netem_port}/moq"
            web_proc = start_portal([f"--wt-url={netem_url}"])
            wait_http_ok(opener, f"https://127.0.0.1:{web_port}/api/config", process=web_proc, require_pin=True)
            running_netem = True
            try:
                verify_netem_call(cdp, web_port, access_code, netem_url, sample_seconds, require_output,
                                  uplink_close_ms=uplink_close_ms,
                                  frame_trace=frame_trace, group_trace=group_trace, trace_quic=bool(netlog),
                                  media_trace=media_trace, camera_resolution=camera_resolution,
                                  camera_pacing=camera_pacing, measure_quality=measure_quality,
                                  fec_pct=fec_pct, fec_hold=fec_hold, video_delivery_ms=video_delivery_ms,
                                  fec_window=fec_window, repair_ms=repair_ms, refresh_ms=refresh_ms,
                                  repair_hold=repair_hold, temporal_layers=temporal_layers,
                                  key_recovery=key_recovery, key_hold=key_hold)
            except Exception:
                if handshake_batches:
                    # A failed call can still be publishing. Isolate the probe
                    # from those tabs and preserve the original call failure.
                    cdp.close()
                    cdp = None
                    cdp = HttpsAwareCdpSession(chrome_bin, quic_origins)
                    verify_netem_handshakes(cdp, web_port, netem_url, handshake_batches, handshake_mode)
                raise
            if handshake_batches:
                if netlog:
                    # The trace must contain exactly the two meeting sessions.
                    cdp.close()
                    cdp = None
                    cdp = HttpsAwareCdpSession(chrome_bin, quic_origins)
                verify_netem_handshakes(cdp, web_port, netem_url, handshake_batches, handshake_mode)
        print("CHROME_MEETING_E2E_OK")
        return 0
    except Exception:
        # The netem tabs have dedicated aggregate diagnostics. Avoid dumping
        # unrelated earlier sessions and raw server logs for this call.
        if running_netem:
            raise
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
