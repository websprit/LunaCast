#!/usr/bin/env bash
# Build pure synchronous C ABI library `liblunacast_core` (`ffi/`) as both static archive (`.a`)
# and shared library (`.dylib` / `.so`), then compile and run `ffi/c_smoke_test.c`.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== Building LunaCast Pure Synchronous C ABI Core (ffi -> liblunacast_core) ==="
moon build --target native --release ffi

OUT_DIR="$ROOT_DIR/_build/ffi"
mkdir -p "$OUT_DIR/include"
cp "$ROOT_DIR/ffi/include/lunacast.h" "$OUT_DIR/include/lunacast.h"

RAW_ARCHIVE="$ROOT_DIR/_build/native/release/build/ffi/ffi.a"
MOON_HOME_DIR="${MOON_HOME:-$HOME/.moon}"
MOON_BT_ARCHIVE="$MOON_HOME_DIR/lib/libbacktrace.a"

cp "$RAW_ARCHIVE" "$OUT_DIR/liblunacast_core.a"

CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
EXTRA_LIBS=("-lm" "-lpthread")
if [ -f "$MOON_BT_ARCHIVE" ]; then
  EXTRA_LIBS+=("$MOON_BT_ARCHIVE")
fi

if [ "$UNAME_S" = "Darwin" ]; then
  SHARED_LIB="$OUT_DIR/liblunacast_core.dylib"
  "$CC_BIN" -dynamiclib -O2 \
    -Wl,-force_load,"$RAW_ARCHIVE" \
    "${EXTRA_LIBS[@]}" \
    -o "$SHARED_LIB"
else
  SHARED_LIB="$OUT_DIR/liblunacast_core.so"
  "$CC_BIN" -shared -fPIC -O2 \
    -Wl,--whole-archive "$RAW_ARCHIVE" -Wl,--no-whole-archive \
    "${EXTRA_LIBS[@]}" \
    -o "$SHARED_LIB"
fi

echo "Built static archive: $OUT_DIR/liblunacast_core.a"
echo "Built shared library: $SHARED_LIB"

SMOKE_BIN="$OUT_DIR/c_smoke_test"
"$CC_BIN" -O2 -Wall -Wextra -Werror \
  -I"$ROOT_DIR/ffi" \
  "$ROOT_DIR/ffi/c_smoke_test.c" \
  "$SHARED_LIB" \
  -Wl,-rpath,"$OUT_DIR" \
  -o "$SMOKE_BIN"

"$SMOKE_BIN"
