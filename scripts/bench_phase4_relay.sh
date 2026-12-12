#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
RUNS="${RUNS:-3}"
SOAK_SECONDS="${SOAK_SECONDS:-3}"

echo "=== LunaCast Phase 4 Reproducible Relay Benchmark ==="
echo "Host: $(uname -s) $(uname -r) $(uname -m)"
if [[ "$(uname -s)" == "Darwin" ]]; then
  echo "CPU:  $(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
else
  echo "CPU:  $(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | xargs || echo unknown)"
fi
echo "Moon: $(moon version)"

moon build --release --target native bench/phase4_relay_bench
BIN="_build/native/release/build/websprit/lunacast/bench/phase4_relay_bench/phase4_relay_bench.exe"

echo ""
echo "--- 1. 1-to-100 Fan-Out Latency (n=${RUNS} runs, 3000 objects x 100 subs x 4 KiB, zero-closure poll_peer_next) ---"
for i in $(seq 1 "$RUNS"); do
  echo "[Run $i]"
  "$BIN" latency
done

echo ""
echo "--- 2. Resident Memory per Active Connection (OS Max RSS delta: 1,000 connections vs baseline) ---"
measure_rss_kb() {
  local mode="$1"
  local out_file="${2:-/dev/null}"
  if [[ "$(uname -s)" == "Darwin" ]]; then
    local bytes
    bytes=$( (/usr/bin/time -l "$BIN" "$mode" >"$out_file") 2>&1 | awk '/maximum resident set size/ {print $1}' )
    echo $(( bytes / 1024 ))
  else
    (/usr/bin/time -v "$BIN" "$mode" >"$out_file") 2>&1 | awk -F: '/Maximum resident set size/ {gsub(/ /, "", $2); print $2}'
  fi
}

BASE_KB=$(measure_rss_kb rss-base)
RELAY_KB=$(measure_rss_kb rss-relay-1000)
STACK_KB=$(measure_rss_kb rss-stack-1000)

RELAY_DELTA=$(( RELAY_KB - BASE_KB ))
STACK_DELTA=$(( STACK_KB - BASE_KB ))
RELAY_PER=$(awk -v d="$RELAY_DELTA" 'BEGIN { printf "%.2f", d / 1000.0 }')
STACK_PER=$(awk -v d="$STACK_DELTA" 'BEGIN { printf "%.2f", d / 1000.0 }')

echo "Baseline RSS:              ${BASE_KB} KiB"
echo "1000-Peer L4 Relay RSS:    ${RELAY_KB} KiB (Delta: ${RELAY_DELTA} KiB -> ~${RELAY_PER} KiB / peer)"
echo "1000-Conn L2b+L3+L4 Stack: ${STACK_KB} KiB (Delta: ${STACK_DELTA} KiB -> ~${STACK_PER} KiB / conn)"

echo ""
echo "--- 3. Synthetic 54,000-Frame Cache Cap Stress (80 windowed tracks, 216 MiB distinct allocs, 64 MiB cap) ---"
TMP_SOAK=$(mktemp)
trap 'rm -f "$TMP_SOAK"' EXIT
SOAK_KB=$(measure_rss_kb soak "$TMP_SOAK")
cat "$TMP_SOAK"
echo "Soak Max OS RSS: ${SOAK_KB} KiB ($(awk -v k="$SOAK_KB" 'BEGIN { printf "%.2f", k / 1024.0 }') MiB)"

echo ""
echo "--- 4. Wall-Clock Churn, Congestion Shedding & Zero-Leak Teardown Soak (SOAK_SECONDS=${SOAK_SECONDS}s) ---"
"$BIN" soak-wallclock "$SOAK_SECONDS"
