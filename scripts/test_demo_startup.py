"""Regression tests for meeting and simulcast startup without Chrome or a build."""
from __future__ import annotations

import io
import json
import os
from contextlib import ExitStack
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch
from urllib.error import URLError

import e2e_chrome_meeting as meeting
from meeting_dev_server import build_server_class


class PortalTests(unittest.TestCase):
    def test_numeric_bind_does_not_wait_for_reverse_dns(self):
        server, _ = build_server_class("127.0.0.1", 0, None)
        with patch("socket.getfqdn", side_effect=AssertionError("reverse DNS during bind")):
            with server(("127.0.0.1", 0), Mock()) as bound:
                self.assertEqual(bound.server_name, "127.0.0.1")
                self.assertEqual(bound.server_port, bound.socket.getsockname()[1])

    def test_loopback_default_and_explicit_lan(self):
        for host in ("127.0.0.1", "localhost"):
            for workers in ("", "1", "4"):
                self.assertEqual(meeting.meeting_bind_host(host, "", workers), "127.0.0.1")
        self.assertEqual(meeting.meeting_bind_host("0.0.0.0", "", ""), "0.0.0.0")
        for args in (("0.0.0.0", "10.0.0.2", ""), ("0.0.0.0", "", "4"), ("127.0.0.1", "", "3"),
                     ("127.0.0.1", "10.0.0.2", "1"), ("", "", ""), ("invalid", "", "")):
            with self.subTest(args=args), self.assertRaises(ValueError):
                meeting.meeting_bind_host(*args)

    def test_final_portal_and_sfu_arguments_and_start_order(self):
        with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
            root = Path(tmp)
            for name in ("web/lunacast_wasm.wasm",
                         "_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            stack.enter_context(patch.object(meeting, "ROOT_DIR", root))
            for name in ("signal.signal", "find_chrome_binary", "generate_openssl_self_signed",
                         "subprocess.run", "build_direct_opener", "terminate_proc"):
                stack.enter_context(patch(f"e2e_chrome_meeting.{name}"))
            stack.enter_context(patch.object(meeting, "pick_meeting_ports", return_value=(4100, 4101, 4102)))
            stack.enter_context(patch.object(meeting, "detect_lan_ipv4", return_value="192.168.1.2"))
            stack.enter_context(patch.object(meeting, "HttpsAwareCdpSession", side_effect=RuntimeError("stop")))
            events = []

            def start(args, **kwargs):
                events.append([arg for arg in args if arg.startswith(("--listen=", "--host=", "--admin-http="))])
                return Mock()

            def ready(_, url, **kwargs):
                events.append(url.rsplit("/", 1)[-1])

            stack.enter_context(patch.object(subprocess, "Popen", side_effect=start))
            stack.enter_context(patch.object(meeting, "wait_http_ok", side_effect=ready))
            for env, host in [({}, "127.0.0.1"), ({"LUNACAST_E2E_BIND_HOST": "0.0.0.0"}, "0.0.0.0")]:
                events.clear()
                with patch.dict(os.environ, env, clear=True), self.assertRaisesRegex(RuntimeError, "^stop$"):
                    meeting.main()
                self.assertEqual(events, [
                    [f"--host={host}"], "meeting.html", "lunacast_wasm.wasm",
                    [f"--listen={host}:4100", "--admin-http=127.0.0.1:4101"], "readyz", "config",
                ])

    def test_config_retries_slow_handshake_and_empty_pin(self):
        def response(pin):
            result = io.BytesIO(json.dumps({"certSha256": pin}).encode())
            result.status = 200
            return result

        opener = Mock()
        opener.open.side_effect = [URLError(TimeoutError()), response(""), response("ab" * 32)]
        with patch("e2e_chrome_meeting.time.sleep"):
            meeting.wait_http_ok(opener, "https://127.0.0.1/api/config", require_pin=True)
        self.assertEqual(opener.open.call_count, 3)
        # The portal may spend 1.5 seconds fetching the pin from the admin listener.
        self.assertGreater(opener.open.call_args.kwargs["timeout"], 1.5)

    def test_exit_while_starting_stops_probes(self):
        child = Mock()
        child.poll.side_effect = [None, 17]
        opener = Mock()
        opener.open.side_effect = URLError(ConnectionRefusedError())
        with self.assertRaisesRegex(RuntimeError, "exited.*17"):
            meeting.wait_http_ok(opener, "https://127.0.0.1/meeting.html", process=child)
        opener.open.assert_called_once()

    def test_deadline_reports_endpoint_and_network_error(self):
        opener = Mock()
        opener.open.side_effect = URLError(TimeoutError())
        with patch("time.monotonic", side_effect=[0, 0.01, 0.03, 0.04, 0.04]):
            with self.assertRaisesRegex(RuntimeError, r"/api/config.*TimeoutError"):
                meeting.wait_http_ok(opener, "https://127.0.0.1/api/config", timeout=0.03)
        self.assertAlmostEqual(opener.open.call_args.kwargs["timeout"], 0.02)


class DemoScripts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        examples = self.root / "examples"
        examples.mkdir()
        self.simulcast = examples / "03_browser_simulcast_demo.sh"
        self.meeting = examples / "04_browser_meeting_demo.sh"
        for dest in (self.simulcast, self.meeting):
            shutil.copy(meeting.ROOT_DIR / "examples" / dest.name, dest)
        self.stub("scripts/build_web_wasm.sh", "exit 0")
        self.stub("bin/moon", "exit 0")
        self.stub("bin/python3", """
case "$1" in
  */e2e_chrome_meeting.py) echo "$LUNACAST_E2E_BIND_HOST" ;;
  -m) exec /bin/sleep 30 ;;
  -c) echo "12345 12346 12347" ;;
  *) exit 2 ;;
esac""")
        self.stub("_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe", """
if [ "$1" = token ]; then echo test-credential; exit 0; fi
if [ "$FAIL" = process ]; then exit 5; fi
exec /bin/sleep 30""")
        self.stub("bin/curl", """
case "$*" in
  */readyz*) probe=admin ;;
  */lunacast_wasm.wasm*) probe=wasm ;;
  *) exit 2 ;;
esac
echo "$probe" >> probes
if [ "$FAIL" = "$probe" ]; then exit 7; fi
if [ "$FAIL" = process ]; then /bin/sleep 0.05; fi
printf 200""")
        self.stub("bin/sleep", "exit 0")
        self.stub("bin/seq", "echo 1 2 3")

    def stub(self, name, body):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def launch(self, script, *args, **env):
        return subprocess.run(
            ["bash", str(script), *args], timeout=10, text=True, capture_output=True,
            env={"PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", **env},
        )

    def test_e2e_wrapper_forwards_only_requested_bind_address(self):
        for args, env, expected in [
            ([], {}, "127.0.0.1"),
            (["--loopback-only"], {"BIND_HOST": "0.0.0.0"}, "127.0.0.1"),
            (["--loopback-only", "--bind=0.0.0.0"], {}, "127.0.0.1"),
            (["--bind=0.0.0.0"], {}, "0.0.0.0"),
        ]:
            with self.subTest(args=args):
                result = self.launch(self.meeting, "--e2e", *args, **env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)

    def test_simulcast_requires_both_services_and_live_processes(self):
        for fail in ("admin", "wasm", "process"):
            with self.subTest(fail=fail):
                result = self.launch(self.simulcast, "--smoke-check", FAIL=fail)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("EXAMPLE_03_SMOKE_OK", result.stdout)
                self.assertNotIn("Room Ready", result.stdout)
                self.assertIn("ERROR", result.stderr)

    def test_simulcast_success_checks_wasm_and_hides_credentials(self):
        result = self.launch(self.simulcast, "--smoke-check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "probes").read_text().splitlines(), ["admin", "wasm"])
        self.assertIn("EXAMPLE_03_SMOKE_OK", result.stdout)
        self.assertNotIn("test-credential", result.stdout)


if __name__ == "__main__":
    unittest.main()
