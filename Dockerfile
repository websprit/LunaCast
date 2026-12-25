# Multi-stage production Dockerfile for LunaCast SFU & MOQT Relay (non-root UID 10001).
FROM debian:bookworm-slim AS toolchain

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl gcc git libc6-dev libssl-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash
ENV PATH="/root/.moon/bin:${PATH}"

WORKDIR /src
COPY moon.mod moon.work ./
COPY examples/consumer/moon.mod ./examples/consumer/
COPY vendor/moonquic/moon.mod ./vendor/moonquic/
RUN moon update

FROM toolchain AS source
COPY . .

FROM source AS builder
RUN moon build --target native --release cmd/lunacast

FROM source AS recorder-builder
RUN moon build --target native --release cmd/lunacast-recorder

FROM source AS ingest-builder
RUN moon build --target native --release cmd/lunacast-rtmp-ingest

# Opt-in test image for an isolated local Kubernetes namespace. The final
# production image below still contains only the server and its runtime.
FROM toolchain AS validation-smoke
RUN apt-get update && apt-get install -y --no-install-recommends \
    make perl procps python3 redis-server time \
    && rm -rf /var/lib/apt/lists/*
COPY --from=node:24-bookworm-slim /usr/local/bin/node /usr/local/bin/node
COPY --from=node:24-bookworm-slim /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm
COPY . .
RUN python3 scripts/check_protocol_matrix.py \
    && python3 scripts/check_deploy_manifests.py \
    && ./scripts/build_web_wasm.sh \
    && node --test sdk/ts/test/package.test.mjs

FROM validation-smoke AS validation
RUN moon build --release --target native -j 6 \
    cmd/lunacast cmd/lunacast-cli cmd/lunacast-recorder cmd/lunacast-rtmp-ingest \
    bench/wt_echo bench/lunacast_bench bench/udp_netem_proxy bench/phase4_relay_bench \
    && for bin in _build/native/release/build/websprit/lunacast/*/*/*.exe; do \
         ln -s "/src/$bin" "/usr/local/bin/$(basename "$bin" .exe)"; \
       done \
    && test -x /usr/local/bin/lunacast && test -x /usr/local/bin/lunacast_bench

FROM debian:bookworm-slim AS runtime-base

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 10001 lunacast \
    && useradd -u 10001 -g 10001 -M -s /usr/sbin/nologin lunacast

COPY LICENSE NOTICE /usr/share/doc/lunacast/
USER 10001:10001

FROM runtime-base AS recorder
COPY --chmod=0755 --from=recorder-builder /src/_build/native/release/build/websprit/lunacast/cmd/lunacast-recorder/lunacast-recorder.exe /usr/local/bin/lunacast-recorder
ENTRYPOINT ["/usr/local/bin/lunacast-recorder"]

FROM runtime-base AS rtmp-ingest
COPY --chmod=0755 --from=ingest-builder /src/_build/native/release/build/websprit/lunacast/cmd/lunacast-rtmp-ingest/lunacast-rtmp-ingest.exe /usr/local/bin/lunacast-rtmp-ingest
EXPOSE 1935/tcp
ENTRYPOINT ["/usr/local/bin/lunacast-rtmp-ingest"]

FROM runtime-base AS runtime
COPY --chmod=0755 --from=builder /src/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe /usr/local/bin/lunacast
EXPOSE 4433/udp
ENTRYPOINT ["/usr/local/bin/lunacast"]
