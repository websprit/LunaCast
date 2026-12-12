# Choosing a QUIC engine

English | [简体中文](./quic-engines.zh-CN.md)

The public LunaCast server selects its QUIC implementation at startup. All four engines serve native `moqt-23` and HTTP/3 WebTransport. They share the MoonBit protocol, relay, SFU and authentication code. See [measurements and limitations](./performance.md#quic-engines).

| `--quic-engine` | Version used | Default CC | `--quic-cc=bbr` | `--quic-cc=newreno` |
| --- | --- | --- | --- | --- |
| `moonquic` | websprit fork `46d343e` | NewReno | Fork BBR | Yes |
| `msquic` | Microsoft 2.5.14 | Cubic | Preview BBR | Rejected |
| `quiche` | Cloudflare 0.30.1 | Cubic | BBRv2 gcongestion | Reno |
| `picoquic` | private-octopus `d99fc523` | NewReno | picoquic BBR | Yes |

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
- From the host, build the release server, UDP proxy and web SDK. Run `python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE --image lunacast:validation-all --quic-engine=quiche --quic-cc=bbr --profile=loss5_rtt60_reord2 --sample-seconds=10 --require-output` for each engine with Google Chrome and the local OrbStack context.
