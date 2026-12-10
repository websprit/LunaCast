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
| Zero-Import `wasm-gc` Browser SDK Binary<br><sub>Requires no external JS runtime or bundler; browsers instantiate it directly via the native WebAssembly API</sub> | **`242,298 B` (~237 KiB)** (`web/lunacast_wasm.wasm`) | Zero host imports | `scripts/build_web_wasm.sh` |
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

## 6. Reproducible Weak-Network Impairment Matrix (`scripts/bench_netem_matrix.sh`)

Using the rootless deterministic `bench/udp_netem_proxy` (`--loss-pct`, `--rtt-ms`, `--jitter-ms`, `--reorder-pct`, `--seed`) fronting `lunacast --server-mode=relay`, `QUICK=1 ./scripts/bench_netem_matrix.sh` produces repeatable end-to-end QUIC + MOQT + RFC 9605 SFrame comparisons on both macOS and unprivileged Linux containers:

| Profile | Subs | Bitrate | SFrame | Delivery | FF P50 (ms) | E2E P50 / P95 / P99 (ms) | Server RSS (KiB) |
| --- | ---: | ---: | :---: | ---: | ---: | ---: | ---: |
| `clean` (`0%` loss / `0 ms` RTT) | 4 | 2 Mbps | OFF / ON | 100.0% / 100.0% | 9.6 / 4.1 | `11.7 / 19.4 / 20.6` · `7.7 / 14.5 / 15.4` | 7,280 / 7,472 |
| `loss1_rtt30` (`1%` loss / `30 ms` RTT) | 4 | 2 Mbps | OFF / ON | 100.0% / 100.0% | 37.8 / 38.3 | `42.4 / 49.4 / 49.6` · `41.0 / 94.6 / 96.4` | 6,384 / 6,544 |
| `loss5_rtt60_reord2` (`5%` loss / `60 ms` RTT / `2%` reorder) | 4 | 2 Mbps | OFF / ON | 100.0% / 100.0% | 73.8 / 69.1 | `69.6 / 81.5 / 86.4` · `79.3 / 2185.7 / 2187.3` | 6,992 / 7,280 |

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

# 6. Reproducible weak-network impairment matrix (add QUICK=1 for fast smoke run)
QUICK=1 ./scripts/bench_netem_matrix.sh
```
