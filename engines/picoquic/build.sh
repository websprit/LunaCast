#!/bin/sh
# Linux with git, cmake, pkg-config, build-essential, libssl-dev and ca-certificates.
# The resulting plugin only needs libc and system libcrypto on Debian 12.
set -eu
mkdir -p "${1:?usage: build.sh OUT [CACHE]}" "${2:-$1/cache}"
out=$(cd "$1" && pwd)
src=$(cd "${2:-$1/cache}" && pwd)
here=$(cd "$(dirname "$0")" && pwd)

checkout() {
    dir=$src/$1
    if [ ! -e "$dir/.git" ]; then
        git init -q "$dir"
    fi
    if ! git -C "$dir" cat-file -e "$3^{commit}" 2>/dev/null; then
        git -C "$dir" fetch --depth 1 "https://github.com/$2.git" "$3"
    fi
    if [ "$(git -C "$dir" rev-parse --verify -q HEAD || true)" != "$3" ]; then
        git -C "$dir" checkout -q --detach "$3"
    fi
    git -C "$dir" diff --quiet --ignore-submodules "$3" -- || {
        echo "unexpected local changes in $dir" >&2
        exit 1
    }
}

# picoquic pins this picotls revision in its CMakeLists.txt.
checkout picoquic private-octopus/picoquic d99fc5237a649cef9a356fac1cf7db36ed3464c2
checkout picotls h2o/picotls e446233b4100ebcdec60901c05bfb7f4cd369c5d
checkout picotls/deps/picotest h2o/picotest a99858e0c33b97b24cd09ceae729f2be33ec01e1
# Patch an export, never the verified checkout. Keep this build tree separate
# from any existing CMake cache configured with the pristine source directory.
work="$src/luna-pico"
mkdir -p "$work"
git -C "$src/picoquic" archive HEAD | tar -x -C "$work"
(cd "$work" && git --git-dir="$src/picoquic/.git" --work-tree="$work" \
    apply --no-index --unidiff-zero "$here/bbr-media.patch")
cp "$here/bbr_media.h" "$work/picoquic/"
# CMake queries the upstream revision when generating package metadata.
GIT_DIR="$src/picoquic/.git" cmake -S "$work" -B "$src/luna-build" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
  -DPICOQUIC_FETCH_PTLS=ON -DFETCHCONTENT_SOURCE_DIR_PICOTLS="$src/picotls" \
  -Dpicoquic_BUILD_TESTS=OFF -DBUILD_DEMO=OFF -DBUILD_PQBENCH=OFF \
  -DBUILD_HTTP=OFF -DBUILD_LOGREADER=OFF -DBUILD_PICO_SIM=OFF -DBUILD_LOGLIB=OFF
cmake --build "$src/luna-build" --target picoquic-core -j "${JOBS:-3}"

ptls="$src/luna-build/_deps/picotls-build"
cc -std=gnu11 -O3 -Wall -Wextra -Werror -fPIC -shared -Wl,--exclude-libs,ALL -Wl,-z,defs \
  -I"$src/picoquic/picoquic" -I"$src/picotls/include" "$here/plugin.c" \
  -Wl,--start-group "$src/luna-build/libpicoquic-core.a" "$ptls/libpicotls-core.a" \
  "$ptls/libpicotls-openssl.a" "$ptls/libpicotls-minicrypto.a" -Wl,--end-group \
  -lssl -lcrypto -lpthread -lm -o "$out/liblc_picoquic.new"
mv "$out/liblc_picoquic.new" "$out/liblc_picoquic.so"
ldd "$out/liblc_picoquic.so"
cp "$src/picoquic/LICENSE" "$out/LICENSE.picoquic"
sed -n '1,/^ \*\//p' "$src/picotls/include/picotls.h" > "$out/LICENSE.picotls"
