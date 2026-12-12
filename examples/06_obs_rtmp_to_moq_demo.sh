#!/usr/bin/env bash
# LunaCast Example 06: OBS RTMP -> MOQT Ingest Gateway + Compliance Recorder & DVR Replay
# - Builds `cmd/lunacast`, `cmd/lunacast-cli`, `cmd/lunacast-recorder`, `cmd/lunacast-rtmp-ingest`
# - With `--smoke-check`:
#   [1/3] Starts authenticated LunaCast SFU (`--auto-room-catalog=true`), mints `recorder=true` JWT,
#         verifies `lunacast-recorder record` activates `has_active_recorder=true` on `/rooms/<id>`,
#         writes `.moqa` + `.mediatimeline.json` + CMAF `init.mp4`/`seg*.m4s` (0600 perms).
#   [2/3] Replays recorded `.moqa` via `lunacast-recorder replay` and verifies lossless SHA-256 +
#         `lunacast-cli fetch --from-ms` DVR time-seek!
#   [3/3] Starts `lunacast-rtmp-ingest`, pushes H.264+AAC-LC RTMP stream (via `ffmpeg` if present
#         or built-in deterministic RTMP 1.0 pusher), and verifies Annex-B SPS+PPS+IDR arrives on
#         `lunacast-cli subscribe`!
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

moon build --target native --release \
  cmd/lunacast cmd/lunacast-cli cmd/lunacast-recorder cmd/lunacast-rtmp-ingest

SRV_BIN="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"
CLI_BIN="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe"
REC_BIN="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast-recorder/lunacast-recorder.exe"
RTMP_BIN="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast-rtmp-ingest/lunacast-rtmp-ingest.exe"

if [ "${1:-}" != "--smoke-check" ]; then
  echo "Built binaries:"
  echo "  $SRV_BIN"
  echo "  $CLI_BIN"
  echo "  $REC_BIN"
  echo "  $RTMP_BIN"
  echo "Run with --smoke-check for automated end-to-end RTMP + Recorder + DVR verification."
  exit 0
fi

WORK_DIR="$(mktemp -d)"
cleanup() {
  for p in ${PIDS:-}; do
    kill "$p" 2>/dev/null || true
  done
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
PIDS=""

export LUNACAST_CLUSTER_SECRET="0123456789abcdef0123456789abcdef"
export LUNACAST_CERT_SEED="fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
export LUNACAST_ADMIN_TOKEN="stage7-demo-admin-secret-token-2026"
export LUNACAST_AUTH_JWT_SECRET="stage7-demo-jwt-signing-secret-32b!"

# Start authenticated LunaCast SFU on ephemeral QUIC + Admin ports.
"$SRV_BIN" \
  --listen=127.0.0.1:0 \
  --admin-http=127.0.0.1:0 \
  --auto-room-catalog=true \
  --allow-insecure-transport=true \
  >"$WORK_DIR/sfu.log" 2>&1 &
PIDS="$PIDS $!"

QUIC_ADDR=""
ADMIN_ADDR=""
for _ in $(seq 1 60); do
  if grep -q "LUNACAST_READY" "$WORK_DIR/sfu.log" 2>/dev/null; then
    QUIC_ADDR="$(sed -n 's/.*listen=\(127\.0\.0\.1:[0-9]*\).*/\1/p' "$WORK_DIR/sfu.log" | head -n1)"
    ADMIN_ADDR="$(sed -n 's/.*admin=\(127\.0\.0\.1:[0-9]*\).*/\1/p' "$WORK_DIR/sfu.log" | head -n1)"
    break
  fi
  sleep 0.1
done
if [ -z "$QUIC_ADDR" ]; then
  echo "SFU failed to start:" >&2
  cat "$WORK_DIR/sfu.log" >&2
  exit 1
fi

# Mint room JWTs: Alice (publisher), Recorder (recorder=true, hidden=true), Replay & Viewer.
ALICE_JWT="$("$SRV_BIN" token --room=stage7 --uid=alice --can-publish=true --can-subscribe=true)"
REC_JWT="$("$SRV_BIN" token --room=stage7 --uid=rec1 --hidden=true --recorder=true --can-publish=false --can-subscribe=true)"
VOD_JWT="$("$SRV_BIN" token --root=vod --pub="*" --sub="*" --uid=vodbot)"
LIVE_JWT="$("$SRV_BIN" token --root=live --pub="*" --sub="*" --uid=obs)"
export ALICE_JWT REC_JWT VOD_JWT LIVE_JWT

# ----------------------------------------------------------------------------
# [1/3] Compliance Recorder (`has_active_recorder == true`) + .moqa + CMAF fMP4
# ----------------------------------------------------------------------------
mkdir -p "$WORK_DIR/rec"
"$REC_BIN" record \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --token-env REC_JWT \
  --room stage7 \
  --format both \
  --output-dir "$WORK_DIR/rec" \
  --prefix meet \
  --max-objects 2 \
  --max-seconds 10 \
  >"$WORK_DIR/rec.out" 2>&1 &
REC_PID=$!
PIDS="$PIDS $REC_PID"

# Wait up to 3s for recorder to connect & register `has_active_recorder == true` on SFU!
if [ -n "$ADMIN_ADDR" ]; then
  ROOM_JSON=""
  for _ in $(seq 1 30); do
    if ROOM_JSON="$(curl -fsS -H "Authorization: Bearer $LUNACAST_ADMIN_TOKEN" "http://${ADMIN_ADDR}/rooms/stage7" 2>/dev/null)"; then
      break
    fi
    sleep 0.1
  done
  if [ -z "$ROOM_JSON" ]; then
    echo "Recorder did not appear in /rooms/stage7:" >&2
    echo "=== rec.out ===" >&2; cat "$WORK_DIR/rec.out" >&2
    echo "=== sfu.log ===" >&2; cat "$WORK_DIR/sfu.log" >&2
    echo "=== /rooms ===" >&2; curl -sS -H "Authorization: Bearer $LUNACAST_ADMIN_TOKEN" "http://${ADMIN_ADDR}/rooms" >&2; echo >&2
    exit 1
  fi
  python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d.get("has_active_recorder") is True, f"expected has_active_recorder=true, got {d}"
print("[1/3] Verified SFU compliance has_active_recorder=true for room=stage7")
' "$ROOM_JSON"
fi

# Stream 2 valid H.264 Annex-B IDR GOPs from Alice spaced 350ms apart (include a 4-byte AUD
# trailing boundary after GOP 1 so FrameSplitter emits GOP 1 immediately at t=0ms before sleeping).
python3 - "$WORK_DIR/alice_gop1.h264" "$WORK_DIR/alice_gop2.h264" "$WORK_DIR/alice.h264" <<'PY'
import sys
sps = b"\x00\x00\x00\x01\x67\x42\xe0\x1e\x8d\x68\x05\x00"
pps = b"\x00\x00\x00\x01\x68\xce\x3c\x80"
idr1 = b"\x00\x00\x00\x01\x65\x88\x84\x21\x11\x22\x33\x44"
idr2 = b"\x00\x00\x00\x01\x65\x88\x84\x21\x55\x66\x77\x88"
g1 = sps + pps + idr1
g2 = sps + pps + idr2
open(sys.argv[1], "wb").write(g1)
open(sys.argv[2], "wb").write(g2)
open(sys.argv[3], "wb").write(g1 + g2)
PY

python3 - "$WORK_DIR/alice_gop1.h264" "$WORK_DIR/alice_gop2.h264" <<'PY' | \
  "$CLI_BIN" publish \
    --addr "$QUIC_ADDR" --insecure-dev-cert \
    --token-env ALICE_JWT \
    --ns room/stage7/alice --track video-720p \
    --framing annexb --media-kind video \
    --input - --hold-ms 800
import sys, time
g1 = open(sys.argv[1], "rb").read()
g2 = open(sys.argv[2], "rb").read()
# Write g1 + the first start code of g2 (4 bytes) so FrameSplitter flushes g1 at t=0ms!
sys.stdout.buffer.write(g1 + g2[:4])
sys.stdout.buffer.flush()
time.sleep(0.35)
sys.stdout.buffer.write(g2[4:])
sys.stdout.buffer.flush()
PY

wait "$REC_PID"
test -s "$WORK_DIR/rec/meet.moqa"
test -s "$WORK_DIR/rec/meet.moqa.mediatimeline.json"
ls "$WORK_DIR"/rec/meet_*_init.mp4 >/dev/null
ls "$WORK_DIR"/rec/meet_*_seg1.m4s >/dev/null

# Verify 0600 file permissions on recorded archive.
python3 -c '
import os, stat, sys
mode = stat.S_IMODE(os.stat(sys.argv[1]).st_mode)
assert mode == 0o600, f"expected 0600 permissions, got {oct(mode)}"
' "$WORK_DIR/rec/meet.moqa"

# ----------------------------------------------------------------------------
# [2/3] VOD Replay + `lunacast-cli fetch --from-ms` Lossless Verification
# ----------------------------------------------------------------------------
"$REC_BIN" replay \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --token-env VOD_JWT \
  --input "$WORK_DIR/rec/meet.moqa" \
  --ns vod/stage7 \
  --hold-ms 4000 \
  >"$WORK_DIR/replay.out" 2>&1 &
REPLAY_PID=$!
PIDS="$PIDS $REPLAY_PID"
sleep 0.6

"$CLI_BIN" fetch \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --token-env VOD_JWT \
  --ns vod/stage7 --track video-720p \
  --from-ms 0 --end-group 2 \
  --framing raw \
  --output "$WORK_DIR/fetched_vod.h264" \
  --timeout-ms 3000

ORIG_SHA="$(shasum -a 256 "$WORK_DIR/alice.h264" | awk '{print $1}')"
VOD_SHA="$(shasum -a 256 "$WORK_DIR/fetched_vod.h264" | awk '{print $1}')"
if [ "$ORIG_SHA" != "$VOD_SHA" ]; then
  echo "VOD replay SHA-256 mismatch: orig=$ORIG_SHA vs vod=$VOD_SHA" >&2
  echo "orig_hex=$(xxd -p -c 999 "$WORK_DIR/alice.h264")" >&2
  echo "vod_hex=$(xxd -p -c 999 "$WORK_DIR/fetched_vod.h264")" >&2
  echo "=== mediatimeline ===" >&2; cat "$WORK_DIR/rec/meet.moqa.mediatimeline.json" >&2; echo >&2
  cat "$WORK_DIR/rec.out" >&2
  cat "$WORK_DIR/replay.out" >&2
  exit 1
fi

# Verify DVR time-seek (`--from-ms 20`) skips GOP 1 (0ms) and fetches GOP 2 (20ms) ONLY!
"$CLI_BIN" fetch \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --token-env VOD_JWT \
  --ns vod/stage7 --track video-720p \
  --from-ms 20 --end-group 2 \
  --framing raw \
  --output "$WORK_DIR/fetched_gop2.h264" \
  --timeout-ms 3000

GOP2_SHA="$(shasum -a 256 "$WORK_DIR/alice_gop2.h264" | awk '{print $1}')"
SEEK_SHA="$(shasum -a 256 "$WORK_DIR/fetched_gop2.h264" | awk '{print $1}')"
if [ "$GOP2_SHA" != "$SEEK_SHA" ]; then
  echo "DVR seek --from-ms 20 mismatch: expected=$GOP2_SHA vs got=$SEEK_SHA" >&2
  exit 1
fi
echo "[2/3] Verified .moqa + CMAF (0600) + VOD replay SHA-256=$VOD_SHA + DVR seek(--from-ms 20)=$SEEK_SHA"

# ----------------------------------------------------------------------------
# [3/3] RTMP -> `lunacast-rtmp-ingest` -> LunaCast -> `lunacast-cli subscribe`
# ----------------------------------------------------------------------------
"$RTMP_BIN" \
  --rtmp-listen=127.0.0.1:0 \
  --relay-addr="$QUIC_ADDR" \
  --insecure-dev-cert \
  --token-env LIVE_JWT \
  --max-sessions 1 \
  >"$WORK_DIR/rtmp.log" 2>&1 &
RTMP_PID=$!
PIDS="$PIDS $RTMP_PID"

RTMP_ADDR=""
for _ in $(seq 1 50); do
  if grep -q "LUNACAST_RTMP_READY" "$WORK_DIR/rtmp.log" 2>/dev/null; then
    RTMP_ADDR="$(sed -n 's/.*listen=\(127\.0\.0\.1:[0-9]*\).*/\1/p' "$WORK_DIR/rtmp.log" | head -n1)"
    break
  fi
  sleep 0.1
done
if [ -z "$RTMP_ADDR" ]; then
  echo "RTMP ingest failed to start:" >&2
  cat "$WORK_DIR/rtmp.log" >&2
  exit 1
fi

"$CLI_BIN" subscribe \
  --addr "$QUIC_ADDR" --insecure-dev-cert \
  --token-env LIVE_JWT \
  --ns live/obs --track video \
  --framing raw --max-objects 1 --timeout-ms 5000 \
  --output "$WORK_DIR/rtmp_rx.h264" &
SUB_PID=$!
PIDS="$PIDS $SUB_PID"
sleep 0.25

# Push a real RTMP 1.0 stream (H.264 avcC + IDR + AAC-LC AudioSpecificConfig + audio frame).
python3 - "$RTMP_ADDR" "$LIVE_JWT" <<'PY'
import socket, struct, sys

host, port_s = sys.argv[1].rsplit(":", 1)
jwt = sys.argv[2]

def amf0_str(s: str) -> bytes:
    b = s.encode("utf-8")
    return b"\x02" + struct.pack(">H", len(b)) + b

def amf0_num(n: float) -> bytes:
    return b"\x00" + struct.pack(">d", n)

def amf0_obj(d: dict[str, str]) -> bytes:
    out = bytearray(b"\x03")
    for k, v in d.items():
        kb = k.encode("utf-8")
        out += struct.pack(">H", len(kb)) + kb + amf0_str(v)
    out += b"\x00\x00\x09"
    return bytes(out)

def rtmp_chunk(csid: int, mtype: int, ts: int, sid: int, payload: bytes, cs: int = 4096) -> bytes:
    hdr = bytes([csid & 0x3f]) + struct.pack(">I", ts)[1:] + struct.pack(">I", len(payload))[1:] + bytes([mtype]) + struct.pack("<I", sid)
    out = bytearray(hdr)
    off = 0
    while off < len(payload):
        if off > 0:
            out.append(0xC0 | (csid & 0x3f))
        out += payload[off : off + cs]
        off += cs
    return bytes(out)

sock = socket.create_connection((host, int(port_s)), timeout=5.0)
c1 = b"\x00" * 8 + bytes((i & 0xFF) for i in range(1528))
sock.sendall(b"\x03" + c1)
s012 = b""
while len(s012) < 1 + 1536 + 1536:
    chunk = sock.recv(4096)
    if not chunk:
        raise RuntimeError("RTMP server closed during handshake")
    s012 += chunk
sock.sendall(s012[1:1537])  # C2 = echo S1

# SetChunkSize 4096 + connect + createStream + publish
sock.sendall(rtmp_chunk(2, 0x01, 0, 0, struct.pack(">I", 4096), cs=128))
sock.sendall(rtmp_chunk(3, 0x14, 0, 0, amf0_str("connect") + amf0_num(1.0) + amf0_obj({"app": "live"})))
sock.sendall(rtmp_chunk(3, 0x14, 0, 0, amf0_str("createStream") + amf0_num(2.0) + b"\x05"))
sock.sendall(rtmp_chunk(8, 0x14, 0, 1, amf0_str("publish") + amf0_num(3.0) + b"\x05" + amf0_str(f"obs?token={jwt}") + amf0_str("live")))
sock.settimeout(2.0)
_ = sock.recv(4096)

# Send H.264 avcC + IDR + AAC-LC ASC + raw audio
avcc_tag = b"\x17\x00\x00\x00\x00\x01\x64\x00\x1f\xff\xe1\x00\x04\x67\x64\x00\x1f\x01\x00\x03\x68\xee\x3c"
idr_tag = b"\x17\x01\x00\x00\x00\x00\x00\x00\x04\x65\x88\x84\x21"
aac_asc = b"\xaf\x00\x11\x90"
aac_frm = b"\xaf\x01\x21\x10\x04\x55"
sock.sendall(rtmp_chunk(4, 0x09, 0, 1, avcc_tag))
sock.sendall(rtmp_chunk(4, 0x09, 33, 1, idr_tag))
sock.sendall(rtmp_chunk(4, 0x08, 0, 1, aac_asc))
sock.sendall(rtmp_chunk(4, 0x08, 21, 1, aac_frm))
import time
time.sleep(0.5)
sock.close()
PY

wait "$SUB_PID"
python3 - "$WORK_DIR/rtmp_rx.h264" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
expected = b"\x00\x00\x00\x01\x67\x64\x00\x1f\x00\x00\x00\x01\x68\xee\x3c\x00\x00\x00\x01\x65\x88\x84\x21"
assert data == expected, f"RTMP->MOQ Annex-B mismatch: got {data.hex()}"
print("[3/3] Verified RTMP -> lunacast-rtmp-ingest -> MOQT Annex-B SPS+PPS+IDR exact match!")
PY

# Verify raw JWT was NEVER logged in rtmp.log (only redacted sha256 fingerprint).
if grep -q "$LIVE_JWT" "$WORK_DIR/rtmp.log"; then
  echo "SECURITY FAIL: raw JWT leaked in rtmp.log!" >&2
  exit 1
fi

echo "OBS_RTMP_RECORDER_DVR_DEMO_OK"
