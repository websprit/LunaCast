# Build from the repository root, on top of a matching LunaCast Linux image.
# Supply BASE=lunacast:local for deployments or a validation image for tests.
ARG BASE=lunacast:local
# With --target prebuilt, use the directory containing the three installed
# plugin directories as build context. No compiler or network is required.
FROM ${BASE} AS prebuilt
COPY msquic/ /usr/local/lib/lunacast/msquic/
COPY quiche/ /usr/local/lib/lunacast/quiche/
COPY picoquic/ /usr/local/lib/lunacast/picoquic/

FROM rust:1.91.0-slim-bookworm@sha256:81c97592d519ba7397e8adccb0345fb5a91965c0a44b82af83bd1ef06c36cef5 AS toolchain
RUN sed -i 's|http://deb\.|https://deb.|g' /etc/apt/sources.list.d/debian.sources \
 && apt-get update && apt-get install -y --no-install-recommends \
    git cmake g++ make perl clang libclang-dev libssl-dev curl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src/engines
COPY engines/lc_quic.h ./

FROM toolchain AS msquic
COPY engines/msquic ./msquic
RUN ./msquic/build.sh /out /tmp/msquic

FROM toolchain AS picoquic
RUN apt-get update && apt-get install -y --no-install-recommends pkg-config \
 && rm -rf /var/lib/apt/lists/*
COPY engines/picoquic ./picoquic
RUN ./picoquic/build.sh /out /tmp/picoquic

FROM toolchain AS quiche
COPY engines/quiche ./quiche
RUN ./quiche/build.sh /out /tmp/quiche

FROM ${BASE}
COPY --from=msquic /out/ /usr/local/lib/lunacast/msquic/
COPY --from=picoquic /out/ /usr/local/lib/lunacast/picoquic/
COPY --from=quiche /out/ /usr/local/lib/lunacast/quiche/
