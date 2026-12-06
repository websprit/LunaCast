#!/usr/bin/env bash
# Reproducible Headless Chrome WebTransport over HTTP/3 + MOQT `draft-23` E2E Verification.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== LunaCast Headless Chrome WebTransport + MOQT draft-23 + Wasm-GC SDK E2E ==="
"$ROOT_DIR/scripts/build_web_wasm.sh" >/dev/null
moon build --target native --release bench/wt_echo >/dev/null
moon build --target native --release cmd/lunacast >/dev/null
python3 "$ROOT_DIR/scripts/e2e_chrome_webtransport.py"
