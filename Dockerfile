# Multi-stage production Dockerfile for LunaCast SFU & MOQT Relay (non-root UID 10001).
FROM debian:bookworm-slim AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl gcc git libc6-dev libssl-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash
ENV PATH="/root/.moon/bin:${PATH}"

WORKDIR /src
COPY moon.mod ./
RUN moon update
COPY . .
RUN moon build --target native --release cmd/lunacast

FROM debian:bookworm-slim AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 10001 lunacast \
    && useradd -u 10001 -g 10001 -M -s /usr/sbin/nologin lunacast

COPY --from=builder /src/_build/native/release/build/cmd/lunacast/lunacast.exe /usr/local/bin/lunacast
RUN chmod 0755 /usr/local/bin/lunacast

USER 10001:10001
EXPOSE 4433/udp 4434/udp 8443/tcp
ENTRYPOINT ["/usr/local/bin/lunacast"]
