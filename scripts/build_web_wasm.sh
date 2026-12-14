#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "Building LunaCast Wasm-GC SDK (wasm_sdk -> web/lunacast_wasm.wasm)..."
moon build --target wasm-gc --release wasm_sdk

SRC_WASM="$ROOT_DIR/_build/wasm-gc/release/build/websprit/lunacast/wasm_sdk/wasm_sdk.wasm"
DST_WASM="$ROOT_DIR/web/lunacast_wasm.wasm"

if [[ ! -f "$SRC_WASM" ]]; then
  echo "ERROR: expected Wasm-GC artifact not found at $SRC_WASM" >&2
  exit 1
fi

cp "$SRC_WASM" "$DST_WASM"
moon run --target native --deny-warn scripts/stage_sdk.mbtx
SIZE_BYTES=$(wc -c < "$DST_WASM" | tr -d ' ')
echo "Built $DST_WASM (${SIZE_BYTES} bytes)"
