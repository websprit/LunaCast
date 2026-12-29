#!/usr/bin/env bash
set -euo pipefail

# End-to-End CLI Smoke Suite for `cmd/lunacast-cli` (`publish`, `subscribe`, `fetch`, `probe`)
# against `cmd/lunacast --server-mode=relay`.

if [[ $# -eq 0 ]]; then
  cd "$(dirname "$0")/.."
  moon build --release --target native cmd/lunacast cmd/lunacast-cli
  BIN_ROOT="_build/native/release/build/websprit/lunacast/cmd"
  LUNACAST="$BIN_ROOT/lunacast/lunacast.exe"
  CLI="$BIN_ROOT/lunacast-cli/lunacast-cli.exe"
elif [[ $# -eq 2 && "$1" == --bin-dir && -n "$2" ]]; then
  LUNACAST="$2/lunacast"
  CLI="$2/lunacast-cli"
  for program in "$LUNACAST" "$CLI"; do
    if [[ ! -f "$program" || ! -x "$program" ]]; then
      echo "Expected executable: $program" >&2
      exit 2
    fi
  done
else
  echo "Usage: $0 [--bin-dir DIR]" >&2
  exit 2
fi

ENGINE="${LUNACAST_TEST_QUIC_ENGINE:-moonquic}"
echo "=== LunaCast CLI End-to-End Smoke Verification ($ENGINE) ==="
TMPD="$(mktemp -d)"
SRV_PID=""
SUB_PID=""
PUB_SF_PID=""
cleanup() {
  local pid
  for pid in "$PUB_SF_PID" "$SUB_PID" "$SRV_PID"; do
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$TMPD"
}
trap cleanup EXIT

CERT_SEED="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
CLUSTER_SECRET="fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
ADMIN_TOKEN="cli-e2e-admin-token-0123456789"

LUNACAST_CLUSTER_SECRET="$CLUSTER_SECRET" \
LUNACAST_CERT_SEED="$CERT_SEED" \
LUNACAST_ADMIN_TOKEN="$ADMIN_TOKEN" \
"$LUNACAST" \
  --role=standalone \
  --quic-engine="$ENGINE" \
  --server-mode=relay \
  --workers=1 \
  --listen=127.0.0.1:0 \
  --admin-http=127.0.0.1:0 \
  --allow-unauthenticated=true \
  >"$TMPD/server.log" 2>&1 &
SRV_PID=$!

READY_LINE=""
for _ in $(seq 1 80); do
  if grep -q "LUNACAST_READY " "$TMPD/server.log" 2>/dev/null; then
    READY_LINE="$(grep "LUNACAST_READY " "$TMPD/server.log" | head -n1)"
    break
  fi
  sleep 0.05
done
if [[ "$READY_LINE" != *" quic_engine=$ENGINE "* ]]; then
  echo "ERROR: lunacast relay failed to start" >&2
  cat "$TMPD/server.log" >&2
  exit 1
fi
QUIC_ADDR="$(echo "$READY_LINE" | sed -E 's/.*listen=([^ ]+).*/\1/')"
QUIC_PORT="${QUIC_ADDR##*:}"
echo "[1/4] Relay ready on ${QUIC_ADDR}"

# 1. Check each connected sender's controller after a real QUIC + MOQT handshake.
PROBE_OUT="$("$CLI" probe --addr "localhost:${QUIC_PORT}" --insecure-dev-cert --json)"
BBR_OUT="$("$CLI" probe --addr "localhost:${QUIC_PORT}" --insecure-dev-cert --quic-cc=bbr --json)"
echo "      probe: ${PROBE_OUT}"
echo "      probe: ${BBR_OUT}"
python3 - "$PROBE_OUT" "$BBR_OUT" <<'PY'
import json, sys
for expected, raw in [("newreno", sys.argv[1]), ("bbr", sys.argv[2])]:
    j = json.loads(raw)
    assert j["ok"] is True, j
    assert j["quic_cc"] == expected, j
    assert j["quic_handshake_ms"] >= 0 and j["moqt_setup_ms"] >= 0, j
    assert len(j["implementation"]) > 0, j
PY

# 2. Plaintext `publish` -> `subscribe` (Len32 binary frames) SHA-256 bit-exact match
python3 - "$TMPD/plain_in.bin" <<'PY'
import struct, sys
frames = [b"frame-one-hello", b"B" * 4096, b"frame-three-final"]
with open(sys.argv[1], "wb") as fp:
    for f in frames:
        fp.write(struct.pack(">I", len(f)) + f)
PY
"$CLI" subscribe \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --ns cli/plain/test --track data \
  --framing len32 --max-objects 3 --timeout-ms 5000 \
  --output "$TMPD/plain_out.bin" &
SUB_PID=$!
sleep 0.15
"$CLI" publish \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --ns cli/plain/test --track data \
  --framing len32 --media-kind data --hold-ms 400 \
  --input "$TMPD/plain_in.bin"
wait "$SUB_PID"
SUB_PID=""
IN_SHA="$(shasum -a 256 "$TMPD/plain_in.bin" | awk '{print $1}')"
OUT_SHA="$(shasum -a 256 "$TMPD/plain_out.bin" | awk '{print $1}')"
test "$IN_SHA" = "$OUT_SHA"
echo "[2/4] Plaintext publish->subscribe SHA-256 matched: ${IN_SHA}"

# 3. SFrame E2EE `publish` -> `subscribe` (epoch=2, Annex-B frames) SHA-256 match + wrong passphrase rejected
mkfifo "$TMPD/camera"
python3 - "$TMPD/annexb_in.h264" <<'PY'
import sys
# FFmpeg-style Annex-B stream: SPS (0x67) + PPS (0x68) + IDR (0x65) coalesced into AU 1, plus P-frame (0x41) AU 2
sps = b"\x00\x00\x00\x01\x67\x64\x00\x1f"
pps = b"\x00\x00\x00\x01\x68\xeb\xe3\xcb"
u1 = b"\x00\x00\x00\x01\x65" + b"\xAA" * 3000
u2 = b"\x00\x00\x00\x01\x41" + b"\xBB" * 512
with open(sys.argv[1], "wb") as fp:
    fp.write(sps + pps + u1 + u2)
PY
E2EE_PASS="cli-sframe-pass-2026" "$CLI" subscribe \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --ns cli/e2ee/cam1 --track video-sframe \
  --framing raw --media-kind video \
  --sframe-room demo --sframe-passphrase-env E2EE_PASS --sframe-epoch 2 \
  --max-objects 2 --timeout-ms 5000 \
  --output "$TMPD/annexb_out.h264" &
SUB_PID=$!
sleep 0.15
E2EE_PASS="cli-sframe-pass-2026" "$CLI" publish \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --ns cli/e2ee/cam1 --track video-sframe \
  --framing annexb --media-kind video \
  --sframe-room demo --sframe-passphrase-env E2EE_PASS --sframe-epoch 2 \
  --input - <"$TMPD/camera" &
PUB_SF_PID=$!
# The relay retires the track on PUBLISH_DONE. Keep stdin open for both
# FETCH requests, even on hosts where a CLI handshake takes over a second.
exec 3>"$TMPD/camera"
cat "$TMPD/annexb_in.h264" >&3
# The next IDR delimits the second frame. It stays buffered until EOF,
# so only the two original frames are available during both FETCH requests.
printf '\x00\x00\x00\x01\x65\x88\x84' >&3
wait "$SUB_PID"
SUB_PID=""
SF_IN_SHA="$(shasum -a 256 "$TMPD/annexb_in.h264" | awk '{print $1}')"
SF_OUT_SHA="$(shasum -a 256 "$TMPD/annexb_out.h264" | awk '{print $1}')"
test "$SF_IN_SHA" = "$SF_OUT_SHA"
echo "[3/4] SFrame (epoch=2) Annex-B publish->subscribe SHA-256 matched: ${SF_IN_SHA}"

# Wrong passphrase MUST fail decryption with non-zero exit code!
if E2EE_PASS="wrong-passphrase" "$CLI" fetch \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --ns cli/e2ee/cam1 --track video-sframe \
  --start-group 1 --end-group 1 --framing raw --media-kind video \
  --sframe-room demo --sframe-passphrase-env E2EE_PASS --sframe-epoch 2 \
  --timeout-ms 2000 --output "$TMPD/bad_out.bin" >"$TMPD/bad.log" 2>&1; then
  echo "ERROR: expected SFrame wrong passphrase to fail!" >&2
  exit 1
fi
if [[ -s "$TMPD/bad_out.bin" ]] || ! grep -q 'AuthenticationFailed' "$TMPD/bad.log"; then
  echo "ERROR: wrong passphrase must fail SFrame authentication without emitting plaintext" >&2
  cat "$TMPD/bad.log" >&2
  exit 1
fi

# 4. Correct passphrase `fetch` recovers cached group 1 from relay!
E2EE_PASS="cli-sframe-pass-2026" "$CLI" fetch \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --ns cli/e2ee/cam1 --track video-sframe \
  --start-group 1 --end-group 1 --framing raw --media-kind video \
  --sframe-room demo --sframe-passphrase-env E2EE_PASS --sframe-epoch 2 \
  --timeout-ms 3000 --output "$TMPD/fetch_out.h264"
exec 3>&-
wait "$PUB_SF_PID"
PUB_SF_PID=""
cmp "$TMPD/annexb_in.h264" "$TMPD/fetch_out.h264"
echo "[4/4] SFrame FETCH cached group verified + wrong passphrase strictly rejected!"
echo "ALL_CLI_E2E_PASSED"
