#!/usr/bin/env bash
set -euo pipefail

# Reproducible cross-platform weak-network benchmark matrix using `bench/udp_netem_proxy`
# (rootless on macOS & Linux containers) + `cmd/lunacast --server-mode=relay` + `bench/lunacast_bench`.
#
# Usage:
#   QUICK=1 ./scripts/bench_netem_matrix.sh            # Fast CI / local smoke matrix
#   ./scripts/bench_netem_matrix.sh                    # Full matrix (1/10/100 subs x profiles x SFrame)
#   SWEEP=1 ./scripts/bench_netem_matrix.sh            # 4 loss rates x 4 RTTs, 10 subs at 2 Mbps
#   OUT_JSON=report.json ./scripts/bench_netem_matrix.sh

cd "$(dirname "$0")/.."
QUICK="${QUICK:-0}"
SWEEP="${SWEEP:-0}"
SEED="${SEED:-20261209}"
OUT_JSON="${OUT_JSON:-}"

echo "=== LunaCast Reproducible Weak-Network Benchmark Matrix (QUICK=${QUICK}, SWEEP=${SWEEP}, SEED=${SEED}) ==="
echo "Host: $(uname -s) $(uname -r) $(uname -m)"
echo "Moon: $(moon version)"

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  moon build --release --target native cmd/lunacast bench/udp_netem_proxy bench/lunacast_bench
fi
LUNACAST="_build/native/release/build/cmd/lunacast/lunacast.exe"
NETEM="_build/native/release/build/bench/udp_netem_proxy/udp_netem_proxy.exe"
BENCH="_build/native/release/build/bench/lunacast_bench/lunacast_bench.exe"

"$NETEM" --self-test

TMPDIR_BENCH="$(mktemp -d)"
SERVER_PID=""
PROXY_PID=""
stop_cell_proxy() {
  if [[ -n "$PROXY_PID" ]]; then
    kill "$PROXY_PID" 2>/dev/null || true
    wait "$PROXY_PID" 2>/dev/null || true
    PROXY_PID=""
  fi
}
stop_cell_server() {
  if [[ -n "$SERVER_PID" ]]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
}
cleanup() {
  stop_cell_proxy
  stop_cell_server
  rm -rf "$TMPDIR_BENCH"
}
trap cleanup EXIT

CERT_SEED="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
CLUSTER_SECRET="fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
ADMIN_TOKEN="bench-netem-admin-token-01234567"

# A closed UDP socket leaves server-side QUIC state until the idle timeout.
# Isolate the server as well as the proxy so RSS and counters belong to this cell.
start_cell_server() {
  : > "$TMPDIR_BENCH/server.log"
  LUNACAST_CLUSTER_SECRET="$CLUSTER_SECRET" \
  LUNACAST_CERT_SEED="$CERT_SEED" \
  LUNACAST_ADMIN_TOKEN="$ADMIN_TOKEN" \
  "$LUNACAST" \
    --role=standalone \
    --server-mode=relay \
    --workers=1 \
    --drain-grace-ms=100 \
    --listen=127.0.0.1:0 \
    --admin-http=127.0.0.1:0 \
    --allow-unauthenticated=true \
    --high-throughput \
    >"$TMPDIR_BENCH/server.log" 2>&1 &
  SERVER_PID=$!

  READY_LINE=""
  for _ in $(seq 1 80); do
    if grep -q "LUNACAST_READY " "$TMPDIR_BENCH/server.log" 2>/dev/null; then
      READY_LINE="$(grep "LUNACAST_READY " "$TMPDIR_BENCH/server.log" | head -n1)"
      break
    fi
    sleep 0.05
  done
  if [[ -z "$READY_LINE" ]]; then
    echo "ERROR: lunacast server failed to start" >&2
    cat "$TMPDIR_BENCH/server.log" >&2
    exit 1
  fi
  QUIC_ADDR="$(echo "$READY_LINE" | sed -E 's/.*listen=([^ ]+).*/\1/')"
  ADMIN_ADDR="$(echo "$READY_LINE" | sed -E 's/.*admin=([^ ]+).*/\1/')"
}

if [[ "$SWEEP" == "1" ]]; then
  SUB_LIST=(10)
  BITRATE_LIST=(2)
  PROFILES=()
  for loss in 0 1 3 5; do
    for rtt in 10 50 100 200; do
      PROFILES+=("loss${loss}_rtt${rtt}:$loss:$rtt:0:0")
    done
  done
  SFRAME_LIST=(0)
  FRAMES=20
elif [[ "$QUICK" == "1" ]]; then
  SUB_LIST=(1 4)
  BITRATE_LIST=(2)
  PROFILES=("clean:0:0:0:0" "loss1_rtt30:1:30:5:0" "loss5_rtt60_reord2:5:60:8:2")
  SFRAME_LIST=(0 1)
  FRAMES=10
else
  SUB_LIST=(1 10 100)
  BITRATE_LIST=(2 10)
  PROFILES=("clean:0:0:0:0" "loss1_rtt30:1:30:5:0" "loss5_rtt60_reord2:5:60:8:2")
  SFRAME_LIST=(0 1)
  FRAMES=20
fi

RESULTS_FILE="$TMPDIR_BENCH/results.jsonl"
: > "$RESULTS_FILE"

measure_pacer_drops() {
  curl -fsS -H "Authorization: Bearer ${ADMIN_TOKEN}" "http://${ADMIN_ADDR}/metrics" \
    | awk '/^lunacast_pacer_dropped_objects_total\{/ {sum += $2} END {print sum+0}'
}

measure_server_rss_kb() {
  ps -o rss= -p "$SERVER_PID" 2>/dev/null | tr -d ' ' || echo 0
}

# Reset both the RNG and all delayed packets, lanes and upstream sockets per cell.
start_cell_proxy() {
  TARGET_ADDR="$QUIC_ADDR"
  if [[ "$PLOSS" -gt 0 || "$PRTT" -gt 0 || "$PJIT" -gt 0 || "$PREORD" -gt 0 ]]; then
    # Clear the previous ready line before the asynchronous launch.
    : > "$TMPDIR_BENCH/proxy.log"
    "$NETEM" \
      --listen=127.0.0.1:0 \
      --upstream="$QUIC_ADDR" \
      --loss-pct="$PLOSS" \
      --rtt-ms="$PRTT" \
      --jitter-ms="$PJIT" \
      --reorder-pct="$PREORD" \
      --seed="$SEED" \
      >"$TMPDIR_BENCH/proxy.log" 2>&1 &
    PROXY_PID=$!
    PROXY_READY=""
    for _ in $(seq 1 60); do
      if grep -q "NETEM_PROXY_READY " "$TMPDIR_BENCH/proxy.log" 2>/dev/null; then
        PROXY_READY="$(grep "NETEM_PROXY_READY " "$TMPDIR_BENCH/proxy.log" | head -n1)"
        break
      fi
      sleep 0.05
    done
    if [[ -z "$PROXY_READY" ]]; then
      echo "ERROR: udp_netem_proxy failed to start for profile ${PNAME}" >&2
      cat "$TMPDIR_BENCH/proxy.log" >&2
      exit 1
    fi
    TARGET_ADDR="$(echo "$PROXY_READY" | sed -E 's/.*listen=([^ ]+).*/\1/')"
  fi
}

for prof in "${PROFILES[@]}"; do
  IFS=':' read -r PNAME PLOSS PRTT PJIT PREORD <<< "$prof"
  for subs in "${SUB_LIST[@]}"; do
    for mbps in "${BITRATE_LIST[@]}"; do
      for sf in "${SFRAME_LIST[@]}"; do
        echo "Running $PNAME subs=$subs mbps=$mbps sframe=$sf"
        start_cell_server
        start_cell_proxy
        DROPS_BEFORE="$(measure_pacer_drops)"
        if ! CELL_OUT="$(python3 - "$BENCH" netem-cell "$TARGET_ADDR" "$CERT_SEED" "$subs" "$mbps" "$sf" "$FRAMES" <<'PY'
import subprocess, sys
try:
    sys.stdout.buffer.write(subprocess.check_output(sys.argv[1:], timeout=60))
except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
    sys.exit(f"Client failed at {exc.cmd[2]}, exit={getattr(exc, 'returncode', 'timeout')}")
PY
)"; then
          CELL_OUT=''
        fi
        stop_cell_proxy
        DROPS_AFTER="$(measure_pacer_drops)"
        RSS_KB="$(measure_server_rss_kb)"
        stop_cell_server
        DROPS_DELTA=$(( DROPS_AFTER - DROPS_BEFORE ))
        python3 - "$CELL_OUT" "$PNAME" "$PLOSS" "$PRTT" "$PREORD" "$DROPS_DELTA" "$RSS_KB" "$PJIT" "$subs" "$mbps" "$sf" "$FRAMES" >> "$RESULTS_FILE" <<'PY'
import json, sys
if sys.argv[1]:
    obj = json.loads(sys.argv[1])
else:
    obj = dict(subs=int(sys.argv[9]), bitrate_mbps=int(sys.argv[10]),
               sframe=sys.argv[11] == "1", frames=int(sys.argv[12]), error="benchmark failed")
obj["jitter_ms"] = int(sys.argv[8])
obj["profile"] = sys.argv[2]
obj["loss_pct"] = int(sys.argv[3])
obj["rtt_ms"] = int(sys.argv[4])
obj["reorder_pct"] = int(sys.argv[5])
obj["pacer_drops_delta"] = int(sys.argv[6])
obj["server_rss_kb"] = int(sys.argv[7])
print(json.dumps(obj))
PY
      done
    done
  done
done

echo ""
python3 - "$RESULTS_FILE" "$OUT_JSON" "$SEED" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
if sys.argv[2]:
    with open(sys.argv[2], "w", encoding="utf-8") as fp:
        json.dump({"schema_version": 2, "seed": sys.argv[3], "fps": 50, "receive_tail_ms": 8000, "results": rows}, fp, indent=2)
print("| Profile | Subs | Bitrate | SFrame | Delivery | FF P50 (ms) | E2E P50/P95/P99 (ms) | Pacer Drops | Server RSS (KiB) |")
print("| --- | ---: | ---: | :---: | ---: | ---: | ---: | ---: | ---: |")
for r in rows:
    sf = "ON" if r["sframe"] else "OFF"
    if "error" in r:
        print(f"| `{r['profile']}` | {r['subs']} | {r['bitrate_mbps']} Mbps | {sf} | **FAILED** | - | - | - | - |")
        continue
    e2e = f"{r['e2e_p50_ms']:.1f} / {r['e2e_p95_ms']:.1f} / {r['e2e_p99_ms']:.1f}"
    print(
        f"| `{r['profile']}` | {r['subs']} | {r['bitrate_mbps']} Mbps | {sf} | "
        f"{r['delivery_pct']:.1f}% | {r['first_frame_p50_ms']:.1f} | {e2e} | "
        f"{r['pacer_drops_delta']} | {r['server_rss_kb']} |"
    )
bad = sum("error" in r or r["auth_errors"] > 0 or not (0 < r["received"] <= r["expected"]) for r in rows)
if bad:
    sys.exit(f"{bad} invalid, zero-delivery or authentication-failed cells")
print(f"Subscriber handshake retries: {sum(r['setup_retries'] for r in rows)}")
print(f"Subscribers closed early: {sum(r['closed_early'] for r in rows)}")
print(f"Full delivery in {sum(r['received'] == r['expected'] for r in rows)}/{len(rows)} cells")
PY
echo ""
echo "NETEM_MATRIX_BENCH_OK"
