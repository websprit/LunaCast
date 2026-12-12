# Multi-stage production Dockerfile for LunaCast SFU & MOQT Relay (non-root UID 10001).
FROM debian:bookworm-slim AS toolchain

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl gcc git libc6-dev libssl-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash
ENV PATH="/root/.moon/bin:${PATH}"

WORKDIR /src
COPY moon.mod moon.work ./
COPY vendor/moonquic/moon.mod ./vendor/moonquic/
RUN moon update

FROM toolchain AS builder
COPY . .
RUN moon build --target native --release cmd/lunacast

# Opt-in test image for an isolated local Kubernetes namespace. The final
# production image below still contains only the server and its runtime.
FROM toolchain AS validation
RUN apt-get update && apt-get install -y --no-install-recommends \
    make perl procps python3 redis-server time \
    && rm -rf /var/lib/apt/lists/*
COPY --from=node:24-bookworm-slim /usr/local/bin/node /usr/local/bin/node
COPY . .
RUN moon build --release --target native -j 6 \
    cmd/lunacast cmd/lunacast-cli cmd/lunacast-recorder cmd/lunacast-rtmp-ingest \
    bench/wt_echo bench/lunacast_bench bench/udp_netem_proxy bench/phase4_relay_bench \
    && for bin in _build/native/release/build/websprit/lunacast/*/*/*.exe; do \
         ln -s "/src/$bin" "/usr/local/bin/$(basename "$bin" .exe)"; \
       done \
    && test -x /usr/local/bin/lunacast && test -x /usr/local/bin/lunacast_bench

FROM debian:bookworm-slim AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 10001 lunacast \
    && useradd -u 10001 -g 10001 -M -s /usr/sbin/nologin lunacast

COPY --from=builder /src/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe /usr/local/bin/lunacast
RUN chmod 0755 /usr/local/bin/lunacast

USER 10001:10001
EXPOSE 4433/udp 4434/udp 8443/tcp
ENTRYPOINT ["/usr/local/bin/lunacast"]
