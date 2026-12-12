#!/bin/sh
# After build.sh, run with the same output and source cache directories.
set -eu
out=$(cd "${1:?usage: test.sh OUT [CACHE]}" && pwd)
src=$(cd "${2:-$1/cache}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
for name in a b; do
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
        -subj /CN=localhost -addext subjectAltName=DNS:localhost \
        -keyout "$name.key" -out "$name.pem"
done
ptls="$src/luna-build/_deps/picotls-build"
for suite in pump_test test; do
    cc -O2 -Wall -Wextra -Werror -I"$src/picoquic/picoquic" -I"$src/picotls/include" "$here/$suite.c" \
        "$out/liblc_picoquic.so" -Wl,--start-group "$src/luna-build/libpicoquic-core.a" \
        "$ptls/libpicotls-core.a" "$ptls/libpicotls-openssl.a" "$ptls/libpicotls-minicrypto.a" \
        -Wl,--end-group -lssl -lcrypto -lpthread -lm -o "$suite"
    "./$suite"
done
