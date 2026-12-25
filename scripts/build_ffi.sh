#!/usr/bin/env bash
# Build pure synchronous C ABI library `liblunacast_core` (`ffi/`) as both static archive (`.a`)
# and position-independent shared library (`.dylib` / `.so`), then compile and run
# `ffi/c_smoke_test.c` against both shared and static artifacts.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "=== Building LunaCast Pure Synchronous C ABI Core (ffi -> liblunacast_core) ==="
moon build --target native --release ffi

OUT_DIR="$ROOT_DIR/_build/ffi"
mkdir -p "$OUT_DIR/include"
cp "$ROOT_DIR/ffi/include/lunacast.h" "$OUT_DIR/include/lunacast.h"

RAW_ARCHIVE="$ROOT_DIR/_build/native/release/build/websprit/lunacast/ffi/ffi.a"
FFI_GEN_C="$ROOT_DIR/_build/native/release/build/websprit/lunacast/ffi/ffi.c"
MOON_HOME_DIR="${MOON_TOOLCHAIN_ROOT:-${MOON_HOME:-$HOME/.moon}}"

cp "$RAW_ARCHIVE" "$OUT_DIR/liblunacast_core.a"

# Build the shared library directly from generated `ffi.c`, `ffi/c_bridge.c`, and the minimal
# synchronous MoonBit runtime C units with explicit `-fPIC` (required on Linux x86_64 where
# `ffi.a` bundles unreferenced non-PIC `runtime-*.o` objects such as `runtime-backtrace.o`).
CC_BIN="${CC:-cc}"
UNAME_S="$(uname -s)"
RUNTIME_SRCS=(
  "$MOON_HOME_DIR/lib/runtime/runtime.c"
  "$MOON_HOME_DIR/lib/runtime/env.c"
  "$MOON_HOME_DIR/lib/runtime/utf.c"
  "$MOON_HOME_DIR/lib/runtime/backtrace.c"
)
RUNTIME_OBJS=(
  "$MOON_HOME_DIR/lib/libmoonbitrun.o"
)
for opt_obj in "$MOON_HOME_DIR/lib/moonbit_simdutf.o" "$MOON_HOME_DIR/lib/simdutf.o"; do
  if [ -f "$opt_obj" ]; then
    RUNTIME_OBJS+=("$opt_obj")
  fi
done
EXTRA_LIBS=("-lm" "-lpthread")

if [ "$UNAME_S" = "Darwin" ]; then
  SHARED_LIB="$OUT_DIR/liblunacast_core.dylib"
  SHARED_FLAG="-dynamiclib"
else
  SHARED_LIB="$OUT_DIR/liblunacast_core.so"
  SHARED_FLAG="-shared"
fi

"$CC_BIN" "$SHARED_FLAG" -fPIC -O2 \
  -I"$MOON_HOME_DIR/include" \
  -I"$ROOT_DIR/ffi" \
  "$FFI_GEN_C" \
  "$ROOT_DIR/ffi/c_bridge.c" \
  "${RUNTIME_SRCS[@]}" \
  "${RUNTIME_OBJS[@]}" \
  "${EXTRA_LIBS[@]}" \
  -o "$SHARED_LIB"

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

SMOKE_STATIC_BIN="$OUT_DIR/c_smoke_test_static"
"$CC_BIN" -O2 -Wall -Wextra -Werror \
  -I"$ROOT_DIR/ffi" \
  "$ROOT_DIR/ffi/c_smoke_test.c" \
  "$OUT_DIR/liblunacast_core.a" \
  "${EXTRA_LIBS[@]}" \
  -o "$SMOKE_STATIC_BIN"
"$SMOKE_STATIC_BIN"
