# LunaCast High-Performance Distributed Architecture Blueprint (v0.2.0)

English | [简体中文](./architecture.zh-CN.md)

![LunaCast v0.2 Panoramic Architecture](./architecture-overview.svg)

> [!IMPORTANT]
> This blueprint establishes three non-negotiable engineering principles: **Performance First, Minimal Memory Footprint, and Shortest Possible Call Path**.
> Under these principles, the entire system targets four concrete baselines:
> 1. **Protocol Standards**: Align directly with IETF **`draft-ietf-moq-transport-23`** + **MSF Catalog** + **LOC (Low Overhead Container)**;
> 2. **Physical Hot/Cold Path Separation**: Keep clean abstractions and strict validation on the control plane; enforce **zero dynamic trait dispatch, zero per-packet intermediate event array allocations, and raw byte-slice pass-through** on the media forwarding hot path, compressing per-object forwarding to **$\le 4$ direct calls**;
> 3. **Strict Memory Budgets**: Target **`< 64 KiB` resident memory per active connection**, `0 B` cache for audio tracks, a hard `128 KiB` per-connection send queue ceiling, and a worker-wide global memory watermark to prevent OOM;
> 4. **Distributed & Cross-Platform Native**: Design from day one for **bare-metal clusters, multi-VM deployments, and Kubernetes** targeting **Linux and macOS first** (with clean **Windows** seam slots reserved for post-MVP expansion), shipping as a single binary without redundant helper processes or extra network hops.

---

## 1. Measured Physical Boundaries & Performance Laws

Based on **Phase 1 `--release` benchmarks** (`moonc v1.0.0-rc1`, Apple Silicon single core) and runtime source audits, six hardware-level constraints govern the architecture:

| Physical Constraint | Measured / Audited Fact | Mandatory Performance Decision |
| --- | --- | --- |
| **Single-Threaded Non-Atomic RC** | The native runtime uses a lock-free single-threaded event loop and non-atomic reference counting; high-frequency short-lived heap allocations trigger `moonbit_malloc` and `moonbit_cycle` scans | Use **`#valtype` value types** across hot-path structures (stack/flat-array inline, **0 heap allocations, 0 RC header**); replace hot-path `Map` lookups with dense `Int32` SlotMap indexing |
| **Pure-Software Crypto Ceiling** | 1-RTT duplex packet protection: `ChaCha20-Poly1305` reaches **1.12 Gbps** (**671 Mbps** full stack on a single core); `AES-128-GCM (ct64)` reaches **379 Mbps** | Prioritize **`ChaCha20Poly1305` first** in the TLS 1.3 server suite list (2.96x faster); preserve the `moonquic` `@spec.Aead` slot for optional hardware acceleration later |
| **UDP Copy & Loop Bottleneck** | The Phase 1 probe used per-byte `Bytes::makei` copies and single-coroutine timed awaits, dropping throughput from 671 Mbps to 67 Mbps echo (134 Mbps bidirectional) | Decouple read/write coroutines in L0 driver, use bulk/zero-copy `Bytes` conversion (`Bytes::from_array` / `unsafe_reinterpret_as_bytes`), and drain UDP sockets in batches |
| **QUIC Scheduler Limitation** | `moonquic/stream::Scheduler` implements strict Round-Robin without RFC 9218 stream priority | Never dump large video bursts into QUIC send buffers; maintain a **`16~24 KiB` low-watermark feed** per stream in Relay with two-level LOC/RESET shedding |
| **Process & Inter-Worker Overhead** | Every extra resident process costs another runtime footprint and IPC hop; re-running QUIC/MOQT codecs on localhost wastes CPU and lengthens latency | **Single-binary architecture**: eliminate standalone `agent` processes (Worker 0 hosts a lightweight control coroutine); inter-worker traffic on the same host uses **`127.0.0.1` Loopback TCP + fixed 32-byte pass-through frames** (zero encryption, zero Varint re-encoding, identical on Linux/macOS/Windows) |
| **Multi-Core UDP Routing & Language Purity** | Default `SO_REUSEPORT` 4-tuple hashing breaks connections on NAT migration or worker restarts; Linux eBPF requires optional C bytecode that must not compromise pure-MoonBit builds | Adopt **private two-level 8B routing CIDs (`NodeId + WorkerSlotId`, referencing QUIC-LB first-byte rotation bits)** matching `moonquic`'s fixed `cid_size = 8`, plus dual dispatch modes: **pure MoonBit mode (`--dispatch=pure`, zero C build dependencies) across all OSes including Linux** and optional **`--dispatch=ebpf`** zero-hop kernel dispatch on high-density Linux hosts |

---

## 2. Minimal Call Path: Physical Hot/Cold Path Separation

Traditional layered servers stack 6–7 layers of abstraction and intermediate event vectors on every packet. LunaCast physically splits the **Media Hot Path** from the **Control Cold Path**:

```mermaid
flowchart LR
    subgraph HotPath["Media Hot Path: No Vtables / No Temp Arrays / Raw Slice Pass-Through (<= 4 Steps)"]
        U1["1. UDP Recv / Batch Drain"] --> Q1["2. moonquic Decrypt"]
        Q1 --> P1["3. Static Header Strip + Subgroup Slice Decode (#valtype ObjectChunk)"]
        P1 --> R1["4. RelayEngine SlotMap Fan-Out -> Low-Watermark Write + UDP Send"]
    end

    subgraph ColdPath["Control Cold Path: Low Frequency, High Cohesion (Seam Traits + Strict Validation)"]
        C1["TLS Handshake / WebTransport CONNECT / JWT Auth"]
        C2["MOQT SETUP / SUBSCRIBE / PUBLISH_NAMESPACE / FETCH"]
        C3["MSF Catalog Aggregation / Active Speaker / Simulcast Switch"]
        C4["ClusterDirectory (etcd / Redis / Gossip) / GOAWAY Drain"]
    end

    P1 -.->|"Control streams or initial registration only"| C2
    C2 -.->|"Bind TrackId(SlotKey) and direct forwarding table"| R1
    C3 -.->|"Update subscription state and priority"| R1
```

### Five Hot-Path Performance Prohibitions

1. **No Dynamic Trait Objects (`&Trait`) on the Hot Path**: Direct transport dispatch uses static fields on `ActivePeerConn` (`is_wt` / `wt_session_id` / `wt` plus a dedicated `ws_qmux` path) and fixed 32-byte `LoopHeader` loopback frames so the compiler inlines calls without vtable indirection. Seam traits stay on cold paths (`ClusterDirectory`) and test doubles.
2. **No Per-Packet Intermediate `Array` Allocations**: Do not allocate per-packet `Array[ObjectProperty]` or payload buffers; stream readers scan chunks in place with a cursor and push zero-copy `ObjectChunk` / `FastObjectRef` values directly into `RelayEngine::on_object_chunk(...)` / `RelayEngine::on_fast_object(...)`.
3. **Wire Pass-Through (No Decode-Then-Re-Encode)**:
   - Incoming MOQT `ObjectProperties` and media `Payload` byte spans remain untouched and immutable;
   - The reader performs a **read-only scan** to populate a **24-byte `#valtype struct LocFastMeta`** (`timescale`, `timestamp`, packed frame-marking/audio-level bits) with **0 heap allocations**; the MOQT readers themselves only expose zero-copy `ObjectChunk` views, and `loc` parses properties on demand;
   - When fanning out to 100 subscribers, Relay writes the original `raw_props` + `payload` `BytesView` slices straight into downstream subgroup streams, eliminating 100% of redundant property re-encoding.
4. **Zero String or `Map[Bytes, ...]` Lookups on the Hot Path**:
   - `FullTrackName` resolves once through `NamespaceTrie` during control-plane `PUBLISH` / `SUBSCRIBE` to assign generational handles **`TrackId(SlotKey)`** and **`PeerId(SlotKey)`**;
   - Once active, `track_alias -> TrackId` and subscriber lists inside `RelayEngine` operate over flat dense arrays (`SlotMap[T]` with 32-bit ABA generation tags) for $O(1)$, hash-free, cache-friendly access.
5. **Shared Read-Only `BytesView` + `#valtype` Descriptors**:
   ```moonbit
   ///| Generational dense handle (0 heap allocations; prevents ABA slot reuse)
   #valtype
   pub(all) struct SlotKey {
     idx : Int32
     gen : UInt32
   }

   ///| LOC fast metadata (24 bytes, scalars only; `loc` parses it on demand)
   #valtype
   pub(all) struct LocFastMeta {
     timescale : UInt64
     timestamp : UInt64
     packed : UInt64         // presence flags + RFC 9626 marking bytes 0..3 + RFC 6464 audio byte
   }

   ///| Zero-copy piece of one object (`SubgroupReader` / `FetchReader` / datagrams)
   #valtype
   pub(all) struct ObjectChunk {
     delivery : Delivery     // Subgroup | Datagram | Fetch
     track_alias : UInt64    // `relay` maps it to TrackId(SlotKey)
     request_id : UInt64     // Fetch streams only
     group_id : UInt64
     subgroup_id : UInt64
     object_id : UInt64
     priority : Byte
     default_priority : Bool
     end_of_group : Bool
     status : UInt64
     properties : BytesView  // complete on the first piece, passed through verbatim
     payload_len : Int32
     offset : Int32
     data : BytesView        // zero-copy view into the received chunk; the reader never reassembles payloads
   }
   ```

---

## 3. Strict Memory Budgets (Anti-Bufferbloat & Anti-OOM)

Enforce three nested caps — per connection, per track, and per worker — so memory stays minimal and strictly bounded:

| Resource Item | Hard Budget | Memory-Saving Mechanism |
| --- | --- | --- |
| **Active Connection Footprint** | **`< 64 KiB / conn`** (~64 MiB for 1,000 concurrent peers) | Pre-allocated connection slot pools; disable HTTP/3 QPACK dynamic table (`table_capacity = 0`, saving tens of KiB per connection); shared fixed 64 KiB I/O scratch buffers |
| **Audio Track TrackCache** | **`0 B` (disabled by default)** | Interactive voice never replays stale audio; pure pass-through with zero caching overhead |
| **Video Track TrackCache** | **SFU default: current keyframe `Object 0` only (cap `512 KiB / track`, `525,312 B` incl. `1 KiB` header headroom); Broadcast mode configurable up to `1 MiB`** | Retain only the latest keyframe/active-group references needed for instant late-join; evict whole groups immediately once exceeded |
| **Downstream Pending Queue** | **Hard cap `128 KiB` & `128` streams / peer** | `PeerPacer` caps each subscriber at `128 KiB` (500 ms at 2 Mbps) and `128` active streams; exceeding it triggers Level 1/2 shedding |
| **QUIC Default Flow Control** | **`256 KiB` conn / `64 KiB` stream / `32` bidi + `32` uni** | `QuicServerConfig::default` caps multi-tenant windows (`max_connections = 16,384`); `high_throughput` sets `16 MB` (`16,000,000 B`) / `960 KiB` / `128` bidi + `128` uni streams |
| **QUIC Stream Write Watermark** | **`16~24 KiB / stream`** | Prevents payload buildup inside `moonquic` buffers, cutting memory while keeping priority control in Relay |
| **Worker Global Cache Cap** | **Default `64 MiB / Worker` (configurable)** | All `TrackCache` instances share `GlobalCacheBudget` ($O(1)$ intrusive LRU) to evict idle track groups before OOM |
| **WebTransport Early-Stream Hold** | **Max `8` streams / `16 KiB` / `1s`; `4` pending CONNECT / `8` heads / `4096` events** | Mitigates DoS from clients opening `0x54`/`0x41` streams before `CONNECT`, sending oversized/stalled headers, or flooding control frames |
| **MOQT Session Parse Buffers** | **`max_data_streams x (max_object_properties + 64 B)` + `256 KiB` request reassembly + 1 control message (defaults: ~0.6 MiB worst case / conn)** | Readers deliver payloads as zero-copy chunks and never reassemble them; they copy only straddling object headers; the session resets any request stream that exceeds the shared budget with `EXCESSIVE_LOAD` |

---

## 4. Distributed Topology & Shortest Cross-Node / Cross-Core Paths

```mermaid
flowchart TD
    subgraph Clients["Clients"]
        Browser["Browser (WebTransport + WebCodecs + lunacast_wasm)"]
        Native["Native Peer (Raw QUIC)"]
    end

    subgraph Ingress["Cluster Ingress (Optional Anycast / XDP / Cloud QUIC LB)"]
        L4["L4 Ingress: Reads 8B CID.NodeId -> Target Node (Stateless)"]
    end

    subgraph Control["Distributed Directory (Seam 5: ClusterDirectory)"]
        Dir["etcd v3 HTTP / Redis RESP2 / Authenticated UDP Gossip / Standalone"]
    end

    subgraph NodeA["Single-Binary Node A (Bare Metal / VM / K8s Pod, NodeId=1)"]
        DispA["Dispatch: --dispatch=pure (Cross-OS MoonBit cid_router) | --dispatch=ebpf (Optional Linux Kernel Zero-Hop)"]
        WA0["Worker 0 (Media Core + Embedded Light Control Coroutine)"]
        WA1["Worker 1 (Pure Media Core)"]
    end

    subgraph NodeB["Single-Binary Node B (NodeId=2)"]
        DispB["Dispatch: pure (Pure MoonBit) | ebpf (Optional Linux)"]
        WB0["Worker 0 (Media Core + Embedded Light Control Coroutine)"]
    end

    Browser --> L4
    Native --> L4
    L4 -->|"CID.NodeId=1"| DispA
    L4 -->|"CID.NodeId=2"| DispB
    DispA -->|"CID.WorkerSlotId"| WA0
    DispA -->|"CID.WorkerSlotId"| WA1
    DispB -->|"CID.WorkerSlotId"| WB0

    WA0 <-->|"Lease / Watch (1 control conn per node)"| Dir
    WB0 <-->|"Lease / Watch (1 control conn per node)"| Dir
    WA0 <-->|"L2 Intra-Node Cascade: Loopback TCP 32B Fixed Frames (No Crypto/Re-Encode)"| WA1
    WA0 <-->|"L3 Inter-Node Cascade: Raw QUIC MOQT (mTLS + ChaCha20, Single-Pull Dedup)"| WB0
```

### 4.1 Four Hop-Eliminating Design Choices
1. **Single Binary, Zero Extra Processes**: Eliminate any standalone `lunacast-agent` daemon. **`Worker 0`** owns the single node-level connection to `ClusterDirectory` (etcd / Redis / Gossip), broadcasts directory deltas to `Worker 1..N-1` over `LoopHeader` control frames (`loop_op_dir_*`), and proxies sibling namespace route updates; the supervisor monitors workers over `--supervisor-ctrl` and restarts crashed slots automatically. With `workers = 1`, a single process binds UDP directly with **0 IPC hops**.
2. **Room-Affinity First (95% Traffic Stays Single-Core)**: Typical interactive meetings (1–50 participants) steer peers of the same room to the same Worker via ingress URL/signaling hints, staying on **Level 1 in-process zero-copy fan-out (0 network hops, 0 serialization)**. Cascading activates seamlessly only when a large room exceeds one core or peers land on different workers.
3. **Level 2 Intra-Node Cascade: Fixed 32-Byte Pass-Through Frames**:
   - Sibling workers on the same host share the exact same binary build and communicate over cross-OS `127.0.0.1` Loopback TCP (`TCP_NODELAY` + startup random 256-bit HMAC handshake) using a **fixed 32-byte binary header + raw `raw_props` + `payload`**:
     ```text
     [Magic: 2B][Op: 1B][Flags: 1B][TrackSlot: 4B][GroupId: 8B][SubgroupId: 4B][ObjectId: 4B][Priority: 1B][Status: 1B][LocFlags16: 2B][PropsLen: 2B][PayloadLen: 2B]
     ```
   - Compared to loopback QUIC/MOQT, this eliminates redundant encryption, Varint re-encoding, and stream state reconstruction, stays identical across Linux/macOS/Windows, and easily exceeds 10 Gbps.
4. **Level 3 Inter-Node / Multi-VM / Multi-Pod Cascade: Deduplicated Raw QUIC MOQT**:
   - Regardless of how many workers or viewers on Node B subscribe to Track `T` owned by Node A, Node B selects one rendezvous worker via consistent hashing to send **exactly 1 Raw QUIC MOQT `SUBSCRIBE`** to Node A (mTLS + `ChaCha20-Poly1305` preferred), then fans out locally via Level 2, keeping cross-node bandwidth and crypto CPU at $O(1)$;
   - Carry `OriginNodeId` and `HopLimit` (default `4`) to prevent routing loops.

### 4.2 Route leases and recovery

- Worker 0 combines local publishers by namespace and withdraws the route when the last publisher leaves. A 10-second lease renews about every 3.33 seconds. Only confirmed writes count as successful. Ordinary route writes retry with backoff from 200 ms to 2 seconds.
- Run the same build on all workers of a node. Alongside immediate deltas, workers exchange chunked ownership snapshots every 3 seconds (L2 opcode `0x17`). Worker 0 also receives L3 pull demand. Receivers apply only complete snapshots and expire a worker's ownership after 10 seconds without updates. Worker 0 refreshes remote directory mirrors every 5 seconds and after sibling restarts.
- Three-tier cascading tracks up to 256 aggregated prefixes. First announcements and path changes share a FIFO token bucket. Renewals and withdrawals have separate schedules. Local publishers take precedence. Backend write latency also limits effective capacity.
- Monitor pending, live and expired origin and cascade routes with `lunacast_route_leases` and failed writes with `lunacast_route_write_failures_total`. Metrics reflect the worker's last confirmation and can briefly diverge from a directory that lost its data.
- `server/directory_sync.mbt` handles heartbeats and deltas. `route_leases.mbt` manages ordinary routes, `route_owners.mbt` tracks sibling ownership, and `route_mirror.mbt` refreshes remote routes. L2 writes time out after 250 ms. Connection setup and authentication share a 1-second deadline. One-time revocation, mute, room and drain broadcasts bypass the 500 ms reconnect backoff. After a worker restart, failed replays are retried with current policy and room state.
- Each L3 connection owns an internal relay peer so that two origins can both use track alias zero. Native and mesh clients advertise replenished stream credit after FIN. With the pinned MoonQUIC fork, the single-path client adapter also tracks authenticated application packets for idle detection. The link clock starts at connection creation and relay cache deadlines use the worker clock.
- QUIC and WebSocket share `media_rate_limiter.mbt` and `sfu_demand.mbt`. Each connection carries fractional byte credits across ticks. The SFU resolves each video track's layer information once per tick. Worker 0 accepts both legacy 312-byte and new 392-byte metrics snapshots.

---

## 5. Private Two-Level 8B Routing CID & Cross-OS Platform Matrix

### 5.1 8-Byte Private Two-Level Cluster CID Encoding

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|Rot|Chk5 |       Obfuscated NodeId (16 bits)       | ObfWorkId |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                    32-bit OS CSPRNG Nonce                     |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

- **Protocol Boundary**: `moonquic::Endpoint` fixes `cid_size = 8`, which cannot carry the 16-byte AES-ECB block of `draft-ietf-quic-load-balancers-22`. LunaCast therefore defines a **private two-level 8B routing format** referencing QUIC-LB's 3-bit `Config Rotation` prefix (`Rot`), with no static version fingerprint in byte 0; external L4 gateways and `cid_router` decode it directly.
- `NodeId` (16-bit, up to 65,535 nodes) and `WorkerSlotId` (8-bit, up to 256 cores/node) pin each QUIC connection to its owning host and Worker across Wi-Fi/5G migration and sibling restarts. Both QUIC v1 and v2 `Initial` and `0-RTT` long-header packets route through the Initial path without dropping `0-RTT`.
- `obfuscated_route = (NodeId || WorkerSlotId) ^ splitmix64_24(cluster_secret, nonce32)` uses a full **32-bit OS CSPRNG nonce** guarded by a 4,096-slot local anti-replay ring (`CidGenerator` fails closed on CSPRNG error without falling back to counters or hardcoded secrets). The 5-bit `Chk5` field acts strictly as a fast noise filter ($1/32$ mismatch rejection), not cryptographic authentication; eBPF decodes the 8-byte CID in $O(1)$ loop-free instructions.

### 5.2 Linux / macOS Primary Targets & Windows Extension Slot

| Dimension | Linux (Primary Production: Bare Metal / VM / K8s) | macOS (Primary Dev / Edge Node) | Windows (Post-MVP Extension Slot) |
| --- | --- | --- | --- |
| **Toolchain / I/O Engine** | `moonc native` + GCC/Clang / `epoll` | `moonc native` + Apple Clang / `kqueue` | `moonc native` + **MSVC** / `IOCP` |
| **Single-Port Multi-Core UDP Dispatch** | **Explicit Dual Modes**:<br>1. `--dispatch=pure` (**Pure MoonBit mode**, default, zero C dependencies, unprivileged, uses pure MoonBit `cid_router` with 4,096-slot 8-way 15s-TTL Initial/0-RTT affinity + zero-alloc `sockaddr` hashing);<br>2. `--dispatch=ebpf` (zero-hop Linux kernel `SO_ATTACH_REUSEPORT_EBPF` steering wired directly into `cmd/lunacast` via `driver/ebpf_reuseport.c` raw `bpf()` syscall + abstract Unix `SCM_RIGHTS` socket registration, zero `-lbpf` runtime dependency; supports `--ebpf-fallback=true` to fall back to `pure` on unprivileged hosts) | `--dispatch=pure` (pure MoonBit user-space `cid_router` with isomorphic CID decoding) | `--dispatch=pure` (shares the exact same pure MoonBit `cid_router`) |
| **Single-Core Minimal Mode** | `workers = 1` binds UDP directly (0 dispatch hops) | `workers = 1` binds UDP directly (0 dispatch hops) | `workers = 1` binds UDP directly (0 dispatch hops) |
| **Intra-Node Inter-Worker Link** | `127.0.0.1` Loopback TCP (32B fixed pass-through) | `127.0.0.1` Loopback TCP (32B fixed pass-through) | `127.0.0.1` Loopback TCP (32B fixed pass-through) |

---

### 5.3 Public QUIC listeners

`driver.run_server_transport` selects one engine at startup. The worker consumes `QuicPeer` events, opens streams, sends datagrams, samples congestion and feeds the relay pacer. All engines share the MoonBit WebTransport, MOQT, authentication and SFU logic. The MoonQUIC adapter wraps the existing UDP endpoint. Optional [Linux plugins](./quic-engines.md) own their sockets and TLS contexts. Routing CIDs, proxy envelopes, eBPF dispatch, native clients and the mTLS mesh still use MoonQUIC.

The plugin ABI uses listener-local connection keys and QUIC stream IDs. Callbacks enter the bridge synchronously during polling. The bridge copies borrowed data on the event-loop thread and limits each batch to 32 MiB. Overflow closes the affected connections. A peer cancelling a media stream releases its pacer slot. Unacknowledged-byte visibility varies by backend, so compare receiver delivery alongside queue counters. Plugin buffers and worker threads add to the core memory and CPU budgets.

## 6. Core Protocol Specifications (2026 IETF Baseline)

### 6.1 `webtransport_h3` (Browser Ingress, Independently Publishable)
- Targets **`draft-ietf-webtrans-http3-17`** on top of `moonbitstack/moonhttp/http3` while keeping backward compatibility with shipped Chrome drafts:
  - Advertises `QPACK_MAX_TABLE_CAPACITY (0x01) = 0`, `QPACK_BLOCKED_STREAMS (0x07) = 0`, `ENABLE_CONNECT_PROTOCOL (0x08) = 1`, `H3_DATAGRAM (0x33) = 1`, **`SETTINGS_WT_ENABLED (0x20b8933b) = 1`**, plus legacy draft settings (`0x2b603742 = 1`, `0xc671706a`, `0x14e9cd29`) bounded by `max_sessions`;
  - Accepts both `:protocol = "webtransport-h3"` (draft-17) and `"webtransport"` (Chrome compatibility), negotiates RFC 9651 `wt-available-protocols` / `wt-protocol`, defers `CONNECT` until client `SETTINGS` arrive (§7.1), enforces **`max_sessions = 1` by default** when WT flow control stays unnegotiated (§5.1, resetting excess requests with `H3_REQUEST_REJECTED`), checks `Origin` allowlists (`403`), rejects malformed/duplicate/out-of-order pseudo-headers and non-zero QPACK encoder instructions, and validates `session_id % 4 == 0`;
  - Implements §4.4 bidirectional error-code mapping (`wt_app_code_to_h3` / `h3_code_to_wt_app`), strict `CLOSE_WEBTRANSPORT_SESSION (0x2843)` UTF-8 / `<= 1024 B` / post-close framing checks, `DRAIN_WEBTRANSPORT_SESSION (0x78ae)`, terminal connection error isolation, and a 64-slot direct stream fast table.
- Demultiplexing: `0x54` (WT uni stream) and `0x41` (WT bidi stream) bind to their session slot upon reading `session_id`, then **bypass HTTP/3 framing directly into the `moqt` hot path**; HTTP/3 datagrams strip `quarter_stream_id` and pass straight through.
- **Underlying Transport Limitation**: `moonquic` does not yet implement the QUIC `RESET_STREAM_AT` transport parameter or frame required by draft-17 §4.4; stream resets currently fall back to standard QUIC `RESET_STREAM`.

### 6.2 `moqt` (`draft-ietf-moq-transport-23`, `supported_targets = "all"` Shared Core)
- **Four-Lane Stream Model**:
  1. Unidirectional Session Control Streams (1 per peer): begins with `SETUP (0x2F00)` + Setup Options, followed only by `GOAWAY` (draft-23 removed `MAX_REQUEST_ID`; QUIC `MAX_STREAMS` bounds request concurrency); FIN or reset closes the session with `CLOSED_CONTROL_STREAM`;
  2. Per-Request Bidirectional Streams: each `SUBSCRIBE`, `PUBLISH`, `FETCH`, `TRACK_STATUS`, `PUBLISH_NAMESPACE`, `SUBSCRIBE_NAMESPACE (0x50)`, or `SUBSCRIBE_TRACKS (0x51)` owns a bidi stream; responses (`SUBSCRIBE_OK` / `REQUEST_OK` / `REQUEST_ERROR`) carry no Request ID, `REQUEST_UPDATE` consumes a new one, and each direction closes independently (FIN completes, reset cancels);
  3. Subgroup / Fetch Unidirectional Data Streams: `SUBGROUP_HEADER` (`0b0XX1XXXX`: `0x01` Properties, `0x06` Subgroup ID Mode, `0x08` End of Group, `0x20` Default Priority, `0x40` First Object), `FETCH_HEADER (0x05)` with Serialization Flags, padding `0x132B3E28`; unknown types, mode `0b11`, or values `>= 128` close with `INVALID_STREAM_HEADER`;
  4. Object Datagrams: `0x01` Properties, `0x02` End of Group, `0x04` Zero Object ID, `0x08` Default Priority, `0x20` Status; bit 4 or unknown bits close with `INVALID_STREAM_HEADER`; the session discards padding datagrams `0x132B3E29`.
- **Incremental Streaming Decoder & Token Auth**: encodes and decodes `draft-23` §8.1 `vi64` integers (1..9 bytes, full 64-bit range), enforces `AUTHORIZATION_TOKEN` Token Alias caching (`MAX_AUTH_TOKEN_CACHE_SIZE`, `0x13/0x14/0x16/0x17/0x18`), supports `FILL_PARAMETERS (0x23)` Fill Fetch Streams, buffers pipelined pre-`SETUP` request streams within a hard cap (§6.3), and delivers zero-copy `ObjectChunk` pieces straight from each `StreamData` chunk without payload reassembly (at most `max_object_properties + 64` header bytes per stream).

### 6.3 `loc` + `msf` + `sframe` (Zero-Decryption Media Awareness, Standard Room Catalog & RFC 9605 E2EE)
- **LOC Public Properties (`draft-ietf-moq-loc-05`)**: read-only hot-path scan populates `LocFastMeta`:
  - `0x09` `Video Frame Marking` (1..4 bytes, RFC 9626 `I`/`D`/`B`/`TID`/`LID`/`TL0PICIDX`) drives **Level 1 discardable/temporal-layer frame dropping** and **glitch-free keyframe switching**;
  - `0x0C` `Audio Level` (VAD + dBov) enables Top-N active speaker detection **without decrypting E2EE payloads**;
  - `0x08` Timescale, `0x0B` Immutable Properties, `0x0D`/`0x0F` Video/Audio Config, `0x10` Timestamp (`timestamp_us`), and `0x11` Codec String pass through verbatim.
- **Two-Level Congestion Shedding (`PeerPacer`)**:
  - **Level 0 (normal)** respects subscriber and publisher priority. When priorities tie across tracks with deadlines, audio comes first, followed by the newest video group’s base-layer keyframe. A subscription retains its requested group order.
  - **Level 1 (Mild Congestion)**: skips `Discardable=1` / higher `TID` non-reference frames without stalling the GOP or causing decoder artifacts (rotating any open Subgroup stream with `FIRST_OBJECT=0` per `draft-23` §11.3.2);
  - **Level 2 (severe congestion)** checks elapsed stall time and queue pressure before resetting an older video group after a new keyframe arrives. At 75% queue occupancy the pacer targets old groups with queued data. The default hard cap remains 128 KiB per peer. Eviction sends `RESET_STREAM(DELIVERY_TIMEOUT)` and prevents reopening the evicted group.
  - **Fragment flow control** pauses writes at the default 20 KiB per-stream watermark pending ACKs. An older group with available credit and no explicit delivery timeout can wait up to four stall intervals (1,800 ms by default) without ACK progress while awaiting or draining a continuation. Partial ACKs refresh only this timer. A fragment that exhausts credit or completes the object starts the normal interval. Queue age and explicit deadlines are checked independently. Continuations must match a live stream, its object and the next byte offset.
  - **Live delivery** applies subscription deadlines to time queued at the relay. Enqueue and poll both check expiration. When part of an audio or data object expires, the pacer drops its remaining fragments and resets the old stream before continuing when required. An upstream FIN leaves the deadline in force. A zero timeout retains existing backpressure behavior.
- **Native publishing** in the CLI, recorder replay and RTMP gateway calls `wait_publish_slot` before each one-object unidirectional stream and pumps QUIC while waiting. NewReno limits the stream sequence span using the smaller of the congestion window and paced bytes in one minimum RTT. BBR counts active streams against the total byte budget and releases slots on out-of-order ACKs. Both round up to whole objects and add a spare slot, with a hard span limit of 24. During PTO backoff only an empty backlog admits a write.
- **MoonQUIC BBR under loss** limits startup window growth to newly acknowledged bytes. An isolated loss does not end startup. Small control exchanges that empty the flight do not count toward the three rounds of bandwidth growth below 25%. An underfilled high-gain probe can run for one extra minimum RTT without loss. Persistent congestion still reduces the window to its floor. After a long idle period with no data in flight, a fresh sample replaces the expired minimum RTT and delivery sampling excludes the idle time.
- **BBR loss recovery** uses the same reordering allowance on ACKs and timer ticks. Once a later packet is acknowledged, the sender can queue the missing data at its time threshold without waiting for a PTO. Only a consecutive loss interval can trigger persistent congestion. After a collapse, BBR holds the four-packet probe for at least 200 ms and waits for an RTT sample. It then restarts delivery sampling in Startup, excluding the probe and idle time.
- **Recovery pacing** applies only during the unit-gain phase of ProbeBW. At the end of a delivery interval up to two minimum RTTs long, add the measured loss rate for the next interval, capped at one eighth of the delivered rate. This requires delivery of at least 75% of the estimated bandwidth, lost bytes at most half of delivered bytes, and a nonempty flight of at most 1.5 BDP. An RTT sample above 1.5 times the minimum cancels the supplement. It does not increase the congestion window.
- **QUIC scheduling** gives each connection one datagram per turn and checks for newly available peers on subsequent polls. ACK frames carry the latest complete ranges fitting 48 bytes. The receiver retains its full duplicate history. Native BBR clients cap receive waits at the next pacing deadline, rounded up to milliseconds.
- **Native receive scheduling** processes up to 16 datagrams per turn. After the first read, the rest share a one-millisecond budget capped by the next BBR pacing deadline. A successful read is handled inside the timeout task. High-throughput clients align MOQT with the advertised 128 unidirectional QUIC streams. Default clients keep the 64-stream MOQT limit. Partial payloads share a 256 MiB budget, grow on demand above 64 KiB and transfer their completed buffer to the receiver.
- **SFrame authentication** reuses expanded AES keys, GCM or HMAC state and the static metadata prefix per stream. Each frame binds its own header, group, object and keyframe flag. The receiver admits a new cache entry and advances its replay window only after authenticating the frame.
- **Large AES-GCM frames** use a four-block AES counter path with scratch space shared within the batch. MoonCrypt supplies key expansion, counter construction and tag verification. MoonQUIC separately prepares the built-in AES packet and header protection ciphers per 1-RTT direction, and binds them to the actual keys after each update.
- **BBR after setup** excludes an idle interval from the first media sample. A ProbeRTT that interrupts Startup resumes bandwidth discovery after the probe. A connection that has found its bandwidth returns to ProbeBW. Following MsQuic’s round tracking, MoonQUIC recovers the send time of the largest newly acknowledged packet from its raw RTT. A plateau counts again when feedback proves that later data arrived. If an ACK-only packet masks the latest RTT sample, acknowledged bytes beyond the previous flight provide that evidence. Losses never advance this byte counter.
- **BBR recovery** uses the measured loss rate only in busy ProbeBW rounds at unit gain. The extra pacing rate is bounded by one eighth of delivery in the first round and one fifth in consecutive qualifying rounds. RTT inflation cancels the allowance. A periodic ProbeRTT from ProbeBW fixes its window at half the smaller of estimated BDP and pre-ACK flight, with a four-datagram floor. Startup and persistent congestion probes retain the floor.
- **Late acknowledgments** settle reliable frames on the first valid ACK for any copy. Each sender retains at most 64 loss receipts for two base PTOs, capped at two seconds, and clears them on migration. With evidence of spurious loss, BBR adapts its packet threshold to the observed gap for 16 smoothed RTTs. The cap is 16 packets for small flights and up to one third of the in-flight datagrams for large flights, bounded by 32. The separate loss timer still allows for RTT variation. Late ACKs do not free flight bytes twice or update the RTT.
- **Server unidirectional stream credit** comes from the peer’s `initial_max_streams_uni` and increasing `MAX_STREAMS` grants. Streams above the limit wait at the sender without spending connection byte credit. Retransmissions on existing streams, bidirectional streams and control frames can still proceed.
- **BBR publisher byte budgets** in `publish_credit` distinguish bytes waiting for first transmission from all unacknowledged bytes. The pre-write queue threshold is a quarter of the congestion window, capped at 5 ms of paced bytes when the rate is known. The total threshold adds this reserve to the congestion window. A whole object can cross a threshold. QUIC still enforces congestion control, pacing and peer flow control on transmission. Client `MoqtClientConfig::new(..., quic_cc=Bbr)` and public server `--quic-cc=bbr` settings are independent. Both default to NewReno.
- **Partial acknowledgments** release limited BBR stream credit when only small retransmissions remain. Every unacknowledged byte still counts. The oldest-to-newest stream span stays at most 24, including holes. The fan-out benchmark attributes each blocked pump interval to one limit, so the reported wait times can be summed.
- **SFU base-layer probing on idle BBR connections** applies only to one video track whose layers use that same track, with no audio reservation. Sparse traffic can leave the pacing estimate too low to generate new samples. With no data in flight or PTO backoff, the allocator may resume the base layer if the window and RTT estimate fits it within the JWT cap. Upgrade headroom and cooldown still apply.
- **End of publishing** uses a monotonic clock for `--hold-ms`. CLI publish and recorder replay keep pumping QUIC for the hold duration, then allow up to 15 additional seconds for unacknowledged media before sending `PUBLISH_DONE`. A transport ACK confirms receipt by the peer only.
- **Browser live subscriptions** use `subscribeTrack(..., {deliveryTimeoutMs})` with the new `lunacast_client_subscribe_live` export. The default of 0 keeps the original ABI path. Meetings request 200 ms for audio and 500 ms for video and screen sharing. Independent object streams in the same group use distinct subgroup IDs. Each remote video track reorders frames by SFrame KID and group. By default it waits up to 200 ms for a new group’s keyframe and 120 ms for a gap in the active group, bounded by 8 frames or 512 KiB. A dropped frame in the active group preserves later groups on the same track and key.
- **Meeting continuity** starts subscriptions after both SETUP messages. Audio reordering buffers at most five packets or 24 KiB for 60 ms. After a late reference or a gap timeout, a video track allows up to 12 frames and 320 ms per gap for four seconds. The 512 KiB cap remains in force. Late authenticated deltas can arrive before their keyframe. Only the decoder receives them, within a 480 ms lateness budget. Camera GOPs span at most 12 encoded frames at the configured bitrate. The output test counts queued PCM and canvas draws separately from decoder callbacks.
- **MSF Catalog (`draft-ietf-moq-msf-02`)**: supports independent catalogs (`version: "draft-02"`), `MSF_COMPRESSION (0x78)` GZIP framing, `deltaUpdate` operations (`add` / `remove` / `clone` / `update`), and standard `encryptionScheme: "sframe"` + mandatory `cipherSuite` metadata; aggregates room track `["lunacast", "v1", "room", room_id]` / `"catalog"` (JSON, `packaging: "loc"`, `renderGroup` for A/V sync, `altGroup` for simulcast renditions isolated between cleartext and `*-sframe` tracks and switching seamlessly on `Independent=1` group boundaries). Cross-worker Simulcast `altGroup` discovery reads either the local `RoomManager` or the worker's cached room catalog (memoized per `group_id`); native subscribers without a room catalog fall back to single-track temporal SVC.
- **Cross-Target Wasm-GC SDK (`wasm_sdk`, Done), RFC 9605 `sframe` Core & Zero-Bundler `web/` Demo**: compiles `moqt` + `loc` + `msf` + 500 ppm `SlewClock` / `SharedSyncPlayhead` / `LunaClient` (§8.8 confirmed Token Alias FSM + `on_stream_reset` quota recovery) into a zero-import `foreign_library` binary (`web/lunacast_wasm.wasm`, ~276 KiB via `scripts/build_web_wasm.sh`) driving `web/` over WebTransport (auto `/certificate.sha256` + WebSocket `QMUX-v1` fallback), Annex-B WebCodecs, and bit-isomorphic **RFC 9605 (`SFrame`) + RFC 10079** media E2EE (`sframe/` Sans-I/O package & `web/e2ee_crypto.js` zero-dependency WebCrypto stack with canonical variable-length headers, HKDF key derivation/ratcheting, 64-bit `KID`s, and per-publisher 128-frame sliding anti-replay windows).

---

## 7. Bare-Metal, Multi-VM & Kubernetes Production Rules

1. **Kubernetes Zero-Conntrack & Zero-CFS-Throttle Rules**:
   - Deploy as a `DaemonSet` or anti-affinity `StatefulSet` with **`hostNetwork: true`** and `dnsPolicy: ClusterFirstWithHostNet` (or Cilium eBPF kube-proxy replacement with `externalTrafficPolicy: Local`) to bypass iptables/IPVS UDP conntrack bottlenecks;
   - **Never configure tight CPU `limits`** that induce Linux CFS throttling pauses; use `requests.cpu` with dedicated cores / Static CPU Manager for deterministic low jitter.
2. **Zero-Downtime Rolling Upgrades (Make-Before-Break Graceful Drain)**:
   - Configure `PodDisruptionBudget`, `service-headless.yaml`, dynamic `--node-id-from-hostname` / `LUNACAST_NODE_ID` identity, split `/livez` + `/readyz` (`503` while draining), and generous `terminationGracePeriodSeconds`;
   - On `SIGTERM`, Worker 0 marks the node `Draining` in `ClusterDirectory` (halting new Initial traffic) and all workers emit MOQT **`GOAWAY(new_session_uri)`** plus WebTransport **`DRAIN_WEBTRANSPORT_SESSION (0x78ae)`**, surfacing `SessionDraining` events so clients can reconnect to a healthy node before closing.
3. **Bare-Metal / Multi-VM Hybrid Meshes**:
   - Split dual advertised endpoints: `--public-uri` (`public_uri`, external client ingress URI) and `--mesh-advertise` (`mesh_advertise` / `NodeRecord.mesh_addr`, private high-speed inter-node cascading);
   - `ClusterDirectory` (Seam 5) ships four zero-third-party-dependency adapters (`EtcdDirectory`, `RedisDirectory`, `StaticGossipDirectory` 256-bit `HMAC-SHA256`, and `StandaloneDirectory`) replicating both namespace routes and cluster-wide governance policies (room-scoped `"room/<room_id>/<uid>"` Max-Semilattice `SubjectRevocation` kick generations surviving node restarts without affecting same-named `uid`s in other rooms, surfacing `503` / `cluster_synced: false` on directory publish failure + LWW `TrackMuteRecord` including `@role:<role>` wildcards).

---

## 8. Compact Repository Layout

The Git submodule fixes the revision of [websprit/moonquic](https://github.com/websprit/moonquic). Both the fork and upstream use the name `moonbitstack/moonquic` and version 0.4.2. The package boundary check verifies that MoonBit resolves the local source. Run `git submodule update --init --recursive` after a revision change and `git submodule status vendor/moonquic` to inspect the checkout. The fork includes [PTO acknowledgment handling](https://github.com/moonbitstack/moonquic/pull/1) and [BBR timing fixes](https://github.com/moonbitstack/moonquic/pull/2).

```text
LunaCast/
├── moon.mod                          # websprit/lunacast (Apache-2.0)
├── moon.work                         # Selects the local MoonQUIC module
├── vendor/moonquic/                  # Pinned Git submodule
├── Dockerfile                        # Multi-stage non-root (UID 10001) production container build
├── AGENTS.md                         # Repository engineering & package-boundary rules
├── .github/workflows/ci.yml          # Linux + macOS CI (boundaries, fmt, mbti, eBPF, Chrome E2E, cluster soak)
├── .githooks/                        # Local pre-commit guard (boundaries + dual-target check + fmt + info)
├── docs/
│   ├── architecture.{md,zh-CN.md}    # Architecture blueprint (English & Simplified Chinese)
│   ├── meeting-guide.{md,zh-CN.md}   # Video meeting usage, LAN testing & production deployment guide
│   └── performance.{md,zh-CN.md}     # Benchmarks, K8s/Chrome stress results & tuning guide
├── bpf/                              # Done (isomorphism + libbpf verifier): Optional Linux --dispatch=ebpf accelerator
│   ├── cid_reuseport.c               # Linux SO_ATTACH_REUSEPORT_EBPF two-level CID router + clang selftest
│   ├── ebpf_attach_check.c           # Linux libbpf ELF/BTF schema & live SO_ATTACH_REUSEPORT_EBPF verifier
│   └── Makefile
├── deploy/                           # Done: Production deployment manifests (verified by scripts/check_deploy_manifests.py)
│   ├── helm/lunacast/                # Standard Helm Chart (DaemonSet/StatefulSet, SFU/Relay, Recorder, RTMP Ingest, Monitoring)
│   ├── grafana/                      # Ready-to-import Grafana Dashboard (lunacast-overview.json, 26 Prometheus metrics)
│   ├── k8s/                          # hostNetwork + PDB + Graceful Drain manifests + monitoring/{servicemonitor,prometheusrule}.yaml
│   ├── systemd/                      # Linux bare-metal / VM units and sysctl UDP tuning
│   └── windows/                      # Post-MVP extension slot: Windows Server service templates
├── cid/                              # Done: Private two-level 8B routing CID codec (32-bit Nonce, v1/v2 0-RTT, Native + Wasm)
├── webtransport_h3/                  # Done: L2b WebTransport over HTTP/3 (draft-17 + dynamic flow-control credits, Native + Wasm)
├── moqt/                             # Done: L3 draft-23 Sans-I/O core (vi64, Range Filters 0x25-0x29, pre-SETUP buffer, Native + Wasm)
│   ├── wire/                         # Control messages / Range Filters / Subgroup + Fetch readers / datagrams
│   └── session/                      # Control, request and data stream state machine, TrackAlias, bounded buffers
├── loc/                              # Done: L4.5 draft-ietf-moq-loc-05 #valtype LocFastMeta + Private Properties 0x0A (Native + Wasm)
├── msf/                              # Done: L4.5 draft-ietf-moq-msf-02 catalog, validator, event/mediatimeline & aggregation (Native + Wasm)
├── sframe/                           # Done: L4.5 RFC 9605 + RFC 10079 SFrame & moq-secure-objects E2EE codec (Native + Wasm)
├── relay/                            # Done: L4 SlotMap / NamespaceTrie / TrackCache / PeerPacer (SVC LID+TID) / Range Filters / RelayEngine (Native + Wasm)
├── driver/                           # Done: L0 Decoupled RX/TX UDP driver, mTLS 1.3, 16B HMAC proxy envelope, strict CSPRNG, P-256 certs
├── cluster/                          # Done: Seam 5 ClusterDirectory (etcd / redis / gossip / standalone + LO/LS + HopPath + Epoch Fencing)
├── client/                           # Done: Layer 2 production Native QUIC/MOQT client + Len32/AnnexB/Line framing + SFrame + Barge-In Reset
├── archive/                          # Done: Layer 2 lossless .moqa archiver, ISO BMFF CMAF fMP4 muxer & post-DNS/IPv6 SSRF-hardened S3 SigV4
├── rtmp/                             # Done: Layer 2 pure MoonBit RTMP 1.0 / Enhanced RTMP chunk stream, AMF0 & FLV H.264/H.265/AAC-LC/Opus demuxer
├── ffi/                              # Done: Pure synchronous C ABI core (`liblunacast_core.{a,so,dylib}`, zero async runtime deps)
├── sdk/                              # Done: Polyglot SDKs (`sdk/python/` asyncio sidecar + ctypes; `sdk/ts/` `@lunacast/client`)
├── cascade/                          # Done: L2 32B Loopback TCP + pure CID router + L3 Raw QUIC mTLS cascade
├── server/                           # Done: Dual-stack ActivePeerConn, JWT AuthVerifier (`e2ee-ctrl` admin guard), WS QMUX-v1, Room/Agent Dispatch, 3-tier `cascade_tree`, Supervisor
├── testkit/                          # Done: Thin test harness over `client/` (isolated from production closure)
├── sfu/                              # Done: L5 Sans-I/O ActiveSpeaker / Dynacast / Allocator / SimulcastSwitcher / RoomManager (Native + Wasm)
├── wasm_sdk/                         # Done: Cross-target Wasm-GC foreign_library SDK (LunaClient + EventTimeline + Barge-In -> web/lunacast_wasm.wasm)
├── cmd/
│   ├── lunacast/                     # Done: Core server binary (--role=worker|router|standalone, --server-mode=sfu|relay, 'lunacast token')
│   ├── lunacast-cli/                 # Done: Production MOQT pipeline CLI (publish / subscribe / fetch --from-ms / probe / agent-stdio)
│   ├── lunacast-recorder/            # Done: Compliance recorder (.moqa/CMAF/S3/0600) & VOD/DVR replay binary
│   └── lunacast-rtmp-ingest/         # Done: Zero-transcode OBS RTMP/RTMPS -> MOQT ingest gateway
├── examples/                         # Done: Runnable E2E scripts (01 JWT room .. 05 AI Voice Agent .. 06 OBS RTMP + Recorder DVR)
├── bench/
│   ├── phase1_probe/                 # Done: Phase 1 transport & crypto throughput probe
│   ├── phase2_udp_bench/             # Done: Phase 2 single-core / 2-proc UDP throughput benchmark
│   ├── phase4_relay_bench/           # Done: Phase 4 1-to-100 fan-out latency, 1000-peer RSS, and 64 MiB cap soak benchmark
│   ├── wt_echo/                      # Done: Phase 2 WebTransport over HTTP/3 echo + Chrome E2E harness
│   ├── lunacast_bench/               # Done: Automated multi-connection port-migration, live QUIC RSS & netem load bot
│   └── udp_netem_proxy/              # Done: Rootless deterministic UDP packet loss/RTT/jitter/reorder proxy
├── scripts/
│   ├── check_package_boundaries.py   # Machine-checked 30-package DAG & 5-way binary closure / Sans-I/O boundary guard
│   ├── check_deploy_manifests.py     # Machine-checked K8s / Helm / Grafana / Alerts / systemd / Windows contract verifier
│   ├── check_protocol_matrix.py      # Machine-checked protocol matrix & regex-bound test verifier
│   ├── build_web_wasm.sh             # Builds zero-import Wasm-GC SDK -> web/lunacast_wasm.wasm
│   ├── build_ffi.sh                  # Builds static & shared `liblunacast_core` + runs C ABI smoke tests
│   ├── e2e_chrome_webtransport.py    # Zero-dep CDP pipe driver for headless Chrome WebTransport + MOQT-23 E2E
│   ├── e2e_chrome_meeting.py         # Multi-party LAN HTTPS Chrome meeting E2E (WT <-> WSS, screen share, TLS hot-reload)
│   ├── interop_phase2_chrome.sh      # Reproducible headless Chrome WebTransport + MOQT-23 + DRAIN/GOAWAY suite
│   ├── bench_phase2_udp.sh           # Reproducible multi-run Phase 2 UDP throughput benchmark harness
│   ├── bench_phase4_relay.sh         # Reproducible Phase 4 1-to-100 latency, OS RSS, and zero-leak soak harness
│   ├── bench_phase5_cluster.sh       # Reproducible Phase 5 4-Worker SIGKILL + port migration + 100-conn live QUIC RSS harness
│   ├── bench_netem_matrix.sh         # Reproducible weak-network impairment matrix (loss/RTT/reorder x SFrame OFF/ON)
│   ├── bench_chaos_k8s.sh            # Stage 8 4-scenario chaos & soak suite (3-tier SIGKILL, netem E2EE soak, isolation, Helm/K8s)
│   └── interop_phase5_imquic.sh      # Reproducible cross-stack MOQT draft-23 interop suite against meetecho/imquic
└── web/                              # Done: Zero-bundler meeting.html (REC + E2EE) + watch.html (AAC-LC/Opus) + AudioWorklet + lunacast_wasm.wasm
```

---

## 9. Quantitative Performance & Delivery Gates (Go / No-Go)

Every phase must pass both functional and hard performance/memory thresholds before advancing:

| Phase | Core Deliverables | Functional + Performance / Memory Gate |
| --- | --- | --- |
| **Phase 1 (Done)** | Dependency audit + `bench/phase1_probe` | Pure MoonBit `ChaCha20` **1.12 Gbps**, full QUIC stack **671 Mbps**, Datagram & `RESET_STREAM` verified ✅ |
| **Phase 2 (Done)** | `driver` + `cid` + `webtransport_h3` (`draft-17` + Chrome compat) + `bench/wt_echo` + `scripts/{bench_phase2_udp.sh,interop_phase2_chrome.sh}` | 1. Reproducible 3-run `scripts/bench_phase2_udp.sh` (Apple M4 Pro, Darwin arm64, 2-proc loopback, 1280B MTU, ChaCha20, `high_throughput` profile): **min 351.57 / median 358.22 / max 392.01 Mbps**, clearing the $\ge 350$ Mbps gate ✅;<br>2. 50,000 mutated CID packets + 20,000 mutated WebTransport/H3 streams pass with 0 panics; strict CSPRNG, safe default windows (`256 KiB` / `64 KiB`), Origin check, strict `WtWireError` session-ID check, and `draft-17` SETTINGS/CLOSE rules active ✅;<br>3. Automated headless Chrome `scripts/interop_phase2_chrome.sh` (`--remote-debugging-pipe`) passes handshake, 4 KiB Bidi/Uni echo, 64-stream burst (`> 32` quota recycle), Datagram, server Bidi (`sid=1`), `CLOSE` Capsule, plus live `"moqt-23"` pub/sub & `wt.draining` + `GOAWAY` ✅ (`moonquic` `RESET_STREAM_AT` remains upstream-optional) |
| **Phase 3 (Done)** | `moqt/{wire,session}` (`draft-23`) + `loc` + `msf` + `.github/workflows/ci.yml` | 1. Native and Wasm-GC builds and tests green under `--deny-warn` and `moon fix`, backed by automated Linux (`ubuntu-latest`) + macOS (`macos-15`) GitHub Actions CI ✅ (Windows slot reserved post-MVP);<br>2. Data readers deliver zero-copy `#valtype ObjectChunk` without payload reassembly, and Phase 4 C codegen audit confirms 0 `moonbit_malloc` calls on steady-state forwarding ✅;<br>3. Full `draft-23` §8.1 `vi64` Table 4 vectors, 100,000 mutated wire inputs, 20,000 session ops (0 panics), plus live cross-stack MOQT `draft-23` interop against both `meetecho/imquic` (Raw QUIC 7/7 + WebTransport 7/7) and headless Google Chrome ✅ |
| **Phase 4 (Done)** | `relay` (`SlotMap` / `NamespaceTrie` / `TrackCache` / `PeerPacer` / `RelayEngine`) + `bench/phase4_relay_bench` + `scripts/bench_phase4_relay.sh` | 1. Reproducible `scripts/bench_phase4_relay.sh` (Apple M4 Pro, 1-to-100 x 4 KiB LOC objects, 300k deliveries/run): **P50 `56.2~90.4 us`, P99 `158.2~183.0 us`** (`< 1 ms` gate by ~6x) at `33.8~52.8 Gbps` zero-copy fan-out with **0 steady-state `moonbit_malloc` calls**; OS Max RSS delta **`5.89 KiB / peer`** (L4), **`16.13 KiB / conn`** (Sans-I/O stack), and **`~52~57 KiB / live UDP QUIC conn`** (`< 64 KiB` gate) ✅;<br>2. 20% packet-loss slow peer triggers Level 1 (`Discardable`/high-`TID` skip with §11.3.2 Subgroup reset+reopen) and Level 2 (`RESET_STREAM(DELIVERY_TIMEOUT=0x2)`) under the `128 KiB` queue cap, keeping 100% audio survival and 0 drops on healthy peers ✅;<br>3. 54,000 distinct 4 KiB frames stay under the 64 MiB cap via $O(1)$ intrusive LRU (`66,947,136 B <= 67,108,864 B`), and `soak-wallclock` (`SOAK_SECONDS` configurable up to 1800s) verifies peer churn + congestion resets + full teardown `post_teardown_bytes = 0` ✅ |
| **Phase 5 (Done)** | `cluster` + `cascade` + `server` + `testkit` + `cmd/lunacast` + `bench/lunacast_bench` + `bpf/{cid_reuseport.c,ebpf_attach_check.c}` + `scripts/*` | 1. **Zero-TOCTOU Multi-Process Mode (`--workers=4 --dispatch=pure`)**: workers self-bind `:0` and authenticate via `loop_op_worker_ready`, ban plaintext CLI secrets (0 secrets in `argv` or `.mbti`), authenticate UDP proxy envelopes with 16B full-payload HMAC-SHA256, export Prometheus `0.0.4` `/metrics`, and survive **mid-flight Group-10 `SIGKILL (-9)`** on Worker 3 + **18 live UDP port migrations** with 0 drops across all 6/6 surviving subscribers (`198` objects); 100 live UDP QUIC sessions consume **`~57 KiB / conn`** (`< 64 KiB` gate) ✅;<br>2. **Cross-Stack MOQT `draft-23` Interop (`meetecho/imquic` C/`picoquic` + Headless Chrome)**: passes **7/7 Raw QUIC** + **7/7 WebTransport** `moq-interop-runner` cases, Subgroup/Datagram/WT-QUIC bridge, 4-Worker pub/sub, `TrackStatus(LARGEST_OBJECT)`, cross-node `SUBSCRIBE_NAMESPACE` discovery, and Chrome `wt.draining` + `GOAWAY` ✅;<br>3. **Cluster Directory, Zero-Shared-Key mTLS, Split Roles & eBPF Verifier**: all 4 adapters (`etcd`, `Redis`, `StaticGossip` 64-slot anti-replay, `Standalone`) + 3-node Raw QUIC mTLS 1.3 cascade + split `--role=router`/`worker` + 19-package guard pass Native (**131/131**) & Wasm-GC (**84/84**) suites under `--deny-warn` & `moon fix` ✅; `bpf/ebpf_attach_check.c` validates ELF/BTF schema in Linux CI and live `SO_ATTACH_REUSEPORT_EBPF` 4-worker steering on `CAP_BPF` hosts ✅ |
| **Phase 6 (Done)** | `sfu` + `sframe` + `wasm_sdk` (`foreign_library` -> `web/lunacast_wasm.wasm`) + `web/` + `deploy/{k8s,systemd,windows}` + Stage A/B protocol, JWT auth, DX/WebSocket `QMUX-v1`, L3 failover & Room Admin/Webhooks | 1. **22-package boundary guard (11 Sans-I/O + 11 Native)**, `check_deploy_manifests.py` (9 K8s YAML + systemd + Windows CLI/env/kustomize contract, dynamic `node-id`, zero `limits.cpu`, zero CLI secrets), `--deny-warn`, `moon fmt`, `wc -l <= 1,000`, RFC 9605 Appendix C.1/C.2/C.3 official test vectors, and dual-target Native + Wasm-GC test suites all green ✅;<br>2. Headless Chrome 3-suite E2E (`scripts/interop_phase2_chrome.sh`) instantiates the real ~237 KiB zero-import `web/lunacast_wasm.wasm` binary via `WebAssembly.instantiateStreaming`, passing live WebTransport + unified WebSocket `QMUX-v1` cross-transport fan-out, rendezvous-woken MSF Room Catalog decoding, LOC-05 keyframe round-trip, and 500 ppm `SlewClock` scheduling, alongside live 100ms-wired `WorkerRuntime` SFU schedulers (LOC `ActiveSpeakerObserver`, `DynacastController`, `moonquic` `PeerBandwidthAllocator`, `SimulcastSwitcher`), JWT + §8.8 Token Alias FSM, 3-node L3 auto-failover, cluster-wide `/kick` & data-plane `/mute`, and SSRF-hardened domain-separated HMAC Webhooks ✅ |
| **Phase 7 (Done)** | Atomic `RelayEngine::rebind_subscription_track` + MSF `altGroup` multi-track Simulcast + `lunacast token` CLI + dual-rendition `web/` + `examples/` | 1. True multi-rendition MSF `altGroup` Simulcast (`video-180p` + `video-720p`) switches seamlessly on clean IDR keyframes (`Independent=1`) over a single subscriber `tx_alias`, with optional `--auto-room-catalog` synthesis ✅;<br>2. Built-in `lunacast token` CLI mints HS256/EdDSA room JWTs (zero CLI secrets, same-room catalog read grant), paired with dual-encoder Annex-B browser Simulcast + synthetic fallback and verified `examples/` ✅ |
| **Evolution Stages 1–4 (Done)** | Protocol matrix & 4-pkg Fuzz + SFrame dual-slot epoch rotation + E2EE hidden audio-level + LO/LS `hop_path`/cost/fencing + multi-tenant quotas/audit + `--server-mode=relay` + Plan B whole-node L2 Prometheus histograms + `bench/udp_netem_proxy` + Layer 2 `client/` + `cmd/lunacast-cli` | 1. Machine-checked `docs/protocol-matrix.json` (`check_protocol_matrix.py`), bit-identical MoonBit <-> WebCrypto epoch ratchet/PCS rotation, and E2EE hidden `0x0C` audio-level with local PCM speaking detection verified on live K8s 4-Worker eBPF ✅;<br>2. Backward-compatible `LO`/`LS` v2 cluster records, `Healthy > Draining` + `route_cost` + `hop_path` anti-loop selection, `node_epoch` fencing, and Admin `429` rate limit + redacted `[AUDIT]` JSON ✅;<br>3. Pure MoQ `--server-mode=relay` decoupling, monotonic PeerPacer drop counters + whole-node L2 `/metrics` aggregation across all `worker_slot="0..N-1"`, structured `--log-format=json`, rootless `scripts/bench_netem_matrix.sh`, and non-blocking Windows CI probe ✅;<br>4. 25-package DAG (`client/` decoupled from `cluster/`, `cmd/lunacast-cli` decoupled from `cmd/lunacast`), FFmpeg Annex-B/Len32/Line & SFrame pipe verified end-to-end via `client/client_e2e_test.mbt` & `scripts/test_cli_e2e.sh` ✅ |
| **v0.2 Stages 5–8 (Done)** | MOQT Range Filters (`0x25–0x29`) + `moq-secure-objects`/LOC `0x0A` + MSF Timelines + WT flow-control + SVC `LID+TID` + sync C ABI `ffi/` + Python/TS SDKs + Barge-In + `agent.dispatch` + `archive/` + `cmd/lunacast-recorder` + `rtmp/` + `cmd/lunacast-rtmp-ingest` + `server/cascade_tree.mbt` + `e2ee-ctrl` PCS + Grafana/Prometheus/Helm + `scripts/bench_chaos_k8s.sh` | 1. **30-package 4-layer DAG & 5-way binary closure isolation** (`cmd/lunacast` locked strictly to `{"cascade","server"}`), dual-target `--deny-warn` (`158/158` Wasm-GC, `280+/280+` Native), and zero production `.mbt > 1,000` lines ✅;<br>2. Standard `moq-secure-objects` + LOC `0x0A` golden vectors, `RESET_STREAM(CANCELLED=0x0)` AI Barge-In, pure sync `liblunacast_core.{a,so,dylib}`, Python sidecar `asyncio` SDK, `@lunacast/client` TS SDK, and HMAC-signed `agent.dispatch` ✅;<br>3. Compliance `lunacast-recorder` (`has_active_recorder` + `recording-status` MSF marker, `.moqa`, CMAF fMP4, S3 SigV4 post-DNS/IPv6 SSRF-hardened Multipart, `--from-ms` DVR seek) and zero-transcode `lunacast-rtmp-ingest` (RTMPS TLS, H.264/H.265/AAC-LC/Opus + `web/watch.html`) ✅;<br>4. 3-tier `Edge->Mid->Origin` `--cascade-reannounce` tree routing with anti-loop & holddown, admin-only `e2ee-ctrl` `lunacast.e2ee.epoch.v1` PCS coordinator, statically checked Grafana (26 metrics) + PrometheusRule + Helm Chart (`helm lint`/`template`), and 4-scenario `scripts/bench_chaos_k8s.sh` verified on live OrbStack K8s 4-Worker eBPF ✅ |
