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

exec moon run --deny-warn scripts/imquic_control.mbtx -- --suite "$IMQUIC_EXAMPLES_DIR" "$@"
