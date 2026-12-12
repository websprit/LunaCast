#!/bin/sh
# Debian 12, Rust 1.91, git, cmake, g++, make, perl, clang and libclang.
# The locked dependency graph includes the statically linked BoringSSL source.
set -eu
mkdir -p "${1:?usage: build.sh OUT [CACHE]}" "${2:-$1/cache}"
out=$(cd "$1" && pwd)
target=$(cd "${2:-$1/cache}" && pwd)
cd "$(dirname "$0")"
cargo build --locked --release --target-dir "$target"
install -m 755 "$target/release/liblc_quiche.so" "$out/liblc_quiche.so"
strip --strip-unneeded "$out/liblc_quiche.so"
