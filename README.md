# LunaCast

English | [简体中文](./README.zh-CN.md)

**LunaCast** is a pure [MoonBit](https://www.moonbitlang.com/) **MoQ (Media over QUIC) Relay & SFU** engineered around a strict **Sans-I/O** core, targeting sub-second real-time media & data distribution — from multi-party conferencing and ultra-low-latency live streaming to cloud gaming, robotics teleoperation, and multimodal AI agents — across Native multi-process clusters and WebAssembly (`wasm-gc`) browser clients.

> **Project Status: `v0.2.0` — Phases 0–7 & Evolution Stages 1–8 Complete**
>
> All **30 packages** (11 cross-target Sans-I/O packages + 19 Native runtime, SDK, archive, RTMP, cluster & benchmark packages), cross-stack interop against `meetecho/imquic` and headless Google Chrome, MOQT `draft-23` Range Filters (`0x25–0x29`), live SFU controllers + single-track SVC (`LID+TID`), **RFC 9605 (`SFrame`) + RFC 10079 + `moq-secure-objects` + LOC `0x0A`** E2EE with `e2ee-ctrl` automatic PCS epoch coordination, pure sync C ABI (`ffi/`), Python `asyncio` & `@lunacast/client` TS SDKs (Barge-In `RESET_STREAM`), compliance recorder & CMAF/S3/DVR (`cmd/lunacast-recorder`), zero-transcode OBS RTMP/RTMPS ingest (`cmd/lunacast-rtmp-ingest` + `web/watch.html`), 3-tier `Edge->Mid->Origin` tree cascading, zero-import `wasm-gc` browser SDK (`web/lunacast_wasm.wasm`), and statically verified Helm / Grafana / Prometheus / Kubernetes / systemd manifests are implemented and verified.

---

## Why LunaCast?

- **Built for MoQ, Free of Legacy WebRTC Baggage**: Traditional WebRTC SFUs carry five layers of historical complexity (`SDP + ICE + DTLS + SRTP + SCTP`). LunaCast unifies real-time media pub/sub directly over **QUIC**, **WebTransport over HTTP/3** (`draft-ietf-webtrans-http3-17`), and **WebSocket `QMUX-v1`** fallback using IETF **MOQT `draft-23` + LOC `draft-05` + MSF `draft-02`**.
- **One Core, Dual Targets (Native + Wasm-GC)**: Wire codecs, session state machines, LOC fast metadata scanners, MSF catalog aggregators, and SFU schedulers are 100% Sans-I/O MoonBit. The exact same protocol core powers both the **native multi-worker server** and a **~276 KiB zero-host-import `wasm-gc` browser SDK** (`web/lunacast_wasm.wasm`).
- **Zero-Allocation Hot Path & Bounded Memory**: Media forwarding uses `#valtype` descriptors, `SlotMap` $O(1)$ array indexing, and read-only `BytesView` slice pass-through (**0 steady-state `moonbit_malloc` calls** on Subgroup forwarding, **P50 `52.3 us` / P99 `116.6 us`** 1-to-100 fan-out latency, **`~59.8 KiB / live QUIC conn`**).
- **E2EE-Ready Conferencing Intelligence + Standard RFC 9605 (`SFrame`) E2EE**: Extracts RFC 6464 audio levels and RFC 9626 video frame markings from `LOC` public/immutable properties (`0x0B`) without decrypting media payloads — driving dominant-speaker boosts, MOQT `REQUEST_UPDATE` Dynacast, and isolated `altGroup` Simulcast cutovers (`encryptionScheme: "sframe"`) while media frames are protected end-to-end via **IETF RFC 9605 (`SFrame`) + RFC 10079** (`sframe/` Sans-I/O core & `web/e2ee_crypto.js` zero-dependency WebCrypto stack).

---

## Use Cases

| Use Case | Why LunaCast Fits |
| --- | --- |
| **Interactive Video Conferencing & Collaboration** | Built-in multi-party meeting MVP with `altGroup` Simulcast switching, LOC active-speaker boost, Dynacast, `1080p` screen share, and E2EE-compatible zero-decryption routing. |
| **Sub-Second Live Streaming & Co-Hosting** | Sports, live commerce, online classrooms, and interactive broadcasts: 1-to-N zero-copy fan-out, `TrackCache` instant keyframe late-join, and L3 cross-region mTLS cascade under one MoQ protocol. |
| **Cloud Gaming & Remote Desktop (VDI / Workstations)** | Ultra-low relay latency (`P50 52.3 us`), Level-2 congestion `RESET_STREAM` jumps straight to the latest keyframe (no stale frame queuing), and zero-install browser playback via WebTransport + WebCodecs. |
| **Robotics Teleoperation, Drones & V2X** | 8-byte routing CID keeps QUIC sessions alive across 4G/5G/Wi-Fi handovers; multiplexes multiple camera feeds alongside high-priority control commands and telemetry over a single connection. |
| **Real-Time Multimodal AI Agents** | Low-latency duplex Opus audio, video frames, and structured event tracks between clients and cloud AI models; instant barge-in cancellation via `RESET_STREAM` with strict audio priority. |
| **Edge Surveillance & IoT Video Backhaul** | Single binary with tiny memory footprint (`< 60 KiB / live conn`, `~33 MiB` idle 4-worker pod) ideal for edge gateways/ARM hosts; Dynacast pauses idle uplinks and `FETCH` supports short-window replay. |
| **High-Frequency Real-Time Data & Telemetry Pub/Sub** | Native MOQT `NamespaceTrie` and generic binary data tracks power sub-second market/sports telemetry, collaborative whiteboards, and large-scale real-time state sync beyond audio/video. |

---

## Quick Start

Source builds use the [websprit MoonQUIC fork](https://github.com/websprit/moonquic) pinned by the `vendor/moonquic` Git submodule. Clone with `git clone --recurse-submodules https://github.com/websprit/LunaCast.git`. In an existing checkout, run the following after pulling changes, including before a Docker build.

```sh
git submodule update --init --recursive
python3 scripts/check_package_boundaries.py
```

Run MoonBit commands from the repository root so `moon.work` selects the fork. The fork includes the PTO and BBR fixes and keeps NewReno as the default. A dependency on the published module in a different workspace does not inherit this override.

The public listener accepts `--quic-engine=moonquic|msquic|quiche|picoquic`. MoonQUIC remains the built-in default. The other three require the [Linux plugin image](./docs/quic-engines.md), `--workers=1` and `--dispatch=pure`. Check `quic_engine` and `quic_cc` in the ready line after a restart. See the [Kubernetes and Chrome comparison](./docs/performance.md#quic-engines).

MoonQUIC and picoquic default to NewReno. MsQuic and quiche default to Cubic. Select `--quic-cc=bbr` independently for `lunacast`, `lunacast-cli`, `lunacast-recorder` or `lunacast-rtmp-ingest`. The server setting applies to its public listener. Native clients and the internal mTLS mesh use MoonQUIC. Browser uplinks choose their own controller. The `quic_cc` value in `lunacast-cli probe --json` describes the client.

### 1. Run Runnable End-to-End Examples

```sh
# 1) Single-node authenticated SFU + built-in 'lunacast token' JWT minting + MSF Catalog + Mute/Kick
./examples/01_single_node_jwt_room.sh

# 2) 4-Worker single-port multi-process cluster (--workers=4 --dispatch=pure) + L2 cascade + NAT migration
./examples/02_cluster_4workers_cascade.sh

# 3) Live Browser WebTransport + WebCodecs Simulcast Room Demo (Alice 180p+360p, Bob 300kbps, Carol uncapped)
./examples/03_browser_simulcast_demo.sh

# 4) Multi-Party LAN/HTTPS Conference Room (H.264/H.265 + Opus, Screen Share, Active Speaker, Admin Kick/Mute)
./examples/04_browser_meeting_demo.sh

# 5) Real-Time AI Voice Agent (HMAC agent.dispatch, MSF eventtimeline, RESET_STREAM Barge-In)
./examples/05_ai_voice_agent_demo.sh --smoke-check

# 6) OBS RTMP/RTMPS -> MOQT Live Ingest + Compliance Recorder (.moqa/CMAF/DVR --from-ms seek)
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
```

> See [docs/meeting-guide.md](./docs/meeting-guide.md) for the complete video meeting usage, mobile + PC LAN testing, native WSS TLS, Docker, Kubernetes, and `systemd` deployment guide.

### 2. Mint Room JWTs & Launch Manually

Secrets are passed strictly via environment variables or `--*-file` mounts (plaintext secret CLI flags are forbidden):

```sh
moon build --target native --release cmd/lunacast
LUNACAST=./_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe

# Mint an Ed25519 (EdDSA) room JWT so media workers hold ONLY the 32-byte public key (zero signing secret on workers)
export LUNACAST_AUTH_ED25519_SEED_HEX="$(openssl rand -hex 32)"
export LUNACAST_AUTH_JWT_ED25519_PUB="$("$LUNACAST" token --print-ed25519-pub)"
ALICE_JWT="$("$LUNACAST" token --alg=EdDSA --sub=alice --room=demo --sources=camera,microphone --ttl-sec=3600)"
unset LUNACAST_AUTH_ED25519_SEED_HEX

# Start a 4-worker standalone node (use --dispatch=ebpf on Linux CAP_BPF hosts, or --dispatch=pure anywhere)
LUNACAST_CLUSTER_SECRET="$(openssl rand -hex 32)" \
LUNACAST_CERT_SEED="$(openssl rand -hex 32)" \
LUNACAST_ADMIN_TOKEN="$(openssl rand -hex 16)" \
LUNACAST_AUTH_REQUIRED_ROOT="room" \
"$LUNACAST" \
  --role=standalone \
  --dispatch=pure \
  --workers=4 \
  --listen=0.0.0.0:4433 \
  --admin-http=127.0.0.1:8080 \
  --auto-room-catalog=true
```

> **Secure-by-Default Runtime Policy**:
> - **Fail-Closed Auth & Key Isolation**: `lunacast` refuses to start without a valid JWT verification key (`LUNACAST_AUTH_JWT_ED25519_PUB` 32-byte hex or `LUNACAST_AUTH_JWT_SECRET` >= 16 bytes; opt in with `--allow-unauthenticated=true` for local dev only). Multi-worker supervisor passes secrets over a one-shot anonymous `stdin` pipe (`inherit_env=false`, zero secrets in `/proc/<pid>/environ`) and isolates non-0 workers to one-way KDF subkeys.
> - **Transport & Debug HTTP Hardening**: Non-loopback plaintext `--admin-http`, TLS-less non-loopback `--ws-listen`, and non-loopback `http://` etcd or `redis://` endpoints are rejected by default unless `--allow-insecure-transport=true` is explicitly set. `--enable-debug-http` defaults to `false`.

---

## Architecture Overview

See [docs/architecture.md](./docs/architecture.md) for the complete `v0.2.0` engineering blueprint.

![LunaCast v0.2 Panoramic Architecture](./docs/architecture-overview.svg)

```text
+-----------------------------------------------------------------------+
| L5: SFU Conference Layer (ActiveSpeaker / Dynacast / BWE / Simulcast) |
+-----------------------------------------------------------------------+
| L4: MoQ Relay Core (Sans-I/O: SlotMap / TrackCache / PeerPacer / Trie)|
+-----------------------------------------------------------------------+
| L3: MOQT draft-23 + LOC-05 + MSF-02 (Sans-I/O: Native + Wasm-GC Core) |
+-----------------------+-----------------------+-----------------------+
| L2a: Raw QUIC + mTLS  | L2b: WebTransport/H3  | L2c: WebSocket QMUX-v1|
+-----------------------+-----------------------+-----------------------+
| L1: QUIC & TLS 1.3 (moonquic + moontls, ChaCha20 priority, 8B CID)    |
+-----------------------------------------------------------------------+
| L0: Decoupled UDP Driver, 32B Loopback L2 Cascade & Multi-Worker Pool |
+-----------------------------------------------------------------------+
```

### Measured Benchmarks (Apple M4 Pro, `--release`)

| Metric | Measured Result | Gate |
| --- | --- | --- |
| 1-to-100 LOC 4 KiB Fan-Out Latency<br><sub>LOC is the MOQT media framing format; 55.8 Gbps is logical zero-copy slice fan-out across 100 receivers, not NIC wire rate</sub> | **P50 `52.3 us` / P99 `116.6 us`** (`55.8 Gbps` slice fan-out) | `< 1 ms` |
| Steady-State Subgroup Forwarding Heap Allocs<br><sub>Subgroup is a MOQT unidirectional stream unit; zero heap allocations on forwarding avoids GC pauses and tail jitter</sub> | **`0` `moonbit_malloc` calls** (`#valtype` + scratch ring) | `0` |
| Resident Memory per Live Connection<br><sub>Three scopes: Relay routing only (L4) / with MOQT+H3 state machines (Sans-I/O) / full live QUIC+TLS stack</sub> | **`5.87 KiB`** (L4) / **`16.32 KiB`** (Sans-I/O) / **`59.84 KiB`** (Live UDP QUIC) | `< 64 KiB` |
| Single-Core Encrypted UDP Loopback<br><sub>358.2 Mbps is end-to-end single-core UDP+QUIC+WebTransport loopback; 1.12 Gbps is raw ChaCha20 cipher microbenchmark</sub> | **Median `358.2 Mbps` / Max `392.0 Mbps`** (`ChaCha20-Poly1305` `1.12 Gbps`) | `>= 350 Mbps` |
| Zero-Import `wasm-gc` Browser SDK Binary<br><sub>Requires no external JS runtime or bundler; browsers instantiate it directly via the native WebAssembly API</sub> | **`~276 KiB`** (`web/lunacast_wasm.wasm`, includes Timelines & Barge-In) | Zero host imports |

> See [docs/performance.md](./docs/performance.md) for the full benchmark breakdown, 4-worker Kubernetes + 6-Chrome meeting stress results, optimization architecture, and production tuning guide.

---

## Package & Directory Layout

Package boundaries follow a strict four-layer DAG enforced by [`scripts/check_package_boundaries.py`](./scripts/check_package_boundaries.py) (see [`AGENTS.md`](./AGENTS.md)):

| Path | Responsibility | Targets |
| --- | --- | --- |
| `.`, `cid/`, `webtransport_h3/` | Version metadata, 8B two-level routing CID (`SplitMix64`), HTTP/3 WebTransport (`draft-17` + Chrome compat) | Native, Wasm-GC |
| `moqt/{wire,session}/`, `loc/`, `msf/`, `sframe/` | MOQT `draft-23` wire codecs, session & §8.8 Token Alias FSM, LOC `0x0B` fast metadata, MSF `draft-02` catalog + GZIP, IETF `RFC 9605` / `RFC 10079` SFrame E2EE | Native, Wasm-GC |
| `relay/` | Zero-copy `RelayEngine`, TTL + $O(1)$ LRU `TrackCache`, two-level `PeerPacer`, atomic `altGroup` track rebinding | Native, Wasm-GC |
| `sfu/` | `ActiveSpeakerObserver`, `DynacastController`, water-filling `PeerBandwidthAllocator`, `SimulcastSwitcher`, `RoomManager` | Native, Wasm-GC |
| `wasm_sdk/` & `web/` | Scalar-ABI `foreign_library` SDK (`LunaClient`, `EventTimeline`, `SubgroupAborted`, 500 ppm `SlewClock`) & zero-bundler `meeting.html` / `watch.html` (H.264/H.265 + AAC-LC/Opus) | Wasm-GC / Browser |
| `driver/`, `cluster/`, `cascade/`, `server/` | UDP QUIC/mTLS driver, `etcd`/`redis`/`gossip`/`standalone` directory, L1/L2/L3 + 3-tier tree cascade, JWT auth (`e2ee-ctrl` admin guard), WS `QMUX-v1`, Room HTTP/Webhooks & `agent.dispatch` | Native |
| `client/`, `archive/`, `rtmp/`, `ffi/`, `sdk/` | Layer-2 Native QUIC client, `.moqa`/CMAF/S3 SigV4 archive, pure MoonBit RTMP/FLV demuxer, pure sync C ABI (`liblunacast_core`), Python `asyncio` & `@lunacast/client` TS SDKs | Native / Polyglot |
| `cmd/{lunacast,lunacast-cli,lunacast-recorder,lunacast-rtmp-ingest}/` | Isolated production binaries: core server (`lunacast`), FFmpeg/AI pipe & sidecar CLI (`lunacast-cli`), compliance recorder/VOD replay (`lunacast-recorder`), zero-transcode RTMP/RTMPS ingest (`lunacast-rtmp-ingest`) | Native |
| `deploy/`, `examples/`, `bpf/`, `bench/`, `testkit/` | Helm Chart, Grafana (26 metrics), PrometheusRule/ServiceMonitor, K8s/systemd/Windows (`check_deploy_manifests.py`), runnable examples, Linux eBPF router, chaos/netem benchmarks & test harness | Native / Ops |

---

## Roadmap

- [x] **Phase 0 — Bootstrap**: Repository setup, architectural boundaries, and bilingual blueprints.
- [x] **Phase 1 — Transport & Throughput Spike**: Benchmarked `moonquic` + `moontls` (`ChaCha20-Poly1305` 1.12 Gbps duplex / 671 Mbps full stack, `bench/phase1_probe`).
- [x] **Phase 2 — WebTransport over HTTP/3**: Implemented `webtransport_h3`, `driver`, `cid`, and `bench/wt_echo` (358 Mbps median UDP downlink + headless Chrome E2E).
- [x] **Phase 3 — Sans-I/O MOQT Core**: Implemented `moqt/{wire,session}` (`draft-23`), `loc` (`draft-05`), and `msf` (`draft-02`), passing 100k fuzz cases and `meetecho/imquic` interop (Raw QUIC 7/7 + WebTransport 7/7).
- [x] **Phase 4 — MoQ Relay Engine**: Implemented zero-copy `RelayEngine`, 64 MiB LRU `TrackCache` / `FETCH`, and two-level `PeerPacer` shedding (`bench/phase4_relay_bench`).
- [x] **Phase 5 — Multi-Process Cluster & Cascading**: Implemented `cluster` (`etcd`/`redis`/`gossip`/`standalone`), L2 32B Loopback TCP + L3 Raw QUIC mTLS cascade, `SIGKILL` survival, and `GOAWAY` drain (`bench/lunacast_bench`, `bpf/`).
- [x] **Phase 6 — SFU Layer, Browser Wasm-GC SDK & Deploy Manifests**: Implemented `sfu/`, `wasm_sdk/` (`web/lunacast_wasm.wasm`), `web/` WebTransport + WS `QMUX-v1` + WebCodecs stage, HS256/EdDSA/JWK JWT auth, Room Admin APIs + SSRF-safe HMAC Webhooks, and K8s/systemd manifests.
- [x] **Phase 7 — True Multi-Track Simulcast, Token CLI & Delivery Polish**: Wired atomic MSF `altGroup` cross-track IDR cutover (`rebind_subscription_track`), built-in `lunacast token` CLI, dual-rendition browser Simulcast with synthetic fallback, and runnable `examples/`.
- [x] **Evolution Stages 1–4 — Protocol Conformance, Cluster Governance, Pure Relay & Native CLI Ecosystem**: Added machine-checked `docs/protocol-matrix.json`, 4-package Fuzz/conformance suites, MoonBit <-> WebCrypto flat dual-slot SFrame epoch rotation & E2EE hidden audio-level privacy mode, backward-compatible `LO`/`LS` `hop_path`/cost/`node_epoch` fencing, multi-tenant quotas + `429` rate limits + redacted `[AUDIT]` JSON, `--server-mode=relay` pure MoQ mode, whole-node L2 Prometheus histogram aggregation, rootless `scripts/bench_netem_matrix.sh`, Layer 2 `client/`, and `cmd/lunacast-cli` (`publish` / `subscribe` / `fetch` / `probe` for FFmpeg & AI pipes).
- [x] **v0.2 Stages 5–8 — Standards, AI Agents, Live Streaming/Recording & Enterprise K8s Operations**: Added MOQT `draft-23` Range Filters (`0x25–0x29`), standard `moq-secure-objects` + LOC `0x0A`, MSF `eventtimeline`/`mediatimeline`, dynamic WT flow-control credits & SVC `LID+TID` shedding (Stage 5); pure sync C ABI (`ffi/`), Python `asyncio` & `@lunacast/client` TS SDKs, Barge-In `RESET_STREAM`, and HMAC `agent.dispatch` (Stage 6); `archive/` + `cmd/lunacast-recorder` (`.moqa`/CMAF/S3 SigV4/DVR + `● REC` compliance marker) and `rtmp/` + `cmd/lunacast-rtmp-ingest` + browser AAC-LC `web/watch.html` (Stage 7); 3-tier `Edge->Mid->Origin` `--cascade-reannounce` tree routing, admin-only `e2ee-ctrl` PCS coordinator, Grafana/PrometheusRule/Helm Chart, and `scripts/bench_chaos_k8s.sh` (Stage 8).

---

## Native Media & AI Pipeline CLI (`lunacast-cli`)

```sh
moon build --target native --release cmd/lunacast-cli
CLI=./_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe

# 1. Probe QUIC handshake & MOQT SETUP latency
"$CLI" probe --addr 127.0.0.1:4433 --ca-cert cert.pem --json

# 2. Pipe live FFmpeg H.264 Annex-B into a MOQT Relay (with optional RFC 9605 SFrame E2EE)
ffmpeg -re -i input.mp4 -c:v libx264 -f h264 - | \
  E2EE_PASS="shared-secret" "$CLI" publish \
    --addr 127.0.0.1:4433 --ca-cert cert.pem \
    --ns room/demo/cam1 --track video-sframe \
    --framing annexb --media-kind video \
    --sframe-room demo --sframe-passphrase-env E2EE_PASS

# 3. Subscribe & pipe decrypted Annex-B directly into ffplay or recorder file
E2EE_PASS="shared-secret" "$CLI" subscribe \
  --addr 127.0.0.1:4433 --ca-cert cert.pem \
  --ns room/demo/cam1 --track video-sframe \
  --framing raw --media-kind video \
  --sframe-room demo --sframe-passphrase-env E2EE_PASS | ffplay -f h264 -
```

---

## Verification & Toolchain

LunaCast targets **MoonBit `v1.0.0-rc1` or later** (`moon` CLI) on Linux (`x86_64` / `arm64`) and macOS (`Apple Silicon`). Install `moon` via the [MoonBit Download Guide](https://www.moonbitlang.com/download/).

```sh
python3 scripts/check_package_boundaries.py
python3 scripts/check_protocol_matrix.py
python3 scripts/check_deploy_manifests.py
make -C bpf selftest
./scripts/build_web_wasm.sh
moon check --target native --deny-warn
moon check --target wasm-gc --deny-warn . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
moon test --target native
moon test --target wasm-gc . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
node scripts/test_sframe_webcrypto.mjs
./scripts/interop_phase2_chrome.sh
./scripts/test_cli_e2e.sh
./scripts/build_ffi.sh
python3 sdk/python/tests/test_python_sdk.py -v
node --test sdk/ts/test/*.test.mjs
./examples/05_ai_voice_agent_demo.sh --smoke-check
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
./scripts/bench_chaos_k8s.sh --skip-k8s
QUICK=1 ./scripts/bench_netem_matrix.sh
```

For [local Kubernetes verification](./docs/performance.md#63-local-kubernetes-verification), run `./scripts/verify_local_k8s.sh` on OrbStack with Google Chrome installed. Set `IMQUIC_EXAMPLES_DIR` to include independent interoperability tests. The script prints the results directory and deletes its temporary namespace on exit.

---

## License

Licensed under the [Apache License 2.0](./LICENSE).
