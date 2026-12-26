#!/usr/bin/env bash
# Example 4: Minimal Closed-Loop Local & LAN Multi-Machine Browser Video Meeting
# Builds `web/lunacast_wasm.wasm` and `cmd/lunacast`, starts:
#   1) Authenticated `--auto-room-catalog=true --high-throughput` LunaCast SFU:
#      - QUIC / WebTransport bound to BIND_HOST (default 127.0.0.1)
#      - Admin / internal WS bound strictly to `127.0.0.1` (never exposed to LAN)
#   2) `examples/meeting_dev_server.py`:
#      - Supports external Let's Encrypt domain / `shortlived` IP certs (`TLS_CERT` + `TLS_KEY` or
#        `--tls-cert=... --tls-key=...`) with live mtime hot-reload, automatic `mkcert` local CA,
#        or automatic `openssl` LAN IP SAN self-signed HTTPS fallback;
#      - Serves same-origin `/certificate.sha256`, `/api/config`, `/api/token`, and `/ws` QMUX proxy.
#
# Modes & Environment Overrides:
#   ./examples/04_browser_meeting_demo.sh                  # Loopback only, development use
#   BIND_HOST=0.0.0.0 requires HTTPS and LUNACAST_MEETING_ACCESS_CODE (16+ characters).
#   BIND_HOST=127.0.0.1 ./examples/04_browser_meeting_demo.sh  # Pure loopback HTTP mode
#   PUBLIC_HOST=meet.lan.example.com TLS_CERT=/path/fullchain.pem TLS_KEY=/path/privkey.pem ./examples/04_browser_meeting_demo.sh
#   ./examples/04_browser_meeting_demo.sh --smoke-check    # Non-interactive HTTPS loopback smoke test
#   ./examples/04_browser_meeting_demo.sh --e2e            # Headless Chrome WT + WS on loopback
#   ./examples/04_browser_meeting_demo.sh --e2e --bind=0.0.0.0  # LAN E2E with a temporary access code
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

MODE="interactive"
LOOPBACK_ONLY=0
BIND_HOST="${BIND_HOST:-127.0.0.1}"
PUBLIC_HOST="${PUBLIC_HOST:-}"
TLS_MODE="${TLS_MODE:-auto}"
TLS_CERT="${TLS_CERT:-}"
TLS_KEY="${TLS_KEY:-}"
ACCESS_CODE="${LUNACAST_MEETING_ACCESS_CODE:-}"

for arg in "$@"; do
  case "$arg" in
    --smoke-check) MODE="smoke" ;;
    --e2e) MODE="e2e" ;;
    --loopback-only) LOOPBACK_ONLY=1 ;;
    --bind=*) BIND_HOST="${arg#*=}" ;;
    --public-host=*) PUBLIC_HOST="${arg#*=}" ;;
    --tls-mode=*) TLS_MODE="${arg#*=}" ;;
    --tls-cert=*) TLS_CERT="${arg#*=}" ;;
    --tls-key=*) TLS_KEY="${arg#*=}" ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done
if [[ "$LOOPBACK_ONLY" -eq 1 ]]; then
  BIND_HOST="127.0.0.1"
fi

if [[ ( -n "$TLS_CERT" && -z "$TLS_KEY" ) || ( -z "$TLS_CERT" && -n "$TLS_KEY" ) ]]; then
  echo "ERROR: --tls-cert / TLS_CERT and --tls-key / TLS_KEY must be provided together" >&2
  exit 2
fi

if [[ "$MODE" == "e2e" ]]; then
  "$ROOT_DIR/scripts/build_web_wasm.sh" >/dev/null
  moon build --target native --release cmd/lunacast >/dev/null
  LUNACAST_E2E_BIND_HOST="$BIND_HOST" python3 "$ROOT_DIR/scripts/e2e_chrome_meeting.py"
  exit 0
fi

./scripts/build_web_wasm.sh
moon build --target native --release cmd/lunacast
LUNACAST="$ROOT_DIR/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe"

SRV_PID=""
WEB_PID=""
SRV_LOG="$(mktemp -t lunacast_meet_srv.XXXXXX)"
WEB_LOG="$(mktemp -t lunacast_meet_web.XXXXXX)"
cleanup() {
  if [[ -n "$WEB_PID" ]]; then kill "$WEB_PID" >/dev/null 2>&1 || true; fi
  if [[ -n "$SRV_PID" ]]; then kill "$SRV_PID" >/dev/null 2>&1 || true; fi
  if [[ -n "$WEB_PID" ]]; then wait "$WEB_PID" >/dev/null 2>&1 || true; fi
  if [[ -n "$SRV_PID" ]]; then wait "$SRV_PID" >/dev/null 2>&1 || true; fi
  rm -f "$SRV_LOG" "$WEB_LOG" "${STATE_FILE:-}" "${REVOCATIONS:-}"
}
trap cleanup EXIT INT TERM

if [[ "$MODE" == "smoke" ]]; then
  read -r QUIC_PORT ADMIN_PORT WEB_PORT < <(python3 -c '
import socket
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(("127.0.0.1", 0))
t1 = socket.socket(socket.AF_INET, socket.SOCK_STREAM); t1.bind(("127.0.0.1", 0))
t2 = socket.socket(socket.AF_INET, socket.SOCK_STREAM); t2.bind(("127.0.0.1", 0))
print(u.getsockname()[1], t1.getsockname()[1], t2.getsockname()[1])
u.close(); t1.close(); t2.close()
')
  BIND_HOST="127.0.0.1"
  ACCESS_CODE="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
  TLS_MODE="https"
else
  QUIC_PORT="${QUIC_PORT:-4433}"
  ADMIN_PORT="${ADMIN_PORT:-8080}"
  WEB_PORT="${WEB_PORT:-8090}"
fi

LAN_IP=""
ALL_LAN_IPS=()
IS_LOOPBACK=0
if [[ "$BIND_HOST" == "127.0.0.1" || "$BIND_HOST" == "localhost" || "$BIND_HOST" == "::1" ]]; then
  IS_LOOPBACK=1
else
  while IFS= read -r _lip; do
    if [[ -n "$_lip" ]]; then
      ALL_LAN_IPS+=("$_lip")
      LAN_IP="${LAN_IP:-$_lip}"
    fi
  done < <(python3 "$ROOT_DIR/examples/meeting_dev_server.py" --print-all-lan-ips)
fi

SCHEME="http"
if [[ "$TLS_MODE" == "https" || -n "$TLS_CERT" || ( "$TLS_MODE" == "auto" && "$IS_LOOPBACK" -eq 0 ) ]]; then
  SCHEME="https"
fi

fmt_url_host() {
  local h="${1#\[}"
  h="${h%\]}"
  if [[ "$h" == *:* ]]; then
    echo "[${h}]"
  else
    echo "$h"
  fi
}

add_origin_host() {
  local h
  h="$(fmt_url_host "$1")"
  ORIGINS="${ORIGINS:+${ORIGINS},}${SCHEME}://${h}:${WEB_PORT}"
  if [[ ( "$SCHEME" == "https" && "$WEB_PORT" == "443" ) || ( "$SCHEME" == "http" && "$WEB_PORT" == "80" ) ]]; then
    ORIGINS="${ORIGINS},${SCHEME}://${h}"
  fi
}

ORIGINS=""
add_origin_host "127.0.0.1"
add_origin_host "localhost"
if [[ "$BIND_HOST" == "::" || "$BIND_HOST" == "::1" ]]; then
  add_origin_host "::1"
fi
if [[ "$IS_LOOPBACK" -eq 0 && "$BIND_HOST" != "0.0.0.0" && "$BIND_HOST" != "::" ]]; then
  add_origin_host "$BIND_HOST"
fi
if [[ "${#ALL_LAN_IPS[@]}" -gt 0 ]]; then
  for _lip in "${ALL_LAN_IPS[@]}"; do
    add_origin_host "$_lip"
  done
fi
SANITIZED_PUBLIC_HOSTS=()
if [[ -n "$PUBLIC_HOST" ]]; then
  _SAN_RAW="$(python3 "$ROOT_DIR/examples/meeting_dev_server.py" --print-sanitized-hosts "$PUBLIC_HOST")"
  while IFS= read -r _sh; do
    if [[ -n "$_sh" ]]; then
      SANITIZED_PUBLIC_HOSTS+=("$_sh")
      add_origin_host "$_sh"
    fi
  done <<< "$_SAN_RAW"
fi

QUIC_LISTEN_ADDR="$(fmt_url_host "$BIND_HOST"):${QUIC_PORT}"

CLUSTER_SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
CERT_SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
ADMIN_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
ED25519_SEED="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
ED25519_PUB="$(LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" "$LUNACAST" token --print-ed25519-pub)"
if [[ "$IS_LOOPBACK" -eq 0 && ( "${#ACCESS_CODE}" -lt 16 || "$SCHEME" != "https" ) ]]; then
  echo "LAN development requires HTTPS and LUNACAST_MEETING_ACCESS_CODE (at least 16 characters)." >&2
  exit 2
fi
STATE_FILE="$(mktemp "${TMPDIR:-/tmp}/lunacast_meeting_state.XXXXXX")"
REVOCATIONS="$(mktemp "${TMPDIR:-/tmp}/lunacast_revocations.XXXXXX")"
printf 'lunacast-revocations-v1\n' > "$REVOCATIONS"
chmod 600 "$STATE_FILE"

LUNACAST_CLUSTER_SECRET="$CLUSTER_SECRET" \
LUNACAST_CERT_SEED="$CERT_SEED" \
LUNACAST_ADMIN_TOKEN="$ADMIN_TOKEN" \
LUNACAST_AUTH_JWT_ED25519_PUB="$ED25519_PUB" \
LUNACAST_AUTH_REQUIRED_ROOT="room" \
"$LUNACAST" \
  --role=standalone \
  --workers=1 \
  --high-throughput \
  --listen="$QUIC_LISTEN_ADDR" \
  --revocation-file="$REVOCATIONS" \
  --admin-http="127.0.0.1:${ADMIN_PORT}" \
  --allowed-origins="$ORIGINS" \
  --auto-room-catalog=true >"$SRV_LOG" 2>&1 &
SRV_PID=$!

DEV_ARGS=(
  "--development-only"
  "--host=${BIND_HOST}"
  "--port=${WEB_PORT}"
  "--web-dir=${ROOT_DIR}/web"
  "--lunacast-bin=${LUNACAST}"
  "--quic-port=${QUIC_PORT}"
  "--admin-url=http://127.0.0.1:${ADMIN_PORT}"
  "--default-room=standup"
  "--tls-mode=${TLS_MODE}"
  "--identity-state-file=${STATE_FILE}"
)
if [[ -n "$PUBLIC_HOST" ]]; then DEV_ARGS+=("--public-host=${PUBLIC_HOST}"); fi
if [[ -n "$TLS_CERT" ]]; then DEV_ARGS+=("--tls-cert=${TLS_CERT}" "--tls-key=${TLS_KEY}"); fi
LUNACAST_AUTH_ED25519_SEED_HEX="$ED25519_SEED" \
LUNACAST_MEETING_ACCESS_CODE="$ACCESS_CODE" \
python3 "$ROOT_DIR/examples/meeting_dev_server.py" "${DEV_ARGS[@]}" >"$WEB_LOG" 2>&1 &
WEB_PID=$!

CURL_BASE=("--noproxy" "*" "--max-time" "3")
if [[ "$SCHEME" == "https" ]]; then
  CURL_BASE+=("-k")
fi

READY=0
for _ in $(seq 1 60); do
  if ! kill -0 "$SRV_PID" >/dev/null 2>&1 || ! kill -0 "$WEB_PID" >/dev/null 2>&1; then
    break
  fi
  if curl -fsS --noproxy '*' --max-time 2 "http://127.0.0.1:${ADMIN_PORT}/readyz" >/dev/null 2>&1 && \
     curl -fsS "${CURL_BASE[@]}" "${SCHEME}://127.0.0.1:${WEB_PORT}/api/config" >/dev/null 2>&1 && \
     curl -fsS "${CURL_BASE[@]}" "${SCHEME}://127.0.0.1:${WEB_PORT}/meeting.html" >/dev/null 2>&1 && \
     curl -fsS "${CURL_BASE[@]}" "${SCHEME}://127.0.0.1:${WEB_PORT}/lunacast_wasm.wasm" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 0.05
done

if [[ "$READY" -ne 1 ]]; then
  echo "ERROR: LunaCast meeting demo servers failed to become ready" >&2
  echo "--- lunacast log ---" >&2
  tail -n 30 "$SRV_LOG" >&2 || true
  echo "--- meeting_dev_server log ---" >&2
  tail -n 30 "$WEB_LOG" >&2 || true
  exit 1
fi

if [[ "$MODE" == "smoke" ]]; then
  PROBE_HOST="127.0.0.1"
  # 1. Verify LAN/HTTPS same-origin EdDSA token minting + access code gate + anti-impersonation (409).
  if [[ -n "$ACCESS_CODE" ]]; then
    NO_CODE_STATUS="$(curl -sS "${CURL_BASE[@]}" -o /dev/null -w "%{http_code}" -X POST "https://${PROBE_HOST}:${WEB_PORT}/api/token" \
      -H "Content-Type: application/json" \
      -H "Origin: https://${PROBE_HOST}:${WEB_PORT}" \
      -d '{"room":"standup","uid":"alice","maxBitrateBps":0}')"
    if [[ "$NO_CODE_STATUS" != "401" ]]; then
      echo "ERROR: expected 401 when accessCode is omitted on LAN, got ${NO_CODE_STATUS}" >&2
      exit 1
    fi
  fi
  SMOKE_BODY="{\"room\":\"standup\",\"uid\":\"alice\",\"maxBitrateBps\":0,\"accessCode\":\"${ACCESS_CODE}\"}"
  TOKEN_JSON="$(curl -fsS "${CURL_BASE[@]}" -X POST "https://${PROBE_HOST}:${WEB_PORT}/api/token" \
    -H "Content-Type: application/json" \
    -H "Origin: https://${PROBE_HOST}:${WEB_PORT}" \
    --data-binary @- <<<"$SMOKE_BODY")"
  python3 -c '
import json, sys
d = json.load(sys.stdin)
host = sys.argv[1]
tok = d.get("token", "")
assert len(tok.split(".")) == 3 and len(tok) > 40, "invalid token"
assert d.get("identityToken"), "missing identityToken"
assert int(d.get("gen", 0)) >= 1, "invalid generation"
assert len(d.get("certSha256", "")) == 64, "missing certSha256"
assert d.get("wtUrl", "").startswith(f"https://{host}:"), "unexpected wtUrl"
assert d.get("wsUrl", "").startswith(f"wss://{host}:"), "unexpected wsUrl"
' "$PROBE_HOST" <<<"$TOKEN_JSON"
  IMPERSONATE_CODE="$(curl -sS "${CURL_BASE[@]}" -o /dev/null -w "%{http_code}" -X POST "https://${PROBE_HOST}:${WEB_PORT}/api/token" \
    -H "Content-Type: application/json" \
    -H "Origin: https://${PROBE_HOST}:${WEB_PORT}" \
    --data-binary @- <<<"$SMOKE_BODY")"
  if [[ "$IMPERSONATE_CODE" != "409" ]]; then
    echo "ERROR: expected 409 on UID impersonation without alice identityToken, got ${IMPERSONATE_CODE}" >&2
    exit 1
  fi

  # 2. Verify cross-origin POST /api/token is rejected (403), missing Origin POST is rejected (403),
  #    and DNS-rebinding forged Host is rejected (403).
  CROSS_CODE="$(curl -sS "${CURL_BASE[@]}" -o /dev/null -w "%{http_code}" -X POST "https://127.0.0.1:${WEB_PORT}/api/token" \
    -H "Content-Type: application/json" \
    -H "Origin: https://evil.example" \
    -d '{"room":"standup","uid":"mallory"}')"
  NO_ORIG_CODE="$(curl -sS "${CURL_BASE[@]}" -o /dev/null -w "%{http_code}" -X POST "https://127.0.0.1:${WEB_PORT}/api/token" \
    -H "Content-Type: application/json" \
    -d '{"room":"standup","uid":"mallory"}')"
  REBIND_CODE="$(curl -sS "${CURL_BASE[@]}" -o /dev/null -w "%{http_code}" "https://127.0.0.1:${WEB_PORT}/api/config" \
    -H "Host: rebind.attacker.example:${WEB_PORT}")"
  if [[ "$CROSS_CODE" != "403" || "$NO_ORIG_CODE" != "403" || "$REBIND_CODE" != "403" ]]; then
    echo "ERROR: security guard check failed (cross=${CROSS_CODE}, no_origin=${NO_ORIG_CODE}, rebind=${REBIND_CODE})" >&2
    exit 1
  fi
  HEAD_CERT_CODE="$(curl -sS "${CURL_BASE[@]}" -I -o /dev/null -w "%{http_code}" "https://127.0.0.1:${WEB_PORT}/certificate.sha256")"
  HEAD_CFG_CODE="$(curl -sS "${CURL_BASE[@]}" -I -o /dev/null -w "%{http_code}" "https://127.0.0.1:${WEB_PORT}/api/config")"
  SAN_OUT="$(python3 "$ROOT_DIR/examples/meeting_dev_server.py" --print-sanitized-hosts "https://Meet.LAN.Example.com:8443")"
  if [[ "$HEAD_CERT_CODE" != "200" || "$HEAD_CFG_CODE" != "200" || "$SAN_OUT" != "meet.lan.example.com" ]]; then
    echo "ERROR: HEAD / host-sanitization check failed (cert=${HEAD_CERT_CODE}, cfg=${HEAD_CFG_CODE}, san=${SAN_OUT})" >&2
    exit 1
  fi
  echo "EXAMPLE_04_SMOKE_OK"
  exit 0
fi

PRIMARY_HOST=""
if [[ "$IS_LOOPBACK" -eq 1 ]]; then
  PRIMARY_HOST="$(fmt_url_host "$BIND_HOST")"
elif [[ "${#SANITIZED_PUBLIC_HOSTS[@]}" -gt 0 ]]; then
  PRIMARY_HOST="$(fmt_url_host "${SANITIZED_PUBLIC_HOSTS[0]}")"
else
  PRIMARY_HOST="$(fmt_url_host "${LAN_IP:-127.0.0.1}")"
fi

cat <<EOF

================================================================================
LunaCast Multi-Machine Browser Video Meeting Ready!
  QUIC / WebTransport : https://${PRIMARY_HOST}:${QUIC_PORT}/moq (pinned via same-origin certSha256)
  Same-Origin WS QMUX : $( [[ "$SCHEME" == "https" ]] && echo "wss" || echo "ws" )://${PRIMARY_HOST}:${WEB_PORT}/ws (proxied to 127.0.0.1:${ADMIN_PORT})
  Internal Admin HTTP : http://127.0.0.1:${ADMIN_PORT} (loopback only, Ed25519 public-key auth)

Development only. Supply the access code separately when configured.
  Meeting URL         : ${SCHEME}://${PRIMARY_HOST}:${WEB_PORT}/meeting.html
  Localhost Tab A     : ${SCHEME}://127.0.0.1:${WEB_PORT}/meeting.html?room=standup&uid=alice
  Localhost Tab B     : ${SCHEME}://127.0.0.1:${WEB_PORT}/meeting.html?room=standup&uid=bob

TLS / Certificate Notes:
  - External Let's Encrypt domain cert (`dns-01` -> LAN IP) or public `shortlived` IP cert:
    PUBLIC_HOST=meet.lan.example.com TLS_CERT=/path/fullchain.pem TLS_KEY=/path/privkey.pem ./examples/04_browser_meeting_demo.sh
    (Certificates are hot-reloaded automatically when renewed on disk.)
  - Without external certs, mkcert (if installed) or an auto-generated SAN self-signed cert is used;
    use a trusted development CA on each test device before granting media permissions.
  - Never reverse-proxy this demo. Public meetings use deploy/meeting.
================================================================================
EOF

echo "Press Ctrl+C to stop the meeting servers..."
while kill -0 "$SRV_PID" >/dev/null 2>&1 && kill -0 "$WEB_PID" >/dev/null 2>&1; do
  sleep 0.5
done
echo "One of the meeting demo processes exited." >&2
exit 1
