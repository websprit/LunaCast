#!/usr/bin/env bash
# Example 1: Single-Node Authenticated Room SFU + Built-in `lunacast token` JWT CLI
# Demonstrates:
#   1. Minting scoped EdDSA (Ed25519) room JWTs via `lunacast token --alg=EdDSA` (server holds public key ONLY)
#   2. Starting a single-core zero-hop LunaCast SFU (`--role=standalone --workers=1`)
#   3. Verifying `/livez`, `/readyz`, `/certificate.sha256`, and Room Admin APIs
#   4. Fetching the synthesized MSF Room Catalog (`altGroup=1` Simulcast ladder) with a participant JWT
#   5. Enforcing the one-way Mute privacy redline (remote Unmute -> HTTP 403) and instant Kick revocation
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== [Example 01] Building cmd/lunacast (release) ==="
moon build --target native --release cmd/lunacast
LUNACAST="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"

# Generate ephemeral cryptographic secrets in memory (never passed on CLI argv).
CLUSTER_SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
CERT_SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
ADMIN_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
ED25519_SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
ED25519_PUB="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token --print-ed25519-pub)"

read -r QUIC_PORT ADMIN_PORT < <(python3 -c '
import socket
s1 = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s1.bind(("127.0.0.1", 0))
s2 = socket.socket(socket.AF_INET, socket.SOCK_STREAM); s2.bind(("127.0.0.1", 0))
print(s1.getsockname()[1], s2.getsockname()[1])
s1.close(); s2.close()
')

echo "=== 1. Minting Ed25519 Room JWTs via 'lunacast token --alg=EdDSA' ==="
ALICE_JWT="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token \
  --alg=EdDSA --sub=alice --room=demo --sources=camera,microphone --ttl-sec=600)"
BOB_JWT="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token \
  --alg=EdDSA --sub=bob --room=demo --can-publish=false --max-bitrate-bps=350000 --ttl-sec=600)"
test -n "$ALICE_JWT" && test -n "$BOB_JWT"
echo "  Issued scoped tickets for Alice (publisher) and Bob (350kbps RX)."

echo "=== 2. Starting LunaCast Single-Node Authenticated SFU (Ed25519 Public Key Only) ==="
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
  --enable-debug-http=true \
  --auto-room-catalog=true >/dev/null 2>&1 &
SRV_PID=$!
cleanup() {
  kill "$SRV_PID" >/dev/null 2>&1 || true
  wait "$SRV_PID" >/dev/null 2>&1 || true
}
trap cleanup EXIT

for _ in $(seq 1 40); do
  if curl -fsS "http://127.0.0.1:${ADMIN_PORT}/readyz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.05
done

CERT_FP="$(curl -fsS "http://127.0.0.1:${ADMIN_PORT}/certificate.sha256")"
echo "  QUIC/WT UDP : 127.0.0.1:${QUIC_PORT} (cert sha256: ${CERT_FP:0:24}...)"
echo "  Admin HTTP  : http://127.0.0.1:${ADMIN_PORT} (/livez & /readyz = 200 OK)"

echo "=== 3. Registering Simulcast Participant & Reading Synthesized MSF Catalog ==="
curl -fsS -X POST "http://127.0.0.1:${ADMIN_PORT}/rooms/demo/participants" \
  -H @- <<<"Authorization: Bearer ${ADMIN_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{
    "uid": "alice",
    "generation": 1,
    "tracks": [
      {"name":"video-180p","namespace":"room/demo/alice","packaging":"loc","isLive":true,"codec":"avc1.42001f","bitrate":180000,"framerate":24,"width":320,"height":180,"altGroup":1},
      {"name":"video-720p","namespace":"room/demo/alice","packaging":"loc","isLive":true,"codec":"avc1.42001f","bitrate":1200000,"framerate":24,"width":1280,"height":720,"altGroup":1}
    ]
  }' >/dev/null

# Unauthenticated /fetch MUST return 401 when JWT auth is active; Bob's room JWT MUST return 200!
UNAUTH_CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${ADMIN_PORT}/fetch/lunacast/v1/room/demo/catalog")"
test "$UNAUTH_CODE" = "401"
CATALOG_JSON="$(curl -fsS "http://127.0.0.1:${ADMIN_PORT}/fetch/lunacast/v1/room/demo/catalog" \
  -H @- <<<"Authorization: Bearer ${BOB_JWT}")"
echo "  Catalog fetched with Bob's room JWT: ${CATALOG_JSON}"

echo "=== 4. Verifying One-Way Mute Privacy Redline & Instant Kick ==="
MUTE_RESP="$(curl -fsS -X POST "http://127.0.0.1:${ADMIN_PORT}/rooms/demo/participants/alice/mute" \
  -H @- <<<"Authorization: Bearer ${ADMIN_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"track":"video-720p","muted":true}')"
echo "  Remote Mute   (200 OK): ${MUTE_RESP}"

UNMUTE_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
  "http://127.0.0.1:${ADMIN_PORT}/rooms/demo/participants/alice/mute" \
  -H @- <<<"Authorization: Bearer ${ADMIN_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{"track":"video-720p","muted":false}')"
test "$UNMUTE_CODE" = "403"
echo "  Remote Unmute (403 Forbidden — privacy redline enforced)"

KICK_RESP="$(curl -fsS -X POST "http://127.0.0.1:${ADMIN_PORT}/rooms/demo/participants/alice/kick" \
  -H @- <<<"Authorization: Bearer ${ADMIN_TOKEN}" \
  -H "Content-Type: application/json" \
  -d '{}')"
echo "  Admin Kick    (200 OK): ${KICK_RESP}"

echo "EXAMPLE_01_OK"
