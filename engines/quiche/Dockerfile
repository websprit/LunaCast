# docker build --output type=local,dest=/tmp/lc-engines/quiche engines/quiche
FROM rust:1.91.0-slim-bookworm@sha256:81c97592d519ba7397e8adccb0345fb5a91965c0a44b82af83bd1ef06c36cef5 AS build
RUN sed -i 's|http://deb\.|https://deb.|g' /etc/apt/sources.list.d/debian.sources \
 && apt-get update && apt-get install -y --no-install-recommends \
    git cmake g++ make perl clang libclang-dev ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Cargo.toml Cargo.lock build.sh ./
COPY src ./src
RUN ./build.sh /out /target

FROM scratch
COPY --from=build /out/liblc_quiche.so /
