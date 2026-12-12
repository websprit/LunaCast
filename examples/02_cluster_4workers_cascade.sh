#!/usr/bin/env bash
# Example 2: 4-Worker Multi-Process Cluster (`--workers=4 --dispatch=pure`) + L2 Cascade & NAT Migration
# Demonstrates:
#   1. Single-port pure-MoonBit two-level 8B CID router steering across 4 isolated OS worker processes
#   2. Zero plaintext secrets on child process command-line `argv`
#   3. Live MOQT `draft-23` cross-worker pub/sub fan-out over 32-byte Loopback TCP L2 cascade
#   4. Seamless QUIC client source-port (Wi-Fi/5G NAT) migration with zero packet drops
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [Example 02] Building cmd/lunacast & bench/lunacast_bench ==="
moon build --target native --release cmd/lunacast
moon build --target native --release bench/lunacast_bench
LUNACAST="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
BOT="$ROOT_DIR/_build/native/release/build/websprit/lunacast/bench/lunacast_bench/lunacast_bench.exe"

SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
ADMIN_TOK="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"

read -r UDP_PORT ADMIN_PORT < <(python3 -c '
import socket
s1 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s1.bind(("127.0.0.1", 0))
s2 = socket.socket(socket.AF_INET, socket.SOCK_STREAM); s2.bind(("127.0.0.1", 0))
print(s1.getsockname()[1], s2.getsockname()[1])
s1.close(); s2.close()
')

echo "=== Starting 4-Worker Multi-Process LunaCast Cluster on 127.0.0.1:${UDP_PORT} ==="
LUNACAST_CLUSTER_SECRET="$SECRET" \
LUNACAST_CERT_SEED="$SEED" \
LUNACAST_ADMIN_TOKEN="$ADMIN_TOK" \
"$LUNACAST" \
  --role=standalone \
  --dispatch=pure \
  --workers=4 \
  --node-id=1 \
  --listen="127.0.0.1:${UDP_PORT}" \
  --admin-http="127.0.0.1:${ADMIN_PORT}" \
  --allow-unauthenticated=true \
  --high-throughput >/dev/null 2>&1 &
SUP_PID=$!
cleanup() {
  pkill -TERM -P "$SUP_PID" >/dev/null 2>&1 || true
  kill -TERM "$SUP_PID" >/dev/null 2>&1 || true
  wait "$SUP_PID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

for _ in $(seq 1 50); do
  if curl -fsS "http://127.0.0.1:${ADMIN_PORT}/readyz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.05
done

echo "  Supervisor PID: ${SUP_PID} | Health: $(curl -fsS "http://127.0.0.1:${ADMIN_PORT}/healthz")"
for cpid in $(pgrep -P "$SUP_PID" || true); do
  if ps -o args= -p "$cpid" | grep -q -E "${SECRET}|${SEED}|${ADMIN_TOK}"; then
    echo "FAIL: secret leaked into worker argv (PID=$cpid)!" >&2
    exit 1
  fi
  if [[ -r "/proc/${cpid}/environ" ]] && tr '\0' '\n' <"/proc/${cpid}/environ" | grep -q -E "${SECRET}|${SEED}|${ADMIN_TOK}"; then
    echo "FAIL: secret leaked into worker /proc/${cpid}/environ!" >&2
    exit 1
  fi
done
echo "  Security check OK: zero secrets exposed in child worker argv or /proc/<pid>/environ."
echo "=== Running 4-Worker Cross-Core Pub/Sub + Live UDP Port Migration ==="
"$BOT" e2e-4w "127.0.0.1:${UDP_PORT}" "$SEED"

echo "EXAMPLE_02_OK"
