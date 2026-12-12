#!/usr/bin/env bash
# Loopback smoke for the real single-worker server and multi-process pure dispatcher.
# SKIP_BUILD=1 reuses release binaries. SUBS=16 and FRAMES=20 are the defaults.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${SKIP_BUILD:-0}" != 1 ]]; then
  moon build --release --target native cmd/lunacast bench/lunacast_bench
fi

exec python3 - <<'PY'
import contextlib
import json
import os
import re
import secrets
import signal
import subprocess
import tempfile
import time

build = "_build/native/release/build/websprit/lunacast/"
server = build + "cmd/lunacast/lunacast.exe"
bench = build + "bench/lunacast_bench/lunacast_bench.exe"
subs = int(os.environ.get("SUBS", "16"))
frames = int(os.environ.get("FRAMES", "20"))
if not 1 <= subs <= 255 or not 1 <= frames <= 100000:
    raise SystemExit("Expected SUBS=1..255 and FRAMES=1..100000")

def interrupted(sig, frame):
    raise SystemExit(128 + sig)

signal.signal(signal.SIGTERM, interrupted)

def smoke(workers):
    env = {k: v for k, v in os.environ.items() if not k.startswith("LUNACAST_")}
    seed = secrets.token_hex(32)
    env.update(LUNACAST_CERT_SEED=seed, LUNACAST_CLUSTER_SECRET=secrets.token_hex(32))
    args = [server, "--role=standalone", "--dispatch=pure", f"--workers={workers}",
            "--server-mode=relay", "--listen=127.0.0.1:0", "--allow-unauthenticated=true",
            "--drain-grace-ms=300", "--high-throughput"]
    with tempfile.TemporaryFile() as log:
        proc = subprocess.Popen(args, env=env, stdout=log, stderr=subprocess.STDOUT,
                                start_new_session=True)
        try:
            deadline = time.monotonic() + 12
            while True:
                output = os.pread(log.fileno(), 65536, 0).decode(errors="replace")
                ready = re.search(r"^LUNACAST_READY (.+)\n", output, re.MULTILINE)
                if ready:
                    break
                if proc.poll() is not None or time.monotonic() >= deadline:
                    raise SystemExit(f"{workers} workers failed to start\n{output}")
                time.sleep(0.05)
            info = dict(item.split("=", 1) for item in ready[1].split())
            if int(info.get("workers", 1)) != workers:
                raise SystemExit(f"Unexpected server configuration: {ready[1]}")
            raw = subprocess.check_output(
                [bench, "netem-cell", info["listen"], seed, str(subs), "2", "1", str(frames)],
                timeout=60 + frames / 50,
            )
            row = json.loads(raw)
            print(json.dumps({"workers": workers, **row}), flush=True)
            if (proc.poll() is not None or row["received"] != subs * frames
                    or row["expected"] != subs * frames or row["auth_errors"] or not row["sframe"]):
                raise SystemExit(f"{workers} workers failed delivery verification")
        finally:
            # Ask the supervisor to reap its workers. Escalate only within this private session.
            proc.terminate()
            with contextlib.suppress(subprocess.TimeoutExpired):
                proc.wait(timeout=5)
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()

for count in (1, 2, 4, 8):
    smoke(count)
PY
