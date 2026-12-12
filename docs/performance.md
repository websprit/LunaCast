# LunaCast Performance Characteristics & Benchmarks

English | [简体中文](./performance.zh-CN.md)

This document summarizes LunaCast's measured performance across microbenchmarks, single-core encrypted UDP transport, multi-worker Kubernetes deployments, and real-browser video conferencing workloads, along with the underlying optimization architecture and production tuning guidelines.

---

## 1. Executive Summary (Apple M4 Pro, `--release`)

| Metric | Measured Result | Target / Gate | Source |
| :--- | :--- | :--- | :--- |
| 1-to-100 LOC 4 KiB Fan-Out Latency<br><sub>LOC is the MOQT media framing format; 55.8 Gbps is logical zero-copy slice fan-out across 100 receivers, not NIC wire rate</sub> | **P50 `52.3 us` / P99 `116.6 us`** (`55.8 Gbps` slice fan-out) | `< 1 ms` | `bench/phase4_relay_bench` |
| Steady-State Subgroup Forwarding Heap Allocs<br><sub>Subgroup is a MOQT unidirectional stream unit; zero heap allocations on forwarding avoids GC pauses and tail jitter</sub> | **`0` `moonbit_malloc` calls** | `0` | `bench/phase4_relay_bench` |
| Resident Memory per Live Connection<br><sub>Three scopes: Relay routing only (L4) / with MOQT+H3 state machines (Sans-I/O) / full live QUIC+TLS stack</sub> | **`5.87 KiB`** (L4) / **`16.32 KiB`** (Sans-I/O) / **`59.84 KiB`** (Live UDP QUIC) | `< 64 KiB` | `bench/phase4_relay_bench` |
| Single-Core Encrypted UDP Loopback<br><sub>358.2 Mbps is end-to-end single-core UDP+QUIC+WebTransport loopback; 1.12 Gbps is raw ChaCha20 cipher microbenchmark</sub> | **Median `358.2 Mbps` / Max `392.0 Mbps`** (`ChaCha20-Poly1305` `1.12 Gbps`) | `>= 350 Mbps` | `bench/phase2_udp_bench` |
| Zero-Import `wasm-gc` Browser SDK Binary<br><sub>Requires no external JS runtime or bundler; browsers instantiate it directly via the native WebAssembly API</sub> | **`282,811 B` (~276 KiB)** (`web/lunacast_wasm.wasm`) | Zero host imports | `scripts/build_web_wasm.sh` |
| 4-Worker K8s Pod Memory (Idle / 6-Party + 1080p Screen)<br><sub>Combined OS resident memory (RSS) across 1 Supervisor + 4 Worker processes</sub> | **Idle `33.0 MiB` total / Load `42.1 MiB` total** across 5 processes | Bounded | K8s stress probe |
| Browser Main-Thread Overhead (6-Party + 1080p Screen)<br><sub>Audio plays via one persistent AudioWorklet ring buffer (not muted) instead of per-frame nodes; long tasks follow W3C >50 ms jank threshold</sub> | **`0` transient `AudioBufferSourceNode`/s**, **`0` long tasks (>50 ms)**, **`2.0–2.9 MB` heap delta** | Smooth 60 Hz UI | Headless Chrome profiler |
| Dev Portal `/api/token` HS256 Mint Latency<br><sub>Signs HS256 JWTs directly in-process instead of spawning a CLI subprocess per request</sub> | **`~1.0 ms/req`** (in-process HS256, down from `~8.0 ms/req`) | `< 2 ms/req` | `examples/meeting_dev_server.py` |

---

## 2. Microbenchmarks & Transport Layer

### 2.1 Transport & Crypto Throughput
- **TLS 1.3 Cipher Priority**: LunaCast prioritizes `ChaCha20-Poly1305` (`1.12 Gbps` duplex in `bench/phase1_probe`, `671 Mbps` full QUIC/TLS stack) so ARM/x86 software paths without dedicated AES-NI acceleration maintain predictable throughput.
- **Single-Core Encrypted UDP Downlink**: `scripts/bench_phase2_udp.sh` measures **median `358.2 Mbps` / peak `392.0 Mbps`** end-to-end encrypted UDP loopback on a single worker core.

### 2.2 Relay Fan-Out & Memory Bounds
- **Zero-Allocation Media Hot Path & Shared Outbound `Bytes`**: Subgroup forwarding operates on `#valtype` stack descriptors (`FastObjectRef`), `SlotMap` $O(1)$ dense array handles, and read-only `BytesView` slices (**`0` steady-state `moonbit_malloc` calls** inside `RelayEngine`, **P50 `52.3 us` / P99 `116.6 us`** for 1-to-100 4 KiB in-process fan-out). On the live QUIC/WS TX path, `RelayEngine`, `TrackCache`, and all $N$ subscriber `moonquic` stream queues share a **single materialized immutable `Bytes` payload reference** (eliminating $N$-way per-subscriber payload copies and per-connection scratch buffers), while token-bucket rate-limit pauses actively shed aged non-reference video frames and stale GOPs.
- **Deterministic Memory Caps**:
  - Per-connection `PeerPacer` outbound queue hard cap: **`128 KiB`** (oldest non-keyframe / lower-priority frames shed first; audio tracks bypass video shedding).
  - Per-connection WS `QMUX-v1` in-flight TX watermark: **`64 KiB`** with dedicated bounded writer coroutine and real write-completion backpressure.
  - Per-worker `TrackCache` hard cap: **`64 MiB`** with $O(1)$ LRU + TTL eviction; audio tracks use `CachePolicy::Disabled` so they never occupy cache slots.

---

## 3. Multi-Worker K8s + 6-Tab Chrome Video Meeting Stress Results

Measured against a **4-Worker Linux Pod** (`--role=standalone --workers=4 --dispatch=pure --high-throughput --ws-listen=0.0.0.0:18443` with native TLS) running on Kubernetes, driven by **6 concurrent real Headless Chrome instances** (4 WebTransport + 2 WSS `QMUX-v1`) publishing camera Simulcast + Opus 48 kHz audio + `1080p` screen share simultaneously:

| Stress Scenario / Metric | Measured Result |
| :--- | :--- |
| 6-Party Sequential Join Time (4-Worker Cross-Worker L2 Cascade) | **`1,464 – 1,561 ms` total** (**`~245 – 260 ms`** avg per client, cold Wasm + auth + handshake + publish) |
| 6-Party + 1080p Screen Share Full Load (6s sustained) | **6/6 alive (100%)**, `0` disconnects, `0` protocol errors |
| High-Frequency Leave/Rejoin Churn (`u3` WT + `u6` WS × 2 cycles)<br><sub>Simulates repeated disconnect/rejoin cycles (WT = WebTransport, WS = WebSocket fallback)</sub> | **`100%` survival**, all 5 remote peers preserved |
| K8s Pod RSS Baseline (Supervisor + 4 Workers) | Supervisor `6.1 MB`, Worker-0 `7.0 MB`, Workers 1–3 `6.6 MB` each (**~33 MB total**) |
| K8s Pod RSS Under 6-Party + 1080p Screen Load | Supervisor `6.1 MB`, Worker-0 `12.5 MB`, Workers 1–3 `7.7–7.9 MB` each (**~42 MB total**) |
| Post-Leave Reclamation (`4.2s` after all 6 leave)<br><sub>All peers, tracks, cross-worker cascade pulls, and track cache bytes drop to zero (no leaks)</sub> | `active_peers = 0`, `active_tracks = 0`, `cascade_active_pulls = 0`, `cache_bytes_used = 0` |
| Browser Audio Scheduling Rate (`u1` WT / `u5` WS)<br><sub>Audio plays continuously through one persistent AudioWorkletNode instead of allocating transient nodes per 20 ms frame (~28.5/s before)</sub> | **`0` `AudioBufferSourceNode`/s** (persistent `AudioWorkletNode` ring buffer) |
| Browser Main-Thread Long Tasks (> 50 ms)<br><sub>W3C Long Tasks metric: blocking the main thread >50 ms causes visible UI jank; 0 indicates smooth 60 Hz responsiveness</sub> | **`0` long tasks** (`longTaskMaxMs = 0`) |
| Browser JS Heap Delta over 7.5s Load | **`+2.02 MB` to `+2.94 MB`** |
| Worker Crash Resilience (`kill -9 worker-2`)<br><sub>Supervisor respawns a force-killed worker automatically while active sessions on surviving workers stay uninterrupted</sub> | Auto-respawned by Supervisor in **`< 1.5s`**; surviving WT/WS sessions stay connected |

---

## 4. Key Optimization Architecture

### 4.1 Server & SFU Hot Path
1. **Shared-Nothing Multi-Worker CID Routing (`--dispatch=ebpf` vs `--dispatch=pure`)**: Incoming UDP datagrams are routed directly to the owning worker by an 8-byte `SplitMix64` two-level Connection ID:
   - **`--dispatch=ebpf` (Linux `CAP_BPF` zero-hop mode)**: Loads a 414-instruction loop-free DAG `BPF_PROG_TYPE_SK_REUSEPORT` program directly via the `bpf()` syscall (zero `-lbpf` runtime dependency) and registers each worker's `SO_REUSEPORT` UDP socket over an authenticated abstract Unix socket (`SCM_RIGHTS`), eliminating the user-space router hop and HMAC proxy envelopes so inbound/outbound UDP scales across cores.
   - **`--dispatch=pure` (Cross-OS unprivileged mode)**: Routes packets in user space through `PureCidRouter` (4,096-slot 8-way set-associative Initial/0-RTT affinity table with 15s monotonic TTL, non-overwriting active handshake slots, and C-level zero-allocation IPv4/IPv6 `sockaddr` hashing); total node UDP ingress in `pure` mode is bounded by the single router thread.
2. **Immediate Cross-Worker / Cascade Wakeup**: L2 Loopback TCP (`32 B` framed header), L3 Raw QUIC mTLS mesh, and WS `QMUX-v1` fan-out trigger `kick_quic_tx` immediately instead of waiting for the 10 ms periodic driver timer, eliminating 0–10 ms forwarding jitter.
3. **$O(1)$ SFU Indexes**:
   - Audio ingress resolves dominant-speaker state via $O(1)$ `audio_speaker_tid_cache` instead of scanning room participants per packet.
   - Namespace track listing uses an $O(1)$ `ns_tracks` index instead of linear scans over all tracks.
   - Active-speaker priority boosts cover all Simulcast renditions via `linked_videos`.
4. **Decoupled WebSocket `QMUX-v1` Backpressure**: Each WS peer runs a dedicated bounded TX writer (`64 KiB` in-flight) with single-allocation framing (`encode_qmux_stream_parts`), reporting `on_peer_stream_acked` only after real socket writes complete and feeding an EWMA bitrate estimate into the SFU BWE controller.
5. **Deferred QUIC Stream Release**: Closed bidi/uni streams defer `sess.release(sid)` by 2 seconds (and until send buffers drain, capped at 64 FIFO entries) so late in-flight `MAX_STREAM_DATA` / `STOP_SENDING` frames during rapid join/leave churn never trigger `STREAM_STATE_ERROR`.

### 4.2 Browser & Wasm-GC Client
1. **Control/Data Separation (Zero-Copy Wasm Path)**:
   - **TX**: Only the ~20-byte MOQT Subgroup/LOC header is encoded in `lunacast_wasm.wasm`; encoded H.264/H.265/Opus payloads are written directly from JS `Uint8Array` views to WebTransport / WS with `sendOrder` priority (audio > keyframe > delta).
   - **RX**: Known media-track Subgroup streams strip raw payloads in JS via `.subarray()` zero-copy views and pass only ~16-byte LOC property headers into Wasm for `SlewClock` scheduling.
2. **Persistent `AudioWorkletNode` Jitter Buffer**: Replaces per-frame `AudioBufferSourceNode` allocation (previously `~28.5 nodes/s`) with a single `AudioWorklet` ring buffer (`web/audio_ring_worklet.js`), eliminating GC churn and audio glitches.
3. **UI & Capture Efficiency**:
   - Telemetry DOM updates are throttled to `250 ms`.
   - Desktop cameras (`rotation === 0 && !flip`) pass `VideoFrame` directly into `VideoEncoder` with zero intermediate canvas copy; only rotated mobile portrait frames bake upright pixels on a reused `OffscreenCanvas`.

---

## 5. Production Tuning & Capacity Guidelines

1. **Never Set `limits.cpu` in Kubernetes**: Always set `requests.cpu` only. Linux CFS CPU quota throttling causes periodic multi-millisecond stalls that directly degrade QUIC pacing and jitter.
2. **Use `hostNetwork: true` on Linux/Kubernetes**: Eliminates `iptables` / `IPVS` conntrack table contention and NAT overhead on high-PPS UDP media streams.
3. **Apply Kernel UDP Buffer Tuning**: Install [`deploy/systemd/99-lunacast-udp.conf`](../deploy/systemd/99-lunacast-udp.conf) (`rmem_max` / `wmem_max` = 16 MiB) before running high-concurrency rooms.
4. **Worker Count & Dispatch Mode Sizing**: Set `--workers` to the number of dedicated physical CPU cores (e.g. `4` or `8`) and enable `--high-throughput`. On Linux hosts with `CAP_BPF` / `CAP_NET_ADMIN`, use `--dispatch=ebpf --ebpf-fallback=true` so kernel `SO_ATTACH_REUSEPORT_EBPF` steers packets directly into worker sockets without a single-core user-space proxy bottleneck while gracefully falling back to `--dispatch=pure` on unprivileged or non-Linux hosts.
5. **Separate Control Plane from Public WSS**: Bind `--admin-http=127.0.0.1:8080` and terminate public browser fallback traffic on `--ws-listen=0.0.0.0:8443` with `--tls-cert-file` / `--tls-key-file`.

---

## 6. Network impairment and scaling tests

### 6.1 Delivery and latency

`scripts/bench_netem_matrix.sh` starts a fresh single-worker relay for each cell and a separate UDP proxy for impaired cells. Up to eight subscriptions connect concurrently. Media starts only after the publisher and every subscriber receive confirmation. The publisher sends one independent keyframe every 20 ms, with 5,000 or 25,000 payload bytes at 2 or 10 Mbps, excluding protocol and SFrame overhead. The default is 20 frames with up to 8 seconds for trailing deliveries. Earlier runs used smaller fixed payloads and are not directly comparable.

In SFrame benchmarks, the publisher derives its key from the passphrase. Subscribers reuse the precomputed initial key of the public test room. Each receiver authenticates each frame and maintains its own replay window. This reduces setup time before publishing and leaves production SDK key derivation unchanged.

Set `NETEM_FRAMES` (1 to 1,000) for a longer run. The benchmark publisher pumps QUIC when the unacknowledged unidirectional stream sequence span reaches 24 and opens the next stream after progress on the oldest write. The default 20-frame run fits within this bound. `publish_ms` includes pacing and waiting, `blocked_ms` counts only time waiting to open streams, and `offered_mbps` divides application payload bits written by publication time. Distinguish target bitrate, actual offered rate and receiver throughput. End-to-end timing starts when each frame enters the publishing client.

Each cell samples `/metrics` once at the end. `objects_in` and `objects_fanned_out` count ingress and first-piece admissions to subscriber pacers. Only complete objects at the receiver count toward delivery. `pacer_drops_by_reason` separates `budget`, `ttl` and `stale_group` and may count several chunks of a single frame. `metrics_status` is `ok`, `partial` or `unavailable`, with `null` for missing values. Set `REQUIRE_FULL_DELIVERY=1` for a nonzero exit if any cell falls short of full delivery. The requested JSON report is still written.

The table shows one macOS arm64 loopback run of `SWEEP=1` with seed `20261209`. Each cell uses one publisher, ten subscribers, 2 Mbps, SFrame off and no additional jitter or reordering. Values are **delivery rate / end-to-end P99 of delivered objects** out of 200 expected deliveries per cell. RTT is the round-trip delay applied to each client connection.

| Independent loss per direction | 10 ms RTT | 50 ms RTT | 100 ms RTT | 200 ms RTT |
| --- | ---: | ---: | ---: | ---: |
| 0% | 100% / 26 ms | 100% / 71 ms | 100% / 211 ms | 100% / 802 ms |
| 1% | 100% / 56 ms | 100% / 284 ms | 100% / 1011 ms | 100% / 1998 ms |
| 3% | 100% / 54 ms | 100% / 268 ms | 100% / 1406 ms | 35% / 1201 ms |
| 5% | 100% / 78 ms | 100% / 817 ms | 100% / 1887 ms | 26% / 1293 ms |

Only unique objects received by each subscriber count. SFrame cells also require successful authentication. Pacer counters include chunks, so a single object may contribute multiple drops. With low delivery, latency percentiles are biased toward surviving samples. The seed fixes the random sequence while scheduling and QUIC retransmissions still vary. These short bursts cannot establish sustainable throughput.

### 6.2 Scale and recovery

- In-process relay runs used 100, 500 and 1,000 subscribers with three trials each and 3,000 objects of 4 KiB per trial. The median of the three P99 values was **0.130, 0.824 and 2.935 ms**, respectively, with 14.4 million deliveries in total. These measurements exclude network and encryption.
- The SFU microbenchmark schedules all-to-all rooms of 6, 16, 32 and 64 participants with one camera each. Each sample includes demand collection, allocation and switch scheduling. It excludes connection setup, network I/O, speaker evaluation and waiting for keyframes. Use `lunacast_sfu_tick_duration_ms` and `lunacast_sfu_tick_overruns_total` to monitor the 100 ms budget in production.
- Local QUIC runs with 1, 2, 4 and 8 workers each delivered 320/320 objects to 16 SFrame subscribers from one publisher. A real Redis test uses independent workers in a single process with loopback QUIC/mTLS to exercise 2, 3 and 5 nodes, 257 routes, late joins after lease expiry and new and existing subscribers after an empty restart. These functional checks leave cross-host capacity for separate measurement.

### 6.3 Local Kubernetes verification

Run `./scripts/verify_local_k8s.sh` with OrbStack Kubernetes, Docker, kubectl, Helm, the Prometheus Operator CRDs, MoonBit, Python 3, OpenSSL and Google Chrome installed. Set `IMQUIC_EXAMPLES_DIR` to the built imquic examples directory to include independent clients. The script pins the Docker and Kubernetes contexts to `orbstack`, builds the `validation` target, writes logs and JSON to `RESULTS_DIR` (a temporary directory by default) and deletes its test namespace on exit.

- Tests inside a Linux Pod cover both compilation targets, the SDKs, CLI, recorder, RTMP, simulated failures and benchmarks. Separate Pods exercise Redis, etcd, gossip, mTLS forwarding and worker restarts. A fresh subscription after a restart checks recovery. The eBPF test uses UID 0 with `BPF` and `NET_ADMIN` capabilities and disables fallback.
- Both Helm workload kinds receive server-side dry runs. For live tests, the fixture removes host networking and host ports and probes loopback inside each container. Promtool checks both rule sets and evaluates synthetic series.
- Chrome runs headless on the Mac against a Pod. The six participants are six pages using synthetic media. The test checks decoded audio and video, Simulcast publication, screen sharing, SFrame, key rotation, native WSS, WebTransport, TLS reload and draining.
- Each subscriber can retry one handshake before SUBSCRIBE. JSON distinguishes `setup_retries`, `closed_early`, `auth_errors` and `delivery_pct`. Incomplete cells, zero delivery and authentication errors fail the run. A successful benchmark can still have partial delivery. The AI demo reports measured interruption time. The 20 ms target depends on scheduling and network latency.

Before the pacing changes, on a single OrbStack arm64 node, 20 of 36 matrix cells and 12 of 16 sweep cells delivered all objects. All cells completed setup and authentication errors were zero. Two subscribers closed early in the matrix. At 100 subscribers and 10 Mbps, the SFrame run without injected impairment delivered 86.55% on a separate repeat. With 5% loss, 60 ms RTT and 2% reordering, the unencrypted run delivered 8.2%. The AI interruption round trip measured 21.64 ms in the Pod and 19.60 ms on macOS. These short samples share a development machine with other work and cannot establish a capacity limit.

After the fragment scheduling changes, all 36 matrix cells and all 16 sweep cells delivered every object in a local Kubernetes rerun on the same machine. With 100 subscribers, a 10 Mbps target, 5% loss, 60 ms RTT and 2% reordering, the plaintext cell delivered 2,000/2,000 objects with 6.70 s end-to-end P99. With one subscriber and the same network profile, the longer plaintext and SFrame runs delivered 500/500 and 474/500 frames within the receive window, at actual offered rates of 0.70 and 0.71 Mbps respectively. Five of six longer runs achieved full delivery. A separate SFrame repeat with the same settings delivered 500/500 frames at 0.70 Mbps with 10.10 s end-to-end P99.

---

## 7. Reproducing Benchmarks

```bash
# 1. Single-core encrypted UDP loopback throughput
./scripts/bench_phase2_udp.sh

# 2. Relay 1-to-100 fan-out latency, 0-alloc check & per-connection memory
./scripts/bench_phase4_relay.sh

# 3. Multi-worker cluster cascade & migration benchmark
./scripts/bench_phase5_cluster.sh

# 4. Headless Chrome WebTransport + WSS meeting E2E
./examples/04_browser_meeting_demo.sh --e2e

# 5. Measure Wasm-GC SDK binary size
./scripts/build_web_wasm.sh

# 6. Quick smoke, full 36-cell matrix and 16-cell loss and RTT sweep
QUICK=1 ./scripts/bench_netem_matrix.sh
OUT_JSON=netem.json ./scripts/bench_netem_matrix.sh
SWEEP=1 OUT_JSON=sweep.json ./scripts/bench_netem_matrix.sh
PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=cell.json ./scripts/bench_netem_matrix.sh
NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=long.json ./scripts/bench_netem_matrix.sh

# 7. In-process fan-out, SFU scheduling and multi-process delivery
moon build --release --target native bench/phase4_relay_bench
for trial in 1 2 3; do
  for n in 100 500 1000; do
    _build/native/release/build/bench/phase4_relay_bench/phase4_relay_bench.exe latency "$n"
  done
done
moon bench --target native server/sfu_schedule_wbtest.mbt
./scripts/bench_worker_scale.sh

# 8. Requires redis-server on PATH. Optionally set LUNACAST_REDIS_SOAK to 30m, 1h, 6h or 24h
LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
```
