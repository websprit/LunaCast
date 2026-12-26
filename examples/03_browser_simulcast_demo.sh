#!/usr/bin/env bash
# Example 3: Zero-Bundler Browser WebTransport + WebCodecs Simulcast Room Demo
# Builds `web/lunacast_wasm.wasm`, starts an authenticated `--auto-room-catalog` LunaCast SFU plus a
# local static HTTP server for `web/`, and prints pre-filled URLs for:
#   - Alice (Simulcast Publisher: `video-180p` + `video-360p` Annex-B H.264, camera or canvas fallback)
#   - Bob   (Bandwidth-constrained 300 kbps Subscriber -> auto-selected `320x180` rendition)
#   - Carol (Unconstrained Subscriber -> auto-selected `640x360` rendition)
# Pass `--smoke-check` to verify server/Wasm readiness non-interactively and exit cleanly.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

SMOKE_ONLY=0
if [[ "${1:-}" == "--smoke-check" ]]; then
  SMOKE_ONLY=1
fi

QUIC_PORT="${QUIC_PORT:-4433}"
ADMIN_PORT="${ADMIN_PORT:-8080}"
WEB_PORT="${WEB_PORT:-8090}"
if [[ "$SMOKE_ONLY" -eq 1 ]]; then
  read -r QUIC_PORT ADMIN_PORT WEB_PORT < <(python3 -c '
import socket
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(("127.0.0.1", 0))
t1 = socket.socket(socket.AF_INET, socket.SOCK_STREAM); t1.bind(("127.0.0.1", 0))
t2 = socket.socket(socket.AF_INET, socket.SOCK_STREAM); t2.bind(("127.0.0.1", 0))
print(u.getsockname()[1], t1.getsockname()[1], t2.getsockname()[1])
u.close(); t1.close(); t2.close()
')
fi

./scripts/build_web_wasm.sh
moon build --target native --release cmd/lunacast
LUNACAST="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"

CLUSTER_SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
CERT_SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
ADMIN_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
ED25519_SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
ED25519_PUB="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token --print-ed25519-pub)"

LUNACAST_CLUSTER_SECRET="$CLUSTER_SECRET" \
LUNACAST_CERT_SEED="$CERT_SEED" \
LUNACAST_ADMIN_TOKEN="$ADMIN_TOKEN" \
LUNACAST_AUTH_JWT_ED25519_PUB="$ED25519_PUB" \
LUNACAST_AUTH_REQUIRED_ROOT="room" \
"$LUNACAST" \
  --role=standalone \
  --workers=1 \
  --listen="127.0.0.1:${QUIC_PORT}" \
  --admin-http="127.0.0.1:${ADMIN_PORT}" \
  --allowed-origins="http://127.0.0.1:${WEB_PORT},http://localhost:${WEB_PORT}" \
  --auto-room-catalog=true >/dev/null 2>&1 &
SRV_PID=$!

python3 -m http.server "$WEB_PORT" --bind 127.0.0.1 --directory "$ROOT_DIR/web" >/dev/null 2>&1 &
WEB_PID=$!

cleanup() {
  kill "$WEB_PID" "$SRV_PID" >/dev/null 2>&1 || true
  wait "$WEB_PID" "$SRV_PID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

probe_ready() {
  local status
  status="$(curl -fsS --noproxy '*' --max-time 2 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null)" || return 1
  [[ "$status" == "200" ]]
}

READY=0
DEADLINE=$((SECONDS + 10))
for _ in $(seq 1 40); do
  (( SECONDS < DEADLINE )) || break
  if ! kill -0 "$SRV_PID" 2>/dev/null || ! kill -0 "$WEB_PID" 2>/dev/null; then
    echo "ERROR: Simulcast server exited during startup" >&2
    exit 1
  fi
  if probe_ready "http://127.0.0.1:${ADMIN_PORT}/readyz" && \
     probe_ready "http://127.0.0.1:${WEB_PORT}/lunacast_wasm.wasm" && \
     kill -0 "$SRV_PID" 2>/dev/null && kill -0 "$WEB_PID" 2>/dev/null; then
    READY=1
    break
  fi
  sleep 0.1
done

if [[ "$READY" -ne 1 ]]; then
  echo "ERROR: Timed out waiting for simulcast /readyz and /lunacast_wasm.wasm" >&2
  exit 1
fi
if [[ "$SMOKE_ONLY" -eq 1 ]]; then
  echo "EXAMPLE_03_SMOKE_OK"
  exit 0
fi

ALICE_JWT="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token \
  --alg=EdDSA --sub=alice --room=demo --sources=camera,microphone --ttl-sec=7200)"
BOB_JWT="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token \
  --alg=EdDSA --sub=bob --room=demo --can-publish=false --max-bitrate-bps=300000 --ttl-sec=7200)"
CAROL_JWT="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token \
  --alg=EdDSA --sub=carol --room=demo --can-publish=false --ttl-sec=7200)"

WT_URL="https%3A%2F%2F127.0.0.1%3A${QUIC_PORT}%2Fmoq"
ADM_URL="http%3A%2F%2F127.0.0.1%3A${ADMIN_PORT}"
BASE_WEB="http://127.0.0.1:${WEB_PORT}/index.html?wt=${WT_URL}&admin=${ADM_URL}&room=demo"

cat <<EOF

================================================================================
LunaCast Browser Simulcast Room Ready!
  QUIC / WebTransport : https://127.0.0.1:${QUIC_PORT}/moq (pinned via serverCertificateHashes)
  Admin & WS QMUX-v1  : http://127.0.0.1:${ADMIN_PORT}
  Static Web UI       : http://127.0.0.1:${WEB_PORT}

Open two or three Chrome tabs and click "Join Room"
(Ed25519 JWTs are placed in URL fragments #jwt=... so they are never sent in HTTP requests or Referer headers, and are wiped from the address bar immediately on load):
  1) Alice (Simulcast Publisher: 180p + 360p):
     ${BASE_WEB}&uid=alice&pub=simulcast#jwt=${ALICE_JWT}

  2) Bob (300 kbps Rate-Capped Subscriber -> SFU selects 320x180):
     ${BASE_WEB}&uid=bob&pub=recvonly#jwt=${BOB_JWT}

  3) Carol (Uncapped Subscriber -> SFU selects 640x360):
     ${BASE_WEB}&uid=carol&pub=recvonly#jwt=${CAROL_JWT}
================================================================================
EOF

echo "Press Ctrl+C to stop the demo servers..."
wait "$SRV_PID"
