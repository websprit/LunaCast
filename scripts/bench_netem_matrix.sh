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
#   NETEM_ENGINE=msquic NETEM_SERVER_CC=bbr NETEM_CC=bbr PROFILE=clean SUBS=10 MBPS=10 SFRAME=1 ./scripts/bench_netem_matrix.sh
#   PROFILE=clean SUBS=10 MBPS=2 SFRAME=1 REQUIRE_FULL_DELIVERY=1 ./scripts/bench_netem_matrix.sh
#   SWEEP=1 PROFILE=loss3_rtt100 ./scripts/bench_netem_matrix.sh
#   NETEM_FRAMES=500 SUBS=1 MBPS=10 SFRAME=0 PROFILE=loss1_rtt30 ./scripts/bench_netem_matrix.sh
#   NETEM_WINDOW=24 NETEM_FRAMES=100 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 ./scripts/bench_netem_matrix.sh
#   NETEM_CC=bbr NETEM_WINDOW=span NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 ./scripts/bench_netem_matrix.sh
#   NETEM_DELIVERY_MS=500 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 ./scripts/bench_netem_matrix.sh
#   NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 NETEM_CC=bbr NETEM_FRAMES=3000 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=1 ./scripts/bench_netem_matrix.sh
# Sharded cells require every object and a fresh per-cell barrier directory.
# Set NETEM_REPORT_DIR to retain per-process timestamps outside the temp tree.
# REQUIRE_SUBSECOND=1 fails if any scheduled-to-receipt sample is >= 1 s.
# Window modes: auto selects span for NewReno or bytes for BBR. Force span or bytes,
# and 1..24 uses a fixed stream span. All modes collect the same credit samples.
# Omit an axis to run all of its values. Filters must match the selected mode.

cd "$(dirname "$0")/.."
QUICK="${QUICK-0}"
SWEEP="${SWEEP-0}"
SEED="${SEED:-20261209}"
OUT_JSON="${OUT_JSON:-}"
REQUIRE_FULL_DELIVERY="${REQUIRE_FULL_DELIVERY-0}"
REQUIRE_SUBSECOND="${REQUIRE_SUBSECOND-0}"
export NETEM_ENGINE="${NETEM_ENGINE-moonquic}"
export NETEM_SERVER_CC="${NETEM_SERVER_CC-${NETEM_CC-default}}"
export NETEM_CC="${NETEM_CC-newreno}"
case "$NETEM_ENGINE" in
  moonquic|msquic|quiche|picoquic) ;;
  *) echo "ERROR: invalid NETEM_ENGINE" >&2; exit 2 ;;
esac
case "$NETEM_SERVER_CC" in
  default|newreno|bbr) ;;
  *) echo "ERROR: invalid NETEM_SERVER_CC" >&2; exit 2 ;;
esac
export NETEM_WINDOW="${NETEM_WINDOW-auto}"
export NETEM_DELIVERY_MS="${NETEM_DELIVERY_MS-0}"
NETEM_SHARDS="${NETEM_SHARDS-0}"
NETEM_SPLIT_RELAY="${NETEM_SPLIT_RELAY-0}"
NETEM_RECEIVERS_PER_RELAY="${NETEM_RECEIVERS_PER_RELAY-1}"
if [[ ! "$NETEM_SHARDS" =~ ^(0|[1-9][0-9]?|100)$ || ! "$NETEM_SPLIT_RELAY" =~ ^[01]$ ]]; then
  echo "ERROR: NETEM_SHARDS must be 0..100 and NETEM_SPLIT_RELAY must be 0 or 1" >&2
  exit 2
fi
if [[ ! "$NETEM_RECEIVERS_PER_RELAY" =~ ^([1-9][0-9]?|100)$ ]] ||
   (( NETEM_SHARDS % NETEM_RECEIVERS_PER_RELAY != 0 )) ||
   (( NETEM_RECEIVERS_PER_RELAY != 1 && NETEM_SPLIT_RELAY == 0 )); then
  echo "ERROR: NETEM_RECEIVERS_PER_RELAY must divide NETEM_SHARDS and requires split relay for values above 1" >&2
  exit 2
fi
if [[ "$NETEM_SHARDS" != 0 ]]; then
  if [[ "$NETEM_DELIVERY_MS" != 0 || ! "$SEED" =~ ^[1-9][0-9]{0,15}$ ]]; then
    echo "ERROR: sharded runs need NETEM_DELIVERY_MS=0 and a positive decimal SEED (up to 16 digits)" >&2
    exit 2
  fi
  REQUIRE_FULL_DELIVERY=1
elif [[ "$NETEM_SPLIT_RELAY" == 1 || "$REQUIRE_SUBSECOND" == 1 ]]; then
  echo "ERROR: NETEM_SPLIT_RELAY and REQUIRE_SUBSECOND require NETEM_SHARDS" >&2
  exit 2
fi
if [[ "$NETEM_CC" != newreno && "$NETEM_CC" != bbr ]]; then
  echo "ERROR: NETEM_CC must be newreno or bbr" >&2
  exit 2
fi
if [[ ! "$NETEM_DELIVERY_MS" =~ ^(0|[1-9][0-9]{0,4})$ ]] || (( NETEM_DELIVERY_MS > 60000 )); then
  echo "ERROR: NETEM_DELIVERY_MS must be 0 or a positive integer up to 60000" >&2
  exit 2
fi
if [[ "$NETEM_WINDOW" != auto && "$NETEM_WINDOW" != span && "$NETEM_WINDOW" != bytes && ! "$NETEM_WINDOW" =~ ^([1-9]|1[0-9]|2[0-4])$ ]]; then
  echo "ERROR: NETEM_WINDOW must be auto, span, bytes or 1..24" >&2
  exit 2
fi

if (( $# )); then
  echo "Use environment variables PROFILE, SUBS, MBPS and SFRAME to filter cells." >&2
  exit 2
fi
for flag in QUICK SWEEP REQUIRE_FULL_DELIVERY REQUIRE_SUBSECOND; do
  case "${!flag}" in
    0|1) ;;
    *) echo "ERROR: $flag must be 0 or 1" >&2; exit 2 ;;
  esac
done
if [[ "$SWEEP" == 1 && "$QUICK" == 1 ]]; then
  echo "ERROR: choose either SWEEP=1 or QUICK=1" >&2
  exit 2
fi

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

if [[ -n "${NETEM_FRAMES+x}" ]]; then
  if [[ ! "$NETEM_FRAMES" =~ ^[1-9][0-9]{0,3}$ ]] || (( NETEM_FRAMES > 5000 )); then
    echo "ERROR: NETEM_FRAMES must be an integer in 1..5000" >&2
    exit 2
  fi
  FRAMES="$NETEM_FRAMES"
fi

select_axis() {
  local axis="$1" requested="$2" value
  shift 2
  for value in "$@"; do
    if [[ "${value%%:*}" == "$requested" ]]; then
      printf '%s\n' "$value"
      return 0
    fi
  done
  echo "ERROR: invalid $axis for this mode. Choose one of: ${*%%:*}" >&2
  return 2
}

# Keep the default smoke matrix small. Higher loss profiles share the same
# delay and reordering settings for direct comparison with the 5% path.
if [[ "$SWEEP" == 0 && -n "${PROFILE+x}" ]]; then
  for loss in 8 10 20; do
    PROFILES+=("loss${loss}_rtt60_reord2:$loss:60:8:2")
  done
fi
if [[ -n "${PROFILE+x}" ]]; then PROFILES=("$(select_axis PROFILE "$PROFILE" "${PROFILES[@]}")"); fi
if [[ -n "${SUBS+x}" ]]; then SUB_LIST=("$(select_axis SUBS "$SUBS" "${SUB_LIST[@]}")"); fi
if [[ -n "${MBPS+x}" ]]; then BITRATE_LIST=("$(select_axis MBPS "$MBPS" "${BITRATE_LIST[@]}")"); fi
if [[ -n "${SFRAME+x}" ]]; then SFRAME_LIST=("$(select_axis SFRAME "$SFRAME" "${SFRAME_LIST[@]}")"); fi
for count in "${SUB_LIST[@]}"; do
  if (( NETEM_SHARDS > count )); then
    echo "ERROR: set SUBS to at least NETEM_SHARDS" >&2
    exit 2
  fi
done

echo "=== LunaCast Reproducible Weak-Network Benchmark Matrix (QUICK=${QUICK}, SWEEP=${SWEEP}, SEED=${SEED}) ==="
echo "Server: $NETEM_ENGINE ($NETEM_SERVER_CC), client: moonquic ($NETEM_CC), publisher window: $NETEM_WINDOW"
echo "Host: $(uname -s) $(uname -r) $(uname -m)"
echo "Moon: $(moon version)"

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  moon build --release --target native cmd/lunacast bench/udp_netem_proxy bench/lunacast_bench
fi
LUNACAST="_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
NETEM="_build/native/release/build/websprit/lunacast/bench/udp_netem_proxy/udp_netem_proxy.exe"
BENCH="_build/native/release/build/websprit/lunacast/bench/lunacast_bench/lunacast_bench.exe"

"$NETEM" --self-test

TMPDIR_BENCH="$(mktemp -d)"
SERVER_PIDS=()
PROXY_PIDS=()
ADMIN_ADDRS=()
stop_processes() {
  local pid
  for pid in "$@"; do kill "$pid" 2>/dev/null || true; done
  for pid in "$@"; do wait "$pid" 2>/dev/null || true; done
}
stop_cell_proxy() {
  if (( ${#PROXY_PIDS[@]} )); then stop_processes "${PROXY_PIDS[@]}"; fi
  PROXY_PIDS=()
}
stop_cell_server() {
  if (( ${#SERVER_PIDS[@]} )); then stop_processes "${SERVER_PIDS[@]}"; fi
  SERVER_PIDS=()
  ADMIN_ADDRS=()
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
RESULTS_FILE="$TMPDIR_BENCH/results.jsonl"
: > "$RESULTS_FILE"

wait_ready() {
  local pid=$1 log=$2 pattern=$3
  for _ in $(seq 1 100); do
    if grep -q "^$pattern " "$log"; then
      grep -m1 "^$pattern " "$log"
      return
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.05
  done
  echo "ERROR: missing $pattern" >&2
  cat "$log" >&2
  return 1
}

# A closed UDP socket leaves QUIC state until idle timeout. Use new processes,
# queues and packet loss generators for every measurement.
start_cell_endpoint() {
  local slot=$1 log="$TMPDIR_BENCH/server-$1.log" admin=127.0.0.1:0
  local mode=(--role=standalone --workers=1) ready=LUNACAST_READY line addr pid
  if [[ "$NETEM_SPLIT_RELAY" == 1 ]]; then
    mode=(--role=worker "--workers=$workers" "--worker-slot=$slot"
          "--loop-listen=${ports[slot]}" "--sibling-loops=$siblings")
    admin="${ports[workers+slot]}"
    ready=LUNACAST_WORKER_READY
  fi
  mode+=("--quic-engine=$NETEM_ENGINE")
  if [[ "$NETEM_SERVER_CC" != default ]]; then mode+=("--quic-cc=$NETEM_SERVER_CC"); fi
  LUNACAST_CLUSTER_SECRET="$CLUSTER_SECRET" \
  LUNACAST_CERT_SEED="$CERT_SEED" \
  LUNACAST_LOCAL_L2_SECRET="$l2_secret" \
  LUNACAST_ADMIN_TOKEN="$ADMIN_TOKEN" \
  "$LUNACAST" "${mode[@]}" --server-mode=relay \
    --drain-grace-ms=100 --listen=127.0.0.1:0 --admin-http="$admin" \
    --allow-unauthenticated=true --high-throughput >"$log" 2>&1 &
  pid=$!
  SERVER_PIDS+=("$pid")
  line="$(wait_ready "$pid" "$log" "$ready")"
  if [[ "$line" != *" quic_engine=$NETEM_ENGINE "* ]]; then
    echo "ERROR: wrong server engine or stale binary" >&2
    exit 1
  fi
  ACTIVE_SERVER_CC="$(sed -E 's/.* quic_cc=([^ ]+).*/\1/' <<<"$line")"
  if [[ ! "$ACTIVE_SERVER_CC" =~ ^(newreno|bbr|cubic)$ ]] ||
      [[ "$NETEM_SERVER_CC" != default && "$NETEM_SERVER_CC" != "$ACTIVE_SERVER_CC" ]]; then
    echo "ERROR: missing or unexpected server congestion controller" >&2
    exit 1
  fi
  export ACTIVE_SERVER_CC
  if [[ "$NETEM_SPLIT_RELAY" == 0 ]]; then
    admin="$(sed -E 's/.*admin=([^ ]+).*/\1/' <<<"$line")"
  fi
  ADMIN_ADDRS+=("$admin")
  addr="$(sed -E 's/.*(listen|quic)=([^ ]+).*/\2/' <<<"$line")"
  if (( PLOSS || PRTT || PJIT || PREORD )); then
    log="$TMPDIR_BENCH/proxy-$slot.log"
    local stream_seed="$SEED"
    if (( slot )); then stream_seed=$((SEED+slot)); fi
    "$NETEM" --listen=127.0.0.1:0 --upstream="$addr" --loss-pct="$PLOSS" \
      --rtt-ms="$PRTT" --jitter-ms="$PJIT" --reorder-pct="$PREORD" \
      --seed="$stream_seed" >"$log" 2>&1 &
    pid=$!
    PROXY_PIDS+=("$pid")
    line="$(wait_ready "$pid" "$log" NETEM_PROXY_READY)"
    if [[ " $line " != *" loss_pct=$PLOSS rtt_ms=$PRTT jitter_ms=$PJIT reorder_pct=$PREORD seed=$stream_seed "* ]]; then
      echo "ERROR: proxy did not confirm requested impairment: $line" >&2
      exit 1
    fi
    addr="$(sed -E 's/.*listen=([^ ]+).*/\1/' <<<"$line")"
  fi
  TARGET_ADDR+="${TARGET_ADDR:+,}$addr"
  # Scale receive CPU without changing the number of relay workers, the
  # number of L2 pulls or the set of impairment seeds.
  if (( slot > 0 )); then
    local extra
    for ((extra=1; extra<NETEM_RECEIVERS_PER_RELAY; extra++)); do
      TARGET_ADDR+=",$addr"
    done
  fi
}

start_cell() {
  local workers=1 siblings="" ports=() slot l2_secret=""
  TARGET_ADDR=""
  if [[ "$NETEM_SPLIT_RELAY" == 1 ]]; then
    # Worker 0 owns the track. A separate loopback L2 pull carries it to
    # each subscriber worker. Allocate distinct local admin and L2 ports.
    workers=$((NETEM_SHARDS/NETEM_RECEIVERS_PER_RELAY+1))
    l2_secret="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
    read -ra ports <<<"$(python3 - "$workers" <<'PY'
import socket, sys
sockets = [socket.socket() for _ in range(2 * int(sys.argv[1]))]
for sock in sockets:
    sock.bind(("127.0.0.1", 0))
print(*(f"127.0.0.1:{sock.getsockname()[1]}" for sock in sockets))
PY
)"
    for ((slot=0;slot<workers;slot++)); do
      siblings+="${siblings:+,}$slot@${ports[slot]}"
    done
  fi
  for ((slot=0;slot<workers;slot++)); do start_cell_endpoint "$slot"; done
}

# Slot 0 can mirror other workers. Keep only each slot's own fresh series.
# Count application ingress once, and delivery and pacer losses across slots.
SNAPSHOT="$TMPDIR_BENCH/metrics"
capture_metrics() {
  local slot
  : >"$SNAPSHOT"
  for slot in "${!ADMIN_ADDRS[@]}"; do
    if ! curl -fsS --max-time 5 -H "Authorization: Bearer ${ADMIN_TOKEN}" \
        "http://${ADMIN_ADDRS[slot]}/metrics" >"$SNAPSHOT.raw"; then
      : >"$SNAPSHOT"
      return
    fi
    awk -v slot="$slot" 'index($0, "worker_slot=\"" slot "\"") &&
      (slot == 0 || !/^lunacast_objects_in_total/) { print }' "$SNAPSHOT.raw" >>"$SNAPSHOT"
  done
}

measure_server_rss_kb() {
  local IFS=,
  ps -o rss= -p "${SERVER_PIDS[*]}" 2>/dev/null | awk '{s+=$1} END{print s+0}' || true
}

# Namespace-wide diagnostic only. It includes all processes sharing the
# network namespace. A platform without Linux SNMP counters reports null.
udp_buffer_errors() {
  if [[ -r /proc/net/snmp ]]; then
    awk '/^Udp:/ {
      if (!column) {
        for (i=2; i<=NF; i++) if ($i == "RcvbufErrors") column=i
      } else {print $column; exit}
    }' /proc/net/snmp
  fi
}

for prof in "${PROFILES[@]}"; do
  IFS=':' read -r PNAME PLOSS PRTT PJIT PREORD <<< "$prof"
  for subs in "${SUB_LIST[@]}"; do
    for mbps in "${BITRATE_LIST[@]}"; do
      for sf in "${SFRAME_LIST[@]}"; do
        echo "Running $PNAME subs=$subs mbps=$mbps sframe=$sf"
        if (( NETEM_SHARDS )); then
          report_dir="${NETEM_REPORT_DIR:-$TMPDIR_BENCH}/$PNAME-$SEED-$subs-$mbps-$sf-$FRAMES"
          if [[ -e "$report_dir" || -L "$report_dir" ]]; then
            echo "ERROR: report already exists at $report_dir" >&2
            exit 2
          fi
          mkdir -p "$(dirname "$report_dir")"
        fi
        udp_before="$(udp_buffer_errors)"
        start_cell
        if (( NETEM_SHARDS )); then
          # The native supervisor times out and reaps its own child processes.
          CELL_OUT="$("$BENCH" netem-fanout "$TARGET_ADDR" "$CERT_SEED" "$report_dir" \
            "$NETEM_SHARDS" "$subs" "$mbps" "$sf" "$FRAMES")" || CELL_OUT=''
        elif ! CELL_OUT="$(python3 - "$BENCH" netem-cell "$TARGET_ADDR" "$CERT_SEED" "$subs" "$mbps" "$sf" "$FRAMES" <<'PY'
import subprocess, sys
try:
    # Retain the 60 s short-cell watchdog. Longer runs can block on
    # publisher backpressure, with the same 8 s tail after the last write.
    timeout = 60 + max(0, int(sys.argv[-1]) - 20) * 0.6
    sys.stdout.buffer.write(subprocess.check_output(sys.argv[1:], timeout=timeout))
except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
    sys.exit(f"Client failed at {exc.cmd[2]}, exit={getattr(exc, 'returncode', 'timeout')}")
PY
)"; then
          CELL_OUT=''
        fi
        stop_cell_proxy
        capture_metrics
        if [[ -n "${NETEM_REPORT_DIR:-}" && "$NETEM_SHARDS" != 0 && -d "$report_dir" ]]; then
          cp "$SNAPSHOT" "$report_dir/metrics.txt"
        fi
        RSS_KB="$(measure_server_rss_kb)"
        # Lifetime process CPU includes startup and all transport threads.
        export SERVER_CPU_MS=""
        if [[ -r /proc/${SERVER_PIDS[0]}/stat ]]; then
          stat_files=()
          for pid in "${SERVER_PIDS[@]}"; do stat_files+=("/proc/$pid/stat"); done
          SERVER_CPU_MS="$(awk -v hz="$(getconf CLK_TCK)" '{s += $14 + $15} END {print int(1000*s/hz)}' \
            "${stat_files[@]}" 2>/dev/null || true)"
        fi
        stop_cell_server
        python3 - "$CELL_OUT" "$PNAME" "$PLOSS" "$PRTT" "$PREORD" "$SNAPSHOT" "$RSS_KB" "$PJIT" "$subs" "$mbps" "$sf" "$FRAMES" "$NETEM_SHARDS" "$NETEM_SPLIT_RELAY" "$NETEM_RECEIVERS_PER_RELAY" "$udp_before" "$(udp_buffer_errors)" >> "$RESULTS_FILE" <<'PY'
import json, os, re, sys
if sys.argv[1]:
    obj = json.loads(sys.argv[1])
    if (obj.get("quic_cc") != os.environ["NETEM_CC"]
            or obj.get("window_mode") != os.environ["NETEM_WINDOW"]
            or obj.get("delivery_timeout_ms") != int(os.environ["NETEM_DELIVERY_MS"])
            or obj.get("shards", 0) != int(sys.argv[13])):
        sys.exit("Benchmark settings mismatch. Rebuild lunacast_bench before using SKIP_BUILD=1.")
else:
    obj = dict(subs=int(sys.argv[9]), bitrate_mbps=int(sys.argv[10]),
               sframe=sys.argv[11] == "1", frames=int(sys.argv[12]), error="benchmark failed")
obj["jitter_ms"] = int(sys.argv[8])
obj["profile"] = sys.argv[2]
obj["loss_pct"] = int(sys.argv[3])
obj["rtt_ms"] = int(sys.argv[4])
obj["reorder_pct"] = int(sys.argv[5])
obj["relay_workers"] = 1 + (int(sys.argv[13]) // int(sys.argv[15])) * int(sys.argv[14])
before, after = sys.argv[16:18]
obj["udp_rcvbuf_errors_delta"] = (int(after) - int(before)
    if before.isdecimal() and after.isdecimal() and int(after) >= int(before) else None)
# A first piece accepted by a pacer counts as fanout, not proof of delivery.
# Keep unknown counters distinct from sampled zeroes, including on failed cells.
counters = {"objects_in": None, "objects_fanned_out": None}
drops = {"budget": None, "ttl": None, "stale_group": None}
observed = set()
with open(sys.argv[6], encoding="utf-8", errors="replace") as snapshot:
    for line in snapshot:
        match = re.fullmatch(r'lunacast_(objects_in|objects_fanned_out|pacer_dropped_objects)_total\{([^}]*)\}\s+(\d+)\s*', line)
        if not match:
            continue
        key, labels, value = match.groups()
        target = counters
        if key == "pacer_dropped_objects":
            reason = re.search(r'(?:^|,)reason="([^"]+)"', labels)
            if not reason:
                continue
            key, target = reason[1], drops
        target[key] = (target.get(key) or 0) + int(value)
        slot = re.search(r'(?:^|,)worker_slot="(\d+)"', labels)
        if slot:
            observed.add((key, int(slot[1])))
obj.update(counters)
obj["pacer_drops_by_reason"] = drops
obj["pacer_drops_delta"] = None if None in drops.values() else sum(drops.values())
sample = [*counters.values(), *drops.values()]
if all(v is None for v in sample):
    obj["metrics_status"] = "unavailable"
else:
    needed = {(k, i) for i in range(obj["relay_workers"]) for k in [*drops, "objects_fanned_out"]}
    needed.add(("objects_in", 0))
    obj["metrics_status"] = "ok" if None not in sample and observed >= needed else "partial"
obj["server_rss_kb"] = int(sys.argv[7])
obj["server_cpu_ms"] = int(os.environ["SERVER_CPU_MS"]) if os.environ["SERVER_CPU_MS"] else None
obj["server_quic_engine"] = os.environ["NETEM_ENGINE"]
obj["server_quic_cc"] = os.environ["ACTIVE_SERVER_CC"]
print(json.dumps(obj))
PY
      done
    done
  done
done

echo ""
python3 - "$RESULTS_FILE" "$OUT_JSON" "$SEED" "$REQUIRE_FULL_DELIVERY" "$REQUIRE_SUBSECOND" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
if not rows:
    sys.exit("No benchmark cells selected")
strict = sys.argv[4] == "1"
if sys.argv[2]:
    with open(sys.argv[2], "w", encoding="utf-8") as fp:
        json.dump({"schema_version": 2, "seed": sys.argv[3], "fps": 50, "receive_tail_ms": 8000,
                   "require_full_delivery": strict, "require_subsecond": sys.argv[5] == "1",
                   "results": rows}, fp, indent=2)
print("| Profile | Subs | Bitrate | SFrame | Delivery | FF P50 (ms) | E2E P50/P95/P99 (ms) | In / Fanout | Pacer drops (budget / ttl / stale_group) | Server RSS (KiB) | Offered Mbps | Scheduled P99 (ms) | Window | Publish lag P99 (ms) | Worst subscriber P99 (ms) |")
print("| --- | ---: | ---: | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
def counts(*values):
    return " / ".join("N/A" if v is None else str(v) for v in values)
for r in rows:
    sf = "ON" if r["sframe"] else "OFF"
    if "error" in r:
        delivery, ff, e2e = "**FAILED**", "-", "-"
    else:
        delivery = f"{r['received']}/{r['expected']} ({r['delivery_pct']:.1f}%)"
        ff = f"{r['first_frame_p50_ms']:.1f}"
        e2e = f"{r['e2e_p50_ms']:.1f} / {r['e2e_p95_ms']:.1f} / {r['e2e_p99_ms']:.1f}"
    fanout = counts(r["objects_in"], r["objects_fanned_out"])
    extra = "- | - | - | - | -"
    if "error" not in r:
        t = r["transport"]
        span = f"{t['window_min']}–{t['window_max']}" if "window_min" in t else "N/A"
        extra = f"{r['offered_mbps']:.2f} | {r['scheduled_p99_ms']:.1f} | {span}"
        for metric in ("publish_lag_p99_ms", "worst_subscriber_p99_ms"):
            extra += f" | {t[metric]:.1f}" if metric in t else " | N/A"
    drops = counts(*(r["pacer_drops_by_reason"][k] for k in ("budget", "ttl", "stale_group")))
    print(
        f"| `{r['profile']}` | {r['subs']} | {r['bitrate_mbps']} Mbps | {sf} | "
        f"{delivery} | {ff} | {e2e} | {fanout} | {drops} | {r['server_rss_kb']} | {extra} |"
    )
bad = sum("error" in r or r["auth_errors"] > 0 or not (0 < r["received"] <= r["expected"]) for r in rows)
if bad:
    sys.exit(f"{bad} invalid, zero-delivery or authentication-failed cells")
# A prebuilt client may predate an optional diagnostic counter.
for field, label in [
    ("initial_restarts", "Pre-handshake Initial restarts"),
    ("setup_retries", "Subscriber handshake retries"),
    ("closed_early", "Subscribers closed early"),
]:
    total = sum(r[field] for r in rows) if all(r.get(field) is not None for r in rows) else "N/A"
    print(f"{label}: {total}")
full = sum(r["received"] == r["expected"] for r in rows)
print(f"Full delivery in {full}/{len(rows)} cells")
if strict and full != len(rows):
    sys.exit(f"REQUIRE_FULL_DELIVERY=1 failed for {len(rows) - full} cells")
for r in rows:
    if r.get("shards"):
        print(f"Receiver processes {r['shards']}, relay workers {r['relay_workers']}. "
              f"Scheduled worst subscriber P99 {r['transport']['worst_scheduled_subscriber_p99_ms']} ms, "
              f"max {r['scheduled_max_ms']} ms, >=1s {r['scheduled_over_1s']}/{r['expected']}")
        if (r["metrics_status"] != "ok" or r["pacer_drops_delta"] != 0
                or r["objects_in"] != r["frames"] or r["objects_fanned_out"] != r["expected"]):
            sys.exit("Missing or inconsistent sharded relay counters")
        if sys.argv[5] == "1" and (r["scheduled_over_1s"] or r["scheduled_max_ms"] >= 1000):
            sys.exit("REQUIRE_SUBSECOND=1 failed. See scheduled_windows in the JSON report.")
PY
echo ""
echo "NETEM_MATRIX_BENCH_OK"
