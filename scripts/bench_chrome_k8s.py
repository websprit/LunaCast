#!/usr/bin/env python3
"""Run Chrome against an isolated OrbStack SFU Pod in an existing namespace.

Requires a validation image, release cmd/lunacast and bench/udp_netem_proxy,
built web Wasm SDK, Google Chrome, kubectl and openssl. Chrome reaches LunaCast
directly over QUIC and WSS. A separate two-way SFrame call uses an impaired
WebTransport path. Local portals and forwards listen only on loopback.
"""

from __future__ import annotations

import argparse
from contextlib import ExitStack
import csv
import json
import math
import os
from pathlib import Path
import re
import secrets
import signal
import subprocess
import sys
import tempfile

import e2e_chrome_meeting as meeting
import e2e_chrome_webtransport as wt
from chrome_quic_trace import control_events
from chrome_media_trace import write_media_trace

# Keep these bidirectional UDP profiles aligned with bench_netem_matrix.sh.
NETEM_PROFILES = {
    "loss1_rtt30": {"loss-pct": 1, "rtt-ms": 30, "jitter-ms": 5, "reorder-pct": 0},
    "loss5_rtt60_reord2": {"loss-pct": 5, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2},
    "loss8_rtt60_reord2": {"loss-pct": 8, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2},
    "loss10_rtt60_reord2": {"loss-pct": 10, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2},
    "loss20_rtt60_reord2": {"loss-pct": 20, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2},
    "burst120": {"loss-pct": 5, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2,
                 "cycle-ms": 5000, "burst-ms": 120},
    "burst250": {"loss-pct": 20, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2,
                 "cycle-ms": 6000, "burst-ms": 250},
    "burst420": {"loss-pct": 20, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2,
                 "cycle-ms": 6000, "burst-ms": 420},
    "dip384": {"loss-pct": 5, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2,
               "cycle-ms": 10000, "dip-ms": 3000, "dip-kbps": 384, "queue-bytes": 12288},
}
KEY_RECOVERY_MODES = ("off", "selective", "budget", *meeting.KEY_FEC_MODES)


def key_recovery_error(mode, hold, *, repair_ms, camera_resolution, fec_pct, temporal_layers, repair_hold):
    """Use the same allowed combinations for new calls and imported profile records."""
    if mode != "off":
        if not repair_ms or camera_resolution != "adaptive-ramp":
            return "--key-recovery requires --repair-ms and --camera-resolution adaptive-ramp"
        if fec_pct or temporal_layers > 1:
            return "Run --key-recovery separately from --camera-fec-pct and --temporal-layers"
    if hold and (mode not in meeting.KEY_FEC_MODES or repair_hold):
        return "--key-hold requires keyframe parity and cannot be combined with --repair-hold"
    if hold == 3 and mode != "idr":
        return "Three missing shards require --key-recovery idr"
    if mode == "sliding" and repair_hold:
        return "Use --key-recovery adaptive for --repair-hold to isolate FETCH from sliding parity"
    if repair_hold == "isolated" and mode != "adaptive":
        return "--repair-hold isolated requires --key-recovery adaptive"
    return None


def write_group_trace(path: Path, trace: dict, log: str):
    """Keep both clocks relative to Chrome sample start. Preserve unpaired events."""
    events = []
    for at, source, event, value in trace["events"]:
        if (source not in ("sender1", "sender2") or event not in {
                "request", "request_ok", "request_rejected", "request_error",
                "publisher_request", "publisher_resume", "publisher_pause",
                "encode_forced", "encode_periodic", "publish_idr", "receive_idr",
        } or not math.isfinite(at) or value is not None and type(value) is not int):
            raise ValueError("Unexpected browser group event")
        events.append((at, source, "chrome", event, value))
    for at, source, event, seq in trace.get("quic", ()):
        if (source not in ("sender1", "sender2") or event not in ("quic_first", "quic_repeat", "quic_lost")
                or not math.isfinite(at) or type(seq) is not int):
            raise ValueError("Unexpected QUIC event")
        events.append((at, source, "quic", event, seq))
    for line in log.splitlines():
        match = re.fullmatch(
            r"LUNA_GROUP ([0-9]+) ([12]) "
            r"(receive|enqueue|reject|dynacast|pause|held|resume|audio_bps|pto|cwnd|flight) ([0-9]+)", line)
        if match:
            at, sender, event, value = match.groups()
            events.append((int(at), "sender" + sender, "sfu", event, int(value)))
    if any(e[3] == "request_ok" for e in events) and not any(e[3] == "receive" for e in events):
        print("Warning: browser requests but no SFU receive events. Check image and pod logs.", file=sys.stderr)
    # Order within a millisecond is significant for the SFU. Preserve log order.
    events.sort(key=lambda e: e[0])
    with path.open("x", newline="", encoding="utf-8") as out:
        writer = csv.writer(out, lineterminator="\n")
        writer.writerow(["offset_ms", "publisher", "clock", "event", "value"])
        for at, source, clock, event, value in events:
            writer.writerow([f"{at - trace['start_ms']:.1f}", source, clock, event, value])


def finish_group_trace(path, trace, netlog, kubectl, name, media_path=None, media=None):
    """Preserve partial evidence even if log capture or playback fails."""
    problem = None
    try:
        log = subprocess.check_output(
            [*kubectl, "logs", f"pod/{name}", "-c", "chrome-sfu"], text=True, timeout=10,
        )
    except (OSError, subprocess.SubprocessError, UnicodeError) as exc:
        log, problem = "", exc
    if netlog and trace:
        try:
            trace["quic"] = control_events(netlog, trace)
        except (OSError, ValueError, KeyError, TypeError, IndexError) as exc:
            problem = exc
    if trace:
        write_group_trace(path, trace, log)
    if media:
        paths = {key: 0 for key in ("cache", "upstream", "join", "reply")}
        wire_bytes = 0
        priority = dict(promote=0, demote=0, retry=0)
        for line in log.splitlines():
            if stage := re.fullmatch(r"LUNA_IDR_PRIORITY [12] \d+ 0 \d+ (promote|demote|retry)", line):
                priority[stage[1]] += 1
            if re.fullmatch(r"LUNA_QUIC_CLOSE \d+ \d+ \d+", line):
                print(line)
            hit = re.fullmatch(r"LUNA_REPAIR \d+ [12] \d+ \d+ (cache|upstream|join|reply) \d+ (\d+)", line)
            if hit:
                stage, size = hit.groups()
                paths[stage] += 1
                if stage == "reply":
                    wire_bytes += int(size)
        if any(priority.values()):
            print("CHROME_NETEM_IDR_PRIORITY", json.dumps(priority))
        if any(paths.values()):
            print("CHROME_NETEM_FETCH_PATHS", json.dumps(dict(**paths, wire_bytes=wire_bytes)))
        write_media_trace(media_path, media, log, netlog)
    if problem:
        raise RuntimeError("Incomplete group trace. Preserved available events.") from problem


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--namespace", required=True)
    parser.add_argument("--image", required=True)
    parser.add_argument("--quic-engine", choices=("moonquic", "msquic", "quiche", "picoquic"), default="moonquic")
    parser.add_argument("--quic-cc", choices=("default", "newreno", "bbr"), default="default")
    parser.add_argument(
        "--profile", choices=NETEM_PROFILES,
        help="UDP impairment for the two-way SFrame call (default: loss1_rtt30)",
    )
    parser.add_argument(
        "--handshake-batches", type=int, default=0,
        help="After the call, run N batches of four parallel pinned WebTransport openings (requires --profile)",
    )
    parser.add_argument(
        "--handshake-mode", choices=("sdk", "direct"), default="sdk",
        help="Only for --handshake-batches: SDK opening (default) or one native WebTransport attempt in 8 s",
    )
    parser.add_argument(
        "--netem-seed", type=int, default=20261209,
        help="Unsigned 64-bit UDP impairment seed, independent of credentials (default: %(default)s)",
    )
    parser.add_argument(
        "--sample-seconds", type=int, default=5,
        help="Seconds to measure after both peers decode, excluding the 1 s tail (minimum 5)",
    )
    parser.add_argument(
        "--require-output", action="store_true",
        help="Require 25 audio queue admissions/s and 10 canvas draws/s, with no gap of 1 s or longer",
    )
    parser.add_argument(
        "--frame-trace", type=Path, metavar="CSV",
        help="Write per-video-frame Chrome timings to a new CSV, including frames missing at the receiver",
    )
    parser.add_argument(
        "--group-trace", type=Path, metavar="CSV",
        help="Record Chrome and SFU keyframe feedback events in a new CSV, including startup and tail",
    )
    parser.add_argument(
        "--trace-quic", action="store_true",
        help="Add Chrome QUIC events to --group-trace or --media-trace using a temporary NetLog",
    )
    parser.add_argument("--media-trace", type=Path, metavar="CSV",
                        help="Join publisher, SFU ingress, egress, packet construction and subscriber timings")
    parser.add_argument("--camera-resolution", choices=("720p", "540p", "360p", "adaptive", "adaptive-ramp"),
                        default="720p", help="adaptive-ramp starts at 360p and one eighth of the target bitrate")
    parser.add_argument("--camera-pacing", action="store_true", help="Space captures using recent camera writes")
    parser.add_argument("--uplink-close-ms", type=int, choices=(0, 660, 980), default=0,
                        help="Hold WT media close completions in periodic windows and check publication gaps")
    parser.add_argument("--video-delivery-ms", type=int, default=500,
                        help="Video subscription delivery timeout in milliseconds (0 disables the deadline)")
    parser.add_argument("--measure-quality", action="store_true",
                        help="Measure decoded synthetic video against the captured reference on a 320x180 grid")
    parser.add_argument("--quic-media-policy", choices=("off", "priority", "expire", "both", "keyframe"), default="off",
                        help="Experimental MoonQUIC SFU scheduling and retirement policy")
    parser.add_argument("--camera-fec-pct", type=int, default=0,
                        help="Encrypted parity budget in percent of video bytes (0-25)")
    parser.add_argument("--camera-fec-window", type=int, choices=(0, 4), default=0,
                        help="Use a four-delta sliding XOR window in place of IDR/first-delta parity")
    parser.add_argument("--camera-fec-hold", choices=("key", "delta", "p5"),
                        help="Test-only erasure injection before authentication, requires --camera-fec-pct")
    parser.add_argument("--repair-ms", type=int, default=0,
                        help="Base FETCH delay of 40-240 ms (0 disables). Adaptive modes can use one immediate successor")
    parser.add_argument("--refresh-ms", type=int, default=0,
                        help="Fixed targeted refresh delay. At 0, adaptive and sliding use automatic timing")
    parser.add_argument("--repair-hold", choices=("subscriber", "publisher", "isolated"),
                        help="Delay P5 for 843 ms at receiver or before WT send. Isolated exposes only P6 for 340 ms")
    parser.add_argument("--key-recovery", choices=KEY_RECOVERY_MODES, default="off",
                        help="Add selective FETCH, keyframe budgeting, shard FEC, adaptive FETCH, sliding parity or adaptive IDR protection")
    parser.add_argument("--key-hold", type=int, choices=(1, 2, 3), default=0,
                        help="Withhold 1-2 keyframe shards, or up to 3 with idr")
    parser.add_argument("--temporal-layers", type=int, default=1, choices=(1, 2, 3),
                        help="H.264 temporal layers for the encrypted netem pair")
    parser.add_argument("--repair-fanout", nargs="?", choices=("full", "adaptive", "idr"), const="full",
                        help="Test shared FETCH with three receivers. The idr mode also checks keyframe receipts")
    args = parser.parse_args(argv)
    if args.repair_fanout and any((args.profile, args.trace_quic, args.handshake_batches, args.require_output,
                                   args.uplink_close_ms,
                                   args.media_trace, args.group_trace, args.frame_trace, args.measure_quality,
                                   args.camera_fec_pct, args.temporal_layers > 1, args.repair_ms, args.camera_pacing,
                                   args.camera_resolution != "720p", args.video_delivery_ms != 500,
                                   args.netem_seed != parser.get_default("netem_seed"),
                                   args.sample_seconds != parser.get_default("sample_seconds"))):
        parser.error("--repair-fanout uses a separate direct call. Omit two-party netem options")
    if args.quic_media_policy != "off" and args.quic_engine != "moonquic":
        parser.error("--quic-media-policy requires moonquic")
    if not 0 <= args.video_delivery_ms <= 60_000:
        parser.error("--video-delivery-ms must be 0-60000")
    if not 0 <= args.camera_fec_pct <= 25 or args.camera_fec_hold and not args.camera_fec_pct:
        parser.error("--camera-fec-pct must be 0-25 and positive for an erasure injection")
    if (args.camera_fec_window and not args.camera_fec_pct or args.camera_fec_hold and
            bool(args.camera_fec_window) != (args.camera_fec_hold == "p5")):
        parser.error("Window FEC requires a positive budget and only supports p5 injection")
    if args.repair_ms and not 40 <= args.repair_ms <= 240:
        parser.error("--repair-ms must be 0 or 40-240")
    if args.refresh_ms and not (0 < args.repair_ms < args.refresh_ms <= 320):
        parser.error("--refresh-ms requires an earlier positive --repair-ms and must be <=320")
    if args.repair_hold and not args.repair_ms or args.repair_ms and args.camera_fec_pct:
        parser.error("Use --repair-ms for repair injection. Run FETCH and FEC separately")
    error = key_recovery_error(args.key_recovery, args.key_hold, repair_ms=args.repair_ms,
                               camera_resolution=args.camera_resolution, fec_pct=args.camera_fec_pct,
                               temporal_layers=args.temporal_layers, repair_hold=args.repair_hold)
    if error:
        parser.error(error)
    if args.trace_quic and not (args.group_trace or args.media_trace):
        parser.error("--trace-quic requires --group-trace or --media-trace")
    paths = set()
    for opt in ("group", "frame", "media"):
        path = getattr(args, opt + "_trace")
        if path:
            if path.resolve() in paths:
                parser.error("Trace outputs need distinct files")
            if path.exists():
                parser.error(f"--{opt}-trace needs a new file")
            paths.add(path.resolve())
    if args.handshake_batches < 0:
        parser.error("--handshake-batches must be nonnegative")
    if args.handshake_batches and not args.profile:
        parser.error("--handshake-batches requires --profile")
    args.profile = args.profile or "loss1_rtt30"
    if args.sample_seconds < 5:
        parser.error("--sample-seconds must be at least 5")
    if not 0 <= args.netem_seed < 2**64:
        parser.error("--netem-seed must be an unsigned 64-bit integer")
    return args


def main() -> int:
    args = parse_args()
    transport = [f"--quic-engine={args.quic_engine}"]
    if args.quic_cc != "default":
        transport.append(f"--quic-cc={args.quic_cc}")
    netem_port = 4443
    netem = {**NETEM_PROFILES[args.profile], "seed": args.netem_seed}
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    name = "chrome-sfu-" + secrets.token_hex(4)
    kubectl = ["kubectl", "--context", "orbstack", "-n", args.namespace]
    chrome = meeting.find_chrome_binary()
    if not chrome or not subprocess.check_output([chrome, "--version"], text=True).startswith("Google Chrome"):
        raise RuntimeError("Set CHROME_BIN to the installed Google Chrome binary")
    port, echo_udp, echo_http, moqt_admin, moqt_page, wasm_admin, wasm_page = wt.pick_free_ports(7)
    seed = secrets.token_hex(32)
    binary = meeting.ROOT_DIR / "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
    pub = subprocess.check_output(
        [str(binary), "token", "--print-ed25519-pub"],
        env={"PATH": os.environ["PATH"], "LUNACAST_AUTH_ED25519_SEED_HEX": seed},
        text=True, timeout=5,
    ).strip()
    env = {
        "LUNACAST_AUTH_JWT_ED25519_PUB": pub,
        "LUNACAST_AUTH_REQUIRED_ROOT": "room",
        "LUNACAST_ADMIN_TOKEN": secrets.token_hex(24),
        "LUNACAST_CLUSTER_SECRET": secrets.token_hex(32),
        "LUNACAST_CERT_SEED": secrets.token_hex(32),
    }
    with tempfile.TemporaryDirectory(prefix="lunacast-tls-") as tmp, ExitStack() as stack:
        cert, key = Path(tmp, "tls.crt"), Path(tmp, "tls.key")
        meeting.generate_openssl_self_signed(cert, key, [name])

        def create(kind: str, body: dict) -> None:
            doc = {"apiVersion": "v1", "kind": kind, "metadata": {"name": name}, **body}
            # Pass secrets only over stdin, never in argv or a manifest on disk.
            result = subprocess.run(
                [*kubectl, "create", "-f", "-"], input=json.dumps(doc), text=True,
                capture_output=True, timeout=30,
            )
            if result.returncode:
                detail = result.stderr.strip() if kind != "Secret" else "check permissions"
                raise RuntimeError(f"Cannot create {kind}/{name}: {detail}")
            stack.callback(subprocess.run, [
                *kubectl, "delete", f"{kind.lower()}/{name}", "--ignore-not-found", "--timeout=30s",
            ], check=True)

        create("Secret", {"stringData": {**env, "tls.key": key.read_text(), "tls.crt": cert.read_text()}})
        base = {
            "image": args.image, "imagePullPolicy": "Never",
            "securityContext": {"allowPrivilegeEscalation": False, "capabilities": {"drop": ["ALL"]}},
        }
        auth = {k: {"name": k, "valueFrom": {"secretKeyRef": {"name": name, "key": k}}} for k in env}

        def test_server(label: str, quic: int, admin: int, page: int) -> dict:
            # Raw MOQT and Wasm fixtures use unsigned frames and loopback-only admin.
            return {
                **base, "name": label, "command": ["/usr/local/bin/lunacast"],
                "args": [
                    "--role=standalone", "--workers=1", "--allow-unauthenticated=true",
                    *transport,
                    f"--listen=0.0.0.0:{quic}", f"--admin-http=127.0.0.1:{admin}",
                    f"--allowed-origins=http://127.0.0.1:{page}",
                ],
                "env": [auth["LUNACAST_ADMIN_TOKEN"], auth["LUNACAST_CLUSTER_SECRET"]],
            }

        create("Pod", {"spec": {
            "automountServiceAccountToken": False,
            "restartPolicy": "Never",
            "terminationGracePeriodSeconds": 5,
            "securityContext": {
                "runAsNonRoot": True, "runAsUser": 10001, "runAsGroup": 10001,
                "fsGroup": 10001, "seccompProfile": {"type": "RuntimeDefault"},
            },
            "containers": [{
                **base, "name": "chrome-sfu",
                "command": ["/usr/local/bin/lunacast"],
                "args": [
                    "--role=standalone", "--workers=1", "--server-mode=sfu",
                    *transport,
                    "--listen=0.0.0.0:4433", "--admin-http=0.0.0.0:8080",
                    "--ws-listen=0.0.0.0:8443", "--tls-cert-file=/tls/tls.crt",
                    "--tls-key-file=/tls/tls.key", "--auto-room-catalog=true",
                    "--allow-insecure-transport=true", "--high-throughput",
                    f"--allowed-origins=https://127.0.0.1:{port}",
                ],
                "env": list(auth.values()) + (
                    [{"name": "LUNACAST_TRACE_GROUP_UPDATES", "value": "1"}] if args.group_trace else []
                ) + (
                    [{"name": "LUNACAST_TRACE_MEDIA", "value": "1"}] if args.media_trace or args.repair_fanout else []
                ) + [{"name": "LUNACAST_QUIC_MEDIA_POLICY", "value": args.quic_media_policy}],
                "readinessProbe": {"httpGet": {"path": "/readyz", "port": 8080}, "periodSeconds": 1},
                "volumeMounts": [{"name": "tls", "mountPath": "/tls", "readOnly": True}],
            }, {
                **base, "name": "chrome-echo", "command": ["/usr/local/bin/wt_echo"],
                "args": [str(echo_udp), str(echo_http)],
            }, {
                **base, "name": "chrome-echo-proxy", "command": ["/usr/local/bin/udp_netem_proxy"],
                "env": [{"name": "POD_IP", "valueFrom": {"fieldRef": {"fieldPath": "status.podIP"}}}],
                "args": [f"--listen=$(POD_IP):{echo_udp}", f"--upstream=127.0.0.1:{echo_udp}"],
            }, {
                **base, "name": "chrome-sfu-proxy", "command": ["/usr/local/bin/udp_netem_proxy"],
                "args": [
                    f"--listen=0.0.0.0:{netem_port}", "--upstream=127.0.0.1:4433",
                    *(f"--{key}={value}" for key, value in netem.items()),
                ],
            }, test_server("chrome-moqt", 4434, moqt_admin, moqt_page),
               test_server("chrome-wasm", 4435, wasm_admin, wasm_page)],
            "volumes": [{"name": "tls", "secret": {
                "secretName": name, "defaultMode": 0o440,
                "items": [{"key": f, "path": f} for f in ("tls.crt", "tls.key")],
            }}],
        }})
        subprocess.run([*kubectl, "wait", "--for=condition=Ready", f"pod/{name}", "--timeout=45s"], check=True)
        effective_cc = None
        for container in ("chrome-sfu", "chrome-moqt", "chrome-wasm"):
            logs = subprocess.check_output(
                [*kubectl, "logs", f"pod/{name}", "-c", container], text=True, timeout=10,
            )
            ready = next((line for line in logs.splitlines() if line.startswith("LUNACAST_READY ")), "")
            fields = dict(item.split("=", 1) for item in ready.split() if "=" in item)
            cc = fields.get("quic_cc")
            if (fields.get("quic_engine") != args.quic_engine or not cc
                    or (args.quic_cc != "default" and args.quic_cc != cc)
                    or (effective_cc is not None and cc != effective_cc)):
                raise RuntimeError(f"Missing or unexpected QUIC engine/controller in {container}")
            effective_cc = cc
        ip = subprocess.check_output(
            [*kubectl, "get", f"pod/{name}", "-o", "jsonpath={.status.podIP}"], text=True,
        ).strip()
        if not ip:
            raise RuntimeError("SFU Pod did not receive an IP address")
        if args.repair_fanout:
            from chrome_repair_fanout import verify_repair_log
            os.environ.update(LUNACAST_E2E_SFU_IP=ip, LUNACAST_E2E_WEB_PORT=str(port),
                              LUNACAST_E2E_WSS_PORT="8443", CHROME_BIN=chrome)
            result = {}
            status = meeting.main(signing_seed=seed, repair_fanout=result, key_recovery=args.repair_fanout)
            if status == 0:
                verify_repair_log(result, subprocess.check_output(
                    [*kubectl, "logs", f"pod/{name}", "-c", "chrome-sfu"], text=True, timeout=10))
            return status
        # wt_echo serves a fixed loopback URL. Forward its UDP traffic without
        # impairment, and tunnel TCP for the echo page, admin APIs and WS QMUX.
        with ExitStack() as forwards:
            tcp = subprocess.Popen([
                *kubectl, "port-forward", "--address=127.0.0.1", f"pod/{name}",
                str(echo_http), str(moqt_admin), str(wasm_admin),
            ], stdout=subprocess.DEVNULL)
            forwards.callback(wt.terminate_proc, tcp)
            proxy = meeting.ROOT_DIR / "_build/native/release/build/websprit/lunacast/bench/udp_netem_proxy/udp_netem_proxy.exe"
            udp = subprocess.Popen([
                str(proxy), f"--listen=127.0.0.1:{echo_udp}", f"--upstream={ip}:{echo_udp}",
            ])
            forwards.callback(wt.terminate_proc, udp)
            wt.run_suite_wt_echo(chrome, echo_udp, echo_http)
            token = env["LUNACAST_ADMIN_TOKEN"]
            wt.run_suite_lunacast_moqt(chrome, wt.TestServer(ip, 4434, moqt_admin, moqt_page, token))
            wt.run_suite_web_wasm_sdk(chrome, wt.TestServer(ip, 4435, wasm_admin, wasm_page, token))
            print("ALL_CHROME_WEBTRANSPORT_E2E_PASSED")
        os.environ.update(
            LUNACAST_E2E_SFU_IP=ip,
            LUNACAST_E2E_WEB_PORT=str(port),
            LUNACAST_E2E_WSS_PORT="8443",
            CHROME_BIN=chrome,
        )
        proxy_log = subprocess.check_output(
            [*kubectl, "logs", f"pod/{name}", "-c", "chrome-sfu-proxy"], text=True, timeout=10,
        )
        expected = {f"{key.replace('-', '_')}={value}" for key, value in netem.items()}
        expected.update({"NETEM_PROXY_READY", f"listen=0.0.0.0:{netem_port}", "upstream=127.0.0.1:4433"})
        if not any(expected.issubset(line.split()) for line in proxy_log.splitlines()):
            raise RuntimeError(f"SFU proxy failed to confirm impairment profile {args.profile}")
        print("CHROME_NETEM_PROFILE", json.dumps({
            "profile": args.profile, "server_quic_engine": args.quic_engine,
            "server_quic_cc": effective_cc, "camera_resolution": args.camera_resolution,
            "camera_pacing": args.camera_pacing, "media_policy": args.quic_media_policy,
            "measure_quality": args.measure_quality, "fec_pct": args.camera_fec_pct,
            "fec_window": args.camera_fec_window, "repair_ms": args.repair_ms,
            "repair_hold": args.repair_hold, "refresh_ms": args.refresh_ms, "temporal_layers": args.temporal_layers,
            "key_recovery": args.key_recovery, "key_hold": args.key_hold,
            "uplink_close_ms": args.uplink_close_ms,
            "fec_hold": args.camera_fec_hold, "video_delivery_ms": args.video_delivery_ms, **netem,
        }))
        group_trace = {} if args.group_trace else None
        media_trace = {} if args.media_trace else None
        netlog = Path(tmp) / "netlog.json" if args.trace_quic else None
        try:
            return meeting.main(signing_seed=seed, netem_port=netem_port,
                                sample_seconds=args.sample_seconds, require_output=args.require_output,
                                handshake_batches=args.handshake_batches, handshake_mode=args.handshake_mode,
                                frame_trace=args.frame_trace, group_trace=group_trace, netlog=netlog,
                                media_trace=media_trace, camera_resolution=args.camera_resolution,
                                camera_pacing=args.camera_pacing, measure_quality=args.measure_quality,
                                fec_pct=args.camera_fec_pct, fec_hold=args.camera_fec_hold,
                                fec_window=args.camera_fec_window, repair_ms=args.repair_ms,
                                repair_hold=args.repair_hold, refresh_ms=args.refresh_ms,
                                key_recovery=args.key_recovery, key_hold=args.key_hold,
                                uplink_close_ms=args.uplink_close_ms,
                                temporal_layers=args.temporal_layers,
                                video_delivery_ms=args.video_delivery_ms)
        finally:
            if group_trace or media_trace:
                failed = sys.exc_info()[0] is not None
                try:
                    finish_group_trace(args.group_trace, group_trace, netlog, kubectl, name,
                                       args.media_trace, media_trace)
                except Exception as exc:
                    if not failed:
                        raise
                    print(f"Warning: incomplete diagnostic trace ({type(exc).__name__})", file=sys.stderr)


if __name__ == "__main__":
    raise SystemExit(main())
