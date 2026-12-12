#!/usr/bin/env bash
# Reproducible multi-run 2-process 1-core UDP QUIC downlink benchmark for LunaCast Phase 2.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUNS="${RUNS:-3}"
BASE_PORT="${BASE_PORT:-19443}"

export PATH="${HOME}/.moon/bin:${PATH}"
cd "${ROOT}"

echo "=== LunaCast Phase 2 Reproducible UDP Benchmark ==="
echo "Host: $(uname -srm)"
if command -v sysctl >/dev/null 2>&1; then
  echo "CPU:  $(sysctl -n machdep.cpu.brand_string 2>/dev/null || true)"
fi
echo "Moon: $(moon version | head -n 1)"
echo "Runs: ${RUNS} x 32 MiB (2-proc loopback, MTU=1280B, ChaCha20-Poly1305)"

moon build --release --target native bench/phase2_udp_bench
BIN="${ROOT}/_build/native/release/build/websprit/lunacast/bench/phase2_udp_bench/phase2_udp_bench.exe"

SRV_PID=""
LOG=""
cleanup() {
  if [[ -n "${SRV_PID}" ]] && kill -0 "${SRV_PID}" 2>/dev/null; then
    kill -TERM "${SRV_PID}" 2>/dev/null || true
    wait "${SRV_PID}" 2>/dev/null || true
  fi
  if [[ -n "${LOG}" && -f "${LOG}" ]]; then
    rm -f "${LOG}"
  fi
}
trap cleanup EXIT INT TERM

RESULTS=()
for i in $(seq 1 "${RUNS}"); do
  PORT=$((BASE_PORT + i))
  LOG="$(mktemp)"
  "${BIN}" server "${PORT}" >"${LOG}" 2>&1 &
  SRV_PID=$!
  for _ in $(seq 1 50); do
    if grep -q "SERVER_READY" "${LOG}" 2>/dev/null; then
      break
    fi
    sleep 0.05
  done
  OUT="$("${BIN}" client "${PORT}")"
  wait "${SRV_PID}" 2>/dev/null || true
  SRV_PID=""
  rm -f "${LOG}"
  LOG=""
  MBPS="$(echo "${OUT}" | awk -F= '/^BENCH_MBPS=/{print $2}')"
  echo "Run ${i}: ${MBPS} Mbps"
  RESULTS+=("${MBPS}")
done

python3 - "${RESULTS[@]}" <<'PY'
import statistics, sys
vals = [float(x) for x in sys.argv[1:]]
print(f"Summary (n={len(vals)}): min={min(vals):.2f} Mbps | median={statistics.median(vals):.2f} Mbps | max={max(vals):.2f} Mbps")
PY
