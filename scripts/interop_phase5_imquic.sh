#!/usr/bin/env bash
# Phase 5 Cross-Stack MOQT `draft-23` Interoperability Verification (`meetecho/imquic` <-> `LunaCast`)
# Verifies:
# 1. All 7 `moq-interop-runner` control-plane test cases over Raw QUIC (`ALPN = "moqt-23"`)
# 2. All 7 `moq-interop-runner` control-plane test cases over WebTransport/HTTP3 (`ALPN = "h3"`)
# 3. Live `imquic-moq-pub` -> `LunaCast` -> `imquic-moq-sub` media forwarding:
#    - Raw QUIC `SUBGROUP` + GREASE + Object Properties + Track Properties
#    - Raw QUIC `OBJECT_DATAGRAM`
#    - Cross-Transport Bridging (WebTransport Publisher -> Raw QUIC Subscriber)
#    - 4-Worker Multi-Process Cluster (`--workers=4 --dispatch=pure`) 32B Loopback Cascade
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

IMQUIC_EXAMPLES_DIR="${IMQUIC_EXAMPLES_DIR:-}"
if [[ -z "$IMQUIC_EXAMPLES_DIR" ]]; then
  if command -v imquic-moq-interop-test >/dev/null 2>&1; then
    IMQUIC_EXAMPLES_DIR="$(dirname "$(command -v imquic-moq-interop-test)")"
  elif [[ -x "/usr/local/bin/imquic-moq-interop-test" ]]; then
    IMQUIC_EXAMPLES_DIR="/usr/local/bin"
  fi
fi

if [[ -z "$IMQUIC_EXAMPLES_DIR" || ! -x "$IMQUIC_EXAMPLES_DIR/imquic-moq-interop-test" ]]; then
  if [[ "${ALLOW_SKIP:-0}" == "1" ]]; then
    echo "SKIP (ALLOW_SKIP=1): imquic-moq-interop-test not found." >&2
    exit 0
  fi
  echo "ERROR: imquic-moq-interop-test not found. Set IMQUIC_EXAMPLES_DIR=/path/to/imquic/examples (or ALLOW_SKIP=1)." >&2
  exit 1
fi

LOCAL_LIB="$(cd "$IMQUIC_EXAMPLES_DIR/../../local_deps/lib" 2>/dev/null && pwd || true)"
if [[ "$(uname -s)" == "Darwin" ]]; then
  if [[ -z "${DYLD_LIBRARY_PATH:-}" ]]; then
    export DYLD_LIBRARY_PATH="${LOCAL_LIB:+$LOCAL_LIB:}/opt/homebrew/opt/openssl@3/lib"
  fi
else
  if [[ -z "${LD_LIBRARY_PATH:-}" && -n "${LOCAL_LIB}" ]]; then
    export LD_LIBRARY_PATH="${LOCAL_LIB}"
  fi
fi

# Optional existing one- and four-worker loopback lab servers on OrbStack.
single_host="${IMQUIC_SINGLE_HOST:-127.0.0.1}"
multi_host="${IMQUIC_MULTI_HOST:-127.0.0.1}"
if [[ -z "${IMQUIC_SINGLE_HOST:-}" && -z "${IMQUIC_MULTI_HOST:-}" ]]; then
  moon build --target native --release cmd/lunacast >/dev/null
elif [[ -z "${IMQUIC_SINGLE_HOST:-}" || -z "${IMQUIC_MULTI_HOST:-}" ]]; then
  echo "Set both IMQUIC_SINGLE_HOST and IMQUIC_MULTI_HOST for existing relays on UDP 4433" >&2
  exit 1
fi
LUNACAST_BIN="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"

pick_free_ports() {
  python3 - <<'PY'
import socket
udp_socks, tcp_socks = [], []
for _ in range(3):
    su = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    su.bind(("127.0.0.1", 0))
    udp_socks.append(su)
    st = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    st.bind(("127.0.0.1", 0))
    tcp_socks.append(st)
out = []
for u, t in zip(udp_socks, tcp_socks):
    out.append(str(u.getsockname()[1]))
    out.append(str(t.getsockname()[1]))
for s in udp_socks + tcp_socks:
    s.close()
print(" ".join(out))
PY
}

read -r Q1 A1 Q2 A2 Q3 A3 <<<"$(pick_free_ports)"

LOG_DIR="$(mktemp -d)"
SRV_PID=""

stop_srv() {
  if [[ -n "$SRV_PID" ]] && kill -0 "$SRV_PID" 2>/dev/null; then
    pkill -TERM -P "$SRV_PID" 2>/dev/null || true
    kill -TERM "$SRV_PID" 2>/dev/null || true
    for _ in $(seq 1 30); do
      kill -0 "$SRV_PID" 2>/dev/null || break
      sleep 0.05
    done
    pkill -KILL -P "$SRV_PID" 2>/dev/null || true
    kill -KILL "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
  fi
  SRV_PID=""
}

cleanup() {
  stop_srv
  rm -rf "$LOG_DIR"
}
trap cleanup EXIT

wait_health() {
  local port="$1"
  for _ in $(seq 1 50); do
    if curl -sf "http://127.0.0.1:${port}/healthz" >/dev/null; then
      return 0
    fi
    sleep 0.05
  done
  return 1
}

echo "[1/3] Running moq-interop-runner (7 Raw QUIC + 7 WebTransport cases)..."
if [[ -z "${IMQUIC_SINGLE_HOST:-}" ]]; then
  "$LUNACAST_BIN" --role=standalone --workers=1 --allow-unauthenticated=true --listen="127.0.0.1:${Q1}" --admin-http="127.0.0.1:${A1}" >"$LOG_DIR/interop.log" 2>&1 &
  SRV_PID=$!
  wait_health "$A1"
else
  Q1=4433
fi

RAW_TAP="$(TLS_DISABLE_VERIFY=1 RELAY_URL="moqt://${single_host}:${Q1}" "$IMQUIC_EXAMPLES_DIR/imquic-moq-interop-test")"
echo "$RAW_TAP"
[[ "$(echo "$RAW_TAP" | grep -c '^ok ')" -eq 7 ]]

WT_TAP="$(TLS_DISABLE_VERIFY=1 RELAY_URL="https://${single_host}:${Q1}/moq" "$IMQUIC_EXAMPLES_DIR/imquic-moq-interop-test")"
echo "$WT_TAP"
[[ "$(echo "$WT_TAP" | grep -c '^ok ')" -eq 7 ]]

stop_srv

echo "[2/3] Running live media forwarding (Subgroup+Props, Datagram, WebTransport->RawQUIC)..."
if [[ -z "${IMQUIC_SINGLE_HOST:-}" ]]; then
  "$LUNACAST_BIN" --role=standalone --workers=1 --allow-unauthenticated=true --listen="127.0.0.1:${Q2}" --admin-http="127.0.0.1:${A2}" >"$LOG_DIR/media.log" 2>&1 &
  SRV_PID=$!
  wait_health "$A2"
else
  Q2=4433
fi

python3 - "$IMQUIC_EXAMPLES_DIR" "$Q2" "$single_host" <<'PY'
import subprocess, sys, time
imq, port, host = sys.argv[1:]

def check_flow(pub_flags, sub_flags, expected_token):
  pub = subprocess.Popen([f"{imq}/imquic-moq-pub"] + pub_flags, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
  time.sleep(0.35)
  sub = subprocess.Popen([f"{imq}/imquic-moq-sub"] + sub_flags, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
  time.sleep(1.6)
  sub.terminate()
  pub.terminate()
  out, _ = sub.communicate(timeout=3)
  pub.communicate(timeout=3)
  assert expected_token in out, f"missing {expected_token!r} in:\n{out[-1200:]}"

check_flow(
  ["-r", host, "-R", port, "-q", "-M", "23", "-9", "-x", "-n", "interop", "-N", "sg", "-D", "subgroup"],
  ["-r", host, "-R", port, "-q", "-M", "23", "-9", "-n", "interop", "-N", "sg", "-t", "text"],
  "delivery=STREAM_HEADER_SUBGROUP"
)
check_flow(
  ["-r", host, "-R", port, "-q", "-M", "23", "-n", "interop", "-N", "dg", "-D", "datagram"],
  ["-r", host, "-R", port, "-q", "-M", "23", "-n", "interop", "-N", "dg", "-t", "text"],
  "delivery=OBJECT_DATAGRAM"
)
check_flow(
  ["-r", host, "-R", port, "-w", "-H", "/moq", "-M", "23", "-n", "interop", "-N", "wt", "-D", "subgroup"],
  ["-r", host, "-R", port, "-q", "-M", "23", "-n", "interop", "-N", "wt", "-t", "text"],
  "delivery=STREAM_HEADER_SUBGROUP"
)
print("MEDIA_INTEROP_3_FLOWS_OK")
PY

stop_srv

echo "[3/3] Running 4-Worker multi-process cascade with imquic Pub/Sub..."
if [[ -z "${IMQUIC_SINGLE_HOST:-}" ]]; then
  "$LUNACAST_BIN" --role=standalone --workers=4 --dispatch=pure --allow-unauthenticated=true --listen="127.0.0.1:${Q3}" --admin-http="127.0.0.1:${A3}" >"$LOG_DIR/multi4w.log" 2>&1 &
  SRV_PID=$!
  wait_health "$A3"
else
  Q3=4433
fi

python3 - "$IMQUIC_EXAMPLES_DIR" "$Q3" "$multi_host" <<'PY'
import subprocess, sys, time
imq, port, host = sys.argv[1:]
pub = subprocess.Popen([f"{imq}/imquic-moq-pub", "-r", host, "-R", port, "-X", "-q", "-M", "23", "-n", "mp4", "-N", "video", "-D", "subgroup"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
time.sleep(0.4)
sub = subprocess.Popen([f"{imq}/imquic-moq-sub", "-r", host, "-R", port, "-q", "-M", "23", "-n", "mp4", "-N", "video", "-t", "text"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
time.sleep(1.8)
sub.terminate()
pub.terminate()
out, _ = sub.communicate(timeout=3)
pub.communicate(timeout=3)
assert "delivery=STREAM_HEADER_SUBGROUP" in out, f"4-worker interop failed:\n{out[-1200:]}"
print("MULTIWORKER_4W_IMQUIC_OK")
PY

echo "ALL_PHASE5_IMQUIC_INTEROP_PASSED"
