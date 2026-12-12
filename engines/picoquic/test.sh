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
ptls="$src/build/_deps/picotls-build"
cc -O2 -Wall -Wextra -Werror -I"$src/picoquic/picoquic" "$here/test.c" \
    "$out/liblc_picoquic.so" -Wl,--start-group "$src/build/libpicoquic-core.a" \
    "$ptls/libpicotls-core.a" "$ptls/libpicotls-openssl.a" "$ptls/libpicotls-minicrypto.a" \
    -Wl,--end-group -lcrypto -lpthread -lm -o test
./test
