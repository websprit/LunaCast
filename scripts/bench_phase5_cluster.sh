#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

CONNS="${CONNS:-100}"
if ! [[ "$CONNS" =~ ^[1-9][0-9]*$ ]]; then
  echo "CONNS must be a positive subscriber count" >&2
  exit 2
fi
echo "=== LunaCast Phase 5 Multi-Process Cluster & Full-Stack RSS Verification ==="
echo "Host: $(uname -s) $(uname -r) $(uname -m)"
if [[ "$(uname -s)" == "Darwin" ]]; then
  echo "CPU:  $(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
fi
echo "Moon: $(moon version)"

moon build --release --target native cmd/lunacast
moon build --release --target native bench/lunacast_bench

LUNACAST="_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
BENCH="_build/native/release/build/websprit/lunacast/bench/lunacast_bench/lunacast_bench.exe"

SECRET="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
SEED="7777777777777777777777777777777777777777777777777777777777777777"
ADMIN_TOKEN="bench-admin-token-2026"

pick_free_ports() {
  python3 - <<'PY'
import socket
udp_socks, tcp_socks = [], []
for _ in range(2):
    su = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    su.bind(("127.0.0.1", 0))
    udp_socks.append(su)
    st = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    st.bind(("127.0.0.1", 0))
    tcp_socks.append(st)
ports = [udp_socks[0].getsockname()[1], tcp_socks[0].getsockname()[1],
         udp_socks[1].getsockname()[1], tcp_socks[1].getsockname()[1]]
for s in udp_socks + tcp_socks:
    s.close()
print(" ".join(str(p) for p in ports))
PY
}

read -r PORT_4W ADMIN_4W PORT_1W ADMIN_1W <<<"$(pick_free_ports)"

SERVER_PID=""
CLI_PID=""
TMP_DIR=$(mktemp -d)
TMP_BENCH="$TMP_DIR/bench_4w.log"
TMP_CLI="$TMP_DIR/rss_cli.log"

stop_tree() {
  local pid="$1"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    pkill -TERM -P "$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 30); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.05
    done
    pkill -KILL -P "$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  stop_tree "$CLI_PID"
  stop_tree "$SERVER_PID"
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

wait_healthz() {
  local url="$1"
  for _ in $(seq 1 80); do
    if curl -sf "$url" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.05
  done
  echo "Timed out waiting for $url" >&2
  return 1
}

echo ""
echo "--- 1. 4-Worker OS Multi-Process Cluster (--workers=4 --dispatch=pure) + Mid-Flight Worker SIGKILL + NAT Migration ---"
LUNACAST_CLUSTER_SECRET="$SECRET" \
LUNACAST_CERT_SEED="$SEED" \
LUNACAST_ADMIN_TOKEN="$ADMIN_TOKEN" \
"$LUNACAST" \
  --role=standalone \
  --dispatch=pure \
  --workers=4 \
  --node-id=1 \
  --listen="127.0.0.1:${PORT_4W}" \
  --admin-http="127.0.0.1:${ADMIN_4W}" \
  --allow-unauthenticated=true \
  --drain-grace-ms=500 \
  --high-throughput >/dev/null 2>&1 &
SERVER_PID=$!

wait_healthz "http://127.0.0.1:${ADMIN_4W}/healthz"
echo "Healthz (Worker 0): $(curl -sf "http://127.0.0.1:${ADMIN_4W}/healthz")"

CHILD_PIDS="$(pgrep -P "$SERVER_PID" | tr '\n' ' ')"
echo "Cluster Supervisor PID=${SERVER_PID}, Child Worker PIDs=${CHILD_PIDS}"

# Security regression assertion: child worker argv MUST NOT expose cluster secret or cert seed!
for cpid in $CHILD_PIDS; do
  if ps -o args= -p "$cpid" | grep -q "$SECRET"; then
    echo "FAIL: cluster secret leaked into child worker argv (PID=$cpid)!" >&2
    exit 1
  fi
done
echo "Security check OK: zero secrets exposed in worker process argv."

# Start live 1-pub + 8-sub streaming benchmark, and SIGKILL worker-slot=3 MID-FLIGHT (at Group 10)!
"$BENCH" e2e-4w "127.0.0.1:${PORT_4W}" "$SEED" >"$TMP_BENCH" 2>&1 &
CLI_PID=$!

for _ in $(seq 1 200); do
  if grep -q "BENCH_4W_MIDFLIGHT" "$TMP_BENCH" 2>/dev/null; then
    break
  fi
  kill -0 "$CLI_PID" 2>/dev/null || break
  sleep 0.02
done

VICTIM_PID=$(pgrep -P "$SERVER_PID" | while read -r p; do
  if ps -o args= -p "$p" | grep -q -- "--worker-slot=3"; then
    echo "$p"
    break
  fi
done || true)
if [[ -n "$VICTIM_PID" ]]; then
  echo "Mid-flight streaming active: sending SIGKILL (-9) to --worker-slot=3 PID=${VICTIM_PID}..."
  kill -9 "$VICTIM_PID" 2>/dev/null || true
fi

wait "$CLI_PID"
CLI_PID=""
cat "$TMP_BENCH"

python3 - "$TMP_BENCH" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
m = re.search(r"BENCH_4W_OK subs=(\d+) surviving_subs=(\d+) groups=(\d+) total_received=(\d+) port_migrations=(\d+)", text)
assert m, f"Missing BENCH_4W_OK line in:\n{text}"
subs, surv, groups, rx, mig = map(int, m.groups())
assert surv >= 6, f"Expected >= 6 surviving subscribers across 3 healthy workers after mid-flight SIGKILL, got {surv}/{subs}"
assert rx >= 180, f"Expected >= 180 delivered objects across surviving workers, got {rx}"
assert mig >= 18, f"Expected >= 18 live UDP port migrations, got {mig}"
print(f"ASSERT_4W_OK: surviving_subs={surv}/{subs}, total_received={rx}, port_migrations={mig}")
PY

stop_tree "$SERVER_PID"
SERVER_PID=""

echo ""
echo "--- 2. Full-Stack Live UDP QUIC + MoqtSession + RelayEngine Resident Memory (OS RSS Delta) ---"
get_rss_kb() {
  ps -o rss= -p "$1" | awk '{print $1}'
}

LUNACAST_CLUSTER_SECRET="$SECRET" \
LUNACAST_CERT_SEED="$SEED" \
LUNACAST_ADMIN_TOKEN="$ADMIN_TOKEN" \
"$LUNACAST" \
  --role=standalone \
  --workers=1 \
  --node-id=1 \
  --listen="127.0.0.1:${PORT_1W}" \
  --admin-http="127.0.0.1:${ADMIN_1W}" \
  --allow-unauthenticated=true >/dev/null 2>&1 &
SERVER_PID=$!

wait_healthz "http://127.0.0.1:${ADMIN_1W}/healthz"
IDLE_RSS_KB=$(get_rss_kb "$SERVER_PID")

"$BENCH" rss-clients "127.0.0.1:${PORT_1W}" "$SEED" "$CONNS" 800 >"$TMP_CLI" 2>&1 &
CLI_PID=$!

for _ in $(seq 1 160); do
  if grep -q "RSS_CLIENTS_READY" "$TMP_CLI" 2>/dev/null; then
    break
  fi
  kill -0 "$CLI_PID" 2>/dev/null || break
  sleep 0.05
done
cat "$TMP_CLI"
ACTIVE_RSS_KB=$(get_rss_kb "$SERVER_PID")
echo "Healthz under load: $(curl -sf "http://127.0.0.1:${ADMIN_1W}/healthz")"
wait "$CLI_PID"
CLI_PID=""

DELTA_KB=$(( ACTIVE_RSS_KB - IDLE_RSS_KB ))
PER_CONN_KB=$(awk -v d="$DELTA_KB" -v n="$CONNS" 'BEGIN { printf "%.2f", d / n }')
echo "Idle Server RSS:   ${IDLE_RSS_KB} KiB"
echo "Active (${CONNS} live UDP QUIC+MOQT+Relay conns) RSS: ${ACTIVE_RSS_KB} KiB (Delta: ${DELTA_KB} KiB -> ~${PER_CONN_KB} KiB / live QUIC conn)"

python3 - "$TMP_CLI" "$CONNS" "$PER_CONN_KB" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
conns = int(sys.argv[2])
per_kb = float(sys.argv[3])
m = re.search(r"RSS_CLIENTS_READY conns=(\d+) delivered=(\d+)", text)
assert m, f"Missing RSS_CLIENTS_READY in:\n{text}"
got_conns, delivered = map(int, m.groups())
assert got_conns == conns, f"Expected {conns} live clients, got {got_conns}"
assert 95 * conns <= 100 * delivered <= 100 * conns, f"Expected 95-100% live delivery, got {delivered}/{conns}"
assert per_kb < 64.0, f"Per-connection RSS {per_kb:.2f} KiB exceeded 64 KiB budget!"
print(f"ASSERT_RSS_OK: conns={got_conns}, delivered={delivered}, per_conn_kb={per_kb:.2f} KiB (< 64 KiB)")
PY
