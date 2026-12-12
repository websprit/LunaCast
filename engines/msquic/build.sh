#!/bin/sh
# Debian 12 (arm64 or amd64), gcc, libc6-dev, curl, ca-certificates.
# Runtime requires libcrypto.so.3. The other libraries are private to this plugin.
set -eu
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "${1:?usage: build.sh OUT [CACHE]}" "${2:-$scratch/cache}"
out=$(cd "$1" && pwd)
cache=$(cd "${2:-$scratch/cache}" && pwd)
cd "$(dirname "$0")"
src=$PWD
cd "$cache"
arch=$(dpkg --print-architecture)
case "$arch" in arm64|amd64) ;; *) echo "unsupported MsQuic build architecture $arch" >&2; exit 1 ;; esac
fetch() {
    if [ ! -f "$1" ]; then
        curl --retry 4 --retry-all-errors --max-time 90 -fsSL "$2" -o "$1.part"
        mv "$1.part" "$1"
    fi
    awk -v name="$1" '$2 == name' "$src/sha256sums" | sha256sum -c -
}
ms=libmsquic_2.5.14_${arch}.deb
numa=libnuma1_2.0.16-1_${arch}.deb
fetch "$ms" "https://packages.microsoft.com/debian/12/prod/pool/main/libm/libmsquic/$ms"
fetch "$numa" "https://deb.debian.org/debian/pool/main/n/numactl/$numa"
url=https://raw.githubusercontent.com/microsoft/msquic/v2.5.14
for header in msquic.h msquic_posix.h quic_sal_stub.h; do
    fetch "$header" "$url/src/inc/$header"
done
fetch msquic-LICENSE "$url/LICENSE"
deb="$scratch/deb"
dpkg-deb -x "$ms" "$deb"
dpkg-deb -x "$numa" "$deb"
cp -L "$deb"/usr/lib/*/libmsquic.so.2 "$deb"/usr/lib/*/libnuma.so.1 msquic-LICENSE "$out/"
cp "$deb/usr/share/doc/libnuma1/copyright" "$out/numa-copyright"
# RPATH also covers libmsquic's transitive dependency on libnuma.
# NODELETE keeps OpenSSL's process-exit callbacks mapped after dlclose.
# MsQuic handles and registrations are still released on every destroy.
"${CC:-cc}" -O3 -std=c11 -Wall -Wextra -Werror -fPIC -shared -pthread -I. \
    "$src/msquic.c" -o "$out/liblc_msquic.so" -L"$out" -l:libmsquic.so.2 \
    -Wl,-z,defs,-z,nodelete,--disable-new-dtags,-rpath,'$ORIGIN'
