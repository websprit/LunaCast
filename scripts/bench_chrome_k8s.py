#!/usr/bin/env python3
"""Run Chrome against an isolated OrbStack SFU Pod in an existing namespace.

Requires a validation image, release cmd/lunacast and bench/udp_netem_proxy,
built web Wasm SDK, Google Chrome, kubectl and openssl. Chrome reaches LunaCast
directly over QUIC and WSS. Local portals and forwards listen only on loopback.
"""

from __future__ import annotations

import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import sys
import tempfile

import e2e_chrome_meeting as meeting
import e2e_chrome_webtransport as wt


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--namespace", required=True)
    parser.add_argument("--image", required=True)
    args = parser.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    name = "chrome-sfu-" + secrets.token_hex(4)
    kubectl = ["kubectl", "--context", "orbstack", "-n", args.namespace]
    chrome = meeting.find_chrome_binary()
    if not chrome or not subprocess.check_output([chrome, "--version"], text=True).startswith("Google Chrome"):
        raise RuntimeError("Set CHROME_BIN to the installed Google Chrome binary")
    port, echo_udp, echo_http, moqt_admin, moqt_page, wasm_admin, wasm_page = wt.pick_free_ports(7)
    seed = secrets.token_hex(32)
    binary = meeting.ROOT_DIR / "_build/native/release/build/cmd/lunacast/lunacast.exe"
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
                    "--listen=0.0.0.0:4433", "--admin-http=0.0.0.0:8080",
                    "--ws-listen=0.0.0.0:8443", "--tls-cert-file=/tls/tls.crt",
                    "--tls-key-file=/tls/tls.key", "--auto-room-catalog=true",
                    "--allow-insecure-transport=true", "--high-throughput",
                    f"--allowed-origins=https://127.0.0.1:{port}",
                ],
                "env": list(auth.values()),
                "readinessProbe": {"httpGet": {"path": "/readyz", "port": 8080}, "periodSeconds": 1},
                "volumeMounts": [{"name": "tls", "mountPath": "/tls", "readOnly": True}],
            }, {
                **base, "name": "chrome-echo", "command": ["/usr/local/bin/wt_echo"],
                "args": [str(echo_udp), str(echo_http)],
            }, {
                **base, "name": "chrome-echo-proxy", "command": ["/usr/local/bin/udp_netem_proxy"],
                "env": [{"name": "POD_IP", "valueFrom": {"fieldRef": {"fieldPath": "status.podIP"}}}],
                "args": [f"--listen=$(POD_IP):{echo_udp}", f"--upstream=127.0.0.1:{echo_udp}"],
            }, test_server("chrome-moqt", 4434, moqt_admin, moqt_page),
               test_server("chrome-wasm", 4435, wasm_admin, wasm_page)],
            "volumes": [{"name": "tls", "secret": {
                "secretName": name, "defaultMode": 0o440,
                "items": [{"key": f, "path": f} for f in ("tls.crt", "tls.key")],
            }}],
        }})
        subprocess.run([*kubectl, "wait", "--for=condition=Ready", f"pod/{name}", "--timeout=45s"], check=True)
        ip = subprocess.check_output(
            [*kubectl, "get", f"pod/{name}", "-o", "jsonpath={.status.podIP}"], text=True,
        ).strip()
        if not ip:
            raise RuntimeError("SFU Pod did not receive an IP address")
        # wt_echo serves a fixed loopback URL. Forward its UDP traffic without
        # impairment, and tunnel TCP for the echo page, admin APIs and WS QMUX.
        with ExitStack() as forwards:
            tcp = subprocess.Popen([
                *kubectl, "port-forward", "--address=127.0.0.1", f"pod/{name}",
                str(echo_http), str(moqt_admin), str(wasm_admin),
            ], stdout=subprocess.DEVNULL)
            forwards.callback(wt.terminate_proc, tcp)
            proxy = meeting.ROOT_DIR / "_build/native/release/build/bench/udp_netem_proxy/udp_netem_proxy.exe"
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
        return meeting.main(signing_seed=seed)


if __name__ == "__main__":
    raise SystemExit(main())
