# Choosing a QUIC engine

English | [简体中文](./quic-engines.zh-CN.md)

The public LunaCast server selects its QUIC implementation at startup. All four engines serve native `moqt-23` and HTTP/3 WebTransport. They share the MoonBit protocol, relay, SFU and authentication code. See [measurements and limitations](./performance.md#quic-engines).

| `--quic-engine` | Version used | Default CC | `--quic-cc=bbr` | `--quic-cc=newreno` |
| --- | --- | --- | --- | --- |
| `moonquic` | websprit fork `25bed89` | NewReno | Fork BBR | Yes |
| `msquic` | Microsoft 2.5.14 | Cubic | Preview BBR | Rejected |
| `quiche` | Cloudflare 0.30.1 | Cubic | BBRv2 gcongestion | Reno |
| `picoquic` | private-octopus `d99fc523` + [media patch](../engines/picoquic/bbr-media.patch) | NewReno | BBR1L | Yes |

### MoonQUIC single-worker acceleration

[The MoonQUIC fork](https://github.com/websprit/moonquic/pull/1) tracks unacknowledged bytes and queued work per stream to skip idle polling. On Linux the driver submits up to 16 UDP packets already released by the pacer. It flushes partial batches immediately and retries only the unsent suffix. Proxy returns and platforms without batch support retain individual sends.

With OpenSSL 3 development headers at build time and `libcrypto.so.3` available at runtime, the Linux server uses EVP for negotiated 1-RTT ChaCha20-Poly1305 and header protection by default. The server probes EVP when creating the QUIC endpoint, so idle RSS includes the process-wide cost of loading the provider. Each direction and key phase has its own contexts. TLS negotiation, key derivation, congestion control and SFrame are unchanged. Missing support or setting `LUNACAST_DISABLE_NATIVE_CRYPTO=1` before startup selects the MoonBit implementation. Authentication failures discard the packet.

In a two-way call Chrome may send only acknowledgements for incoming media after losing uplink packets. When a gap occurs within the last 32 packet numbers, MoonQUIC can report fresh receive ranges on an existing packet carrying a single STREAM or DATAGRAM frame. Each eligible new high is reported at most once, within the packet size and acknowledgement delay limits. This adds no standalone packets and leaves ordinary ACK scheduling unchanged.

On direct Linux sockets with batch sends, MoonQUIC BBR polls up to two ready packets per established connection per turn. Each packet still checks pacing and congestion credit. Handshakes use bounded probes for missing fragments and repeated requests. See [handshake and fan-out results](./benchmarks/quic-tail-20261212.md).

LunaCast checks the installed `websprit/moonquic@0.4.2` against [`25bed89`](https://github.com/websprit/moonquic/commit/25bed8945a4baa94a6314d241f4386e7fd02caf6). A reset reports the sent offset as its final size. A standalone FIN stays pending until acknowledged or cancelled. [Media recovery experiments](./media-recovery.md) can enable stream scheduling and packet construction tracing. The other engines retain their own schedulers.

For sustained FETCH traffic, the server opens bidirectional streams against the peer’s initial credit and later `MAX_STREAMS` updates. Browser replies on these streams do not consume the budget for streams opened by the browser. Under [RFC 9000 §3.2](https://www.rfc-editor.org/rfc/rfc9000.html#section-3.2), `STOP_SENDING` or `MAX_STREAM_DATA` can arrive first on a peer-initiated bidirectional stream within credit. Cancelling a reply before it starts resets the send side and leaves the delayed request readable. Update the server and browser SDK together.

### BBR recovery and pacing

MoonQUIC BBR accounts for elapsed pacing credit before changing rates. When a short retransmission is known to be next, the sender and its wakeup timer use the same payload reservation with a 64-byte floor. New data, probes and unresolved priority ties keep their existing rules.

A lost STREAM retry still needs a later ACK for time-based detection. It uses the base time threshold (normally 9/8 of the larger of latest and smoothed RTT) while first transmissions retain the learned reordering margin. The packet threshold stays adaptive. At most 128 outstanding retries receive this treatment per flight.

Only ten consecutive loaded, lossy ProbeBW samples below 75% of the peak can reduce a stale bandwidth estimate. The reduction is capped at one eighth per step, with room to probe 25% above the best recent rate. Idle periods, path changes and prolonged RTT break the sequence.

Rebuild the optional plugins and server together to use these settings. Engine defaults are unchanged. We use MoonQUIC BBR as the reference under loss and MsQuic BBR as the high-concurrency reference.

- **quiche** enables relaxed loss detection after a confirmed spurious loss. BBRv2 waits five rounds instead of three before declaring a bandwidth plateau in startup. The initial window, pacing gains and loss exit stay unchanged. The configuration uses the pinned crate's `internal` feature, so rerun the reordering test when upgrading.
- **picoquic** maps explicit BBR to BBR1L. The build patches an export of the pinned source. Pacing credit targets 8 ms within MTU and 64 KiB bounds. Confirmed reordering can raise the 1-RTT loss threshold from 3 to at most 32 packets. Time-based detection remains active. The loss filter smooths over 32 packets and retains the 20% threshold and repeated-timeout response. The UDP adapter does not signal ECN.
- Public picoquic BBR peers and public MoonQUIC BBR peers with both `--server-mode=relay` and `--high-throughput` get a 32 KiB stream write watermark, allowing a 25,000-byte frame to finish before the first ACK. Other peers keep the configured watermark (20 KiB by default). Queue budgets and deadlines are unchanged. The picoquic pump also checks other due connections after an empty wakeup and retries a locally blocked UDP datagram once on the next poll.

## Build and select

A normal build retains the built-in MoonQUIC listener. Build the optional image from the repository root on Linux with Docker BuildKit. The validation target includes the tools for the comparison. Use the runtime target as the base for deployment.

```sh
git submodule update --init --recursive
docker build --target validation -t lunacast:validation .
docker build -f engines/Dockerfile --build-arg BASE=lunacast:validation -t lunacast:validation-all .
docker build --target runtime -t lunacast:local .
docker build -f engines/Dockerfile -t lunacast:all .
```

Alternatively, build the plugins individually on Debian 12 for the target CPU. Install GCC, G++, make, git, cmake, pkg-config, curl, ca-certificates, libssl-dev, Perl, Clang, libclang-dev and Rust 1.91. The second directory is a disposable source/build cache. Keep this directory outside the runtime image. With prebuilt directories the final packaging step works offline.

```sh
out="$(mktemp -d)"
cache="$(mktemp -d)"
engines/msquic/build.sh "$out/msquic" "$cache/msquic"
engines/quiche/build.sh "$out/quiche" "$cache/quiche"
engines/picoquic/build.sh "$out/picoquic" "$cache/picoquic"
engines/picoquic/test.sh "$out/picoquic" "$cache/picoquic"
docker build --target prebuilt -f engines/Dockerfile --build-arg BASE=lunacast:local -t lunacast:all "$out"
```

Use the usual server credentials and add `--workers=1 --dispatch=pure --quic-engine=quiche --quic-cc=bbr` to the server arguments. Omit `--quic-cc` for the engine default. Restart and verify `quic_engine=quiche quic_cc=bbr` in `LUNACAST_READY`. A missing library, ABI mismatch or unsupported combination prevents readiness. The plugins are loaded from `/usr/local/lib/lunacast/<name>/liblc_<name>.so`. For development, set `LUNACAST_QUIC_PLUGIN_DIR` to the absolute path of a trusted plugin root. Anyone who can modify that directory can execute code as the server user.

Helm exposes `server.quicEngine`, `server.quicCC`, `server.workers` and `server.dispatch`. With the plain manifests change `LUNACAST_QUIC_ENGINE`, `LUNACAST_WORKERS` and `LUNACAST_DISPATCH` in the ConfigMap, update the image and roll the Pods. Use one direct listener per Pod with an external engine. Multi-worker CID routing, proxy return envelopes, eBPF, the mTLS mesh and native clients still use MoonQUIC. The separate WSS transport is unchanged. Switch back by selecting `moonquic` and restarting.

## Implementation and checks

- [ABI v1](../engines/lc_quic.h) serializes poll and send. MsQuic uses one worker per registration and a bounded handoff queue. quiche and picoquic drive nonblocking UDP from the host loop. Credentials for the public listener are shared with the certificate pinning path. Linux uses anonymous in-memory files and requires access to `/proc/self/fd`.
- The adapters use different flow-control windows, ACK policies and pacing implementations. MsQuic uses send completion with buffering disabled, picoquic reads send queues and ACK ranges, and quiche reports bytes waiting to enter the library. A zero queue reading alone cannot confirm delivery. The high-throughput MoonQUIC preset does not override plugin transport parameters.
- Test the adapter with `LUNACAST_TEST_QUIC_PLUGINS=1 moon test --target native driver/engine_test.mbt` in the validation image. On Linux run `cc -I ~/.moon/include engines/bridge_test.c ~/.moon/lib/runtime/runtime.c -ldl -lm -o /tmp/lc-bridge-test && /tmp/lc-bridge-test` to exercise overflow isolation. The Rust adapter also supports `cargo test --release --locked --manifest-path engines/quiche/Cargo.toml`.
- Run `moon run scripts/compare_quic_engines.mbtx -- /tmp/new-results` from the validation image in an isolated Pod. Choose a new output directory. The runner keeps all 72 per-cell JSON files and exits unsuccessfully if any cell misses full delivery. To isolate one cell, set `NETEM_ENGINE`, `NETEM_SERVER_CC` and the client `NETEM_CC` separately for `scripts/bench_netem_matrix.sh`.
- Append `--loss` after the output directory for [36 sustained loss trials](./benchmarks/quic-fanout-20261212.md) with BBR, SFrame and 500 frames. The independent client counts scheduled delays of at least one second even for partial delivery. Select the matching Chrome profile and pass `--netem-seed` to repeat a particular seed.
- From the host, build the release server, UDP proxy and web SDK. Run `python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE --image lunacast:validation-all --quic-engine=quiche --quic-cc=bbr --profile=loss5_rtt60_reord2 --sample-seconds=10 --require-output` for each engine with Google Chrome and the local OrbStack context.
