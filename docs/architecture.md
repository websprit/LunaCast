# LunaCast High-Performance Distributed Architecture Blueprint (v0.2.14)

English | [简体中文](./architecture.zh-CN.md)

![LunaCast v0.2 Panoramic Architecture](./architecture-overview.svg)

> [!IMPORTANT]
> **Design goals**. Keep forwarding latency and memory use low, and separate I/O from protocol state.
> The implementation follows four principles.
> 1. **Protocol scope**. Use MOQT draft-23, MSF draft-02 and LOC draft-05.
> 2. **Forwarding**. Validate control messages separately, reuse the driver's per-connection event buffer and pass media via read-only slices.
> 3. **Memory budgets**. Target an RSS increase below 64 KiB per active connection, disable audio caching by default and bound the per-connection queue at 128 KiB.
> 4. **Native deployment**. LunaCast ships as a single binary for **Linux, macOS and Windows** on physical servers, virtual machines and Kubernetes.

### Native build profiles

The default server uses five project C files in `driver/` for socket helpers, UDP batching, packet protection acceleration, Linux eBPF and QUIC plugins. `moon run scripts/build_pure.mbtx` builds a separate server and CLI using the built-in MoonQUIC packet protection and async UDP sockets. It omits those C files and checks the resulting symbols with `nm`. Both builds use the Native runtime and the platform code in their dependencies. The portable build uses the socket library's canonical IPv6 representation, including its scope, which may allocate.

The default preserves native acceleration and plugin support. The portable profile trades those features for fewer project-specific build inputs. The `--dispatch=pure` flag chooses a user-space router at runtime. See the [build and interoperability guide](./build-and-interop.md).

---

## 1. Performance constraints and design choices

The following constraints shape the forwarding path. See the [performance report](./performance.md) for measurements and test conditions.

| Constraint | Effect on the runtime | Design choice |
| --- | --- | --- |
| **Single-threaded reference counting** | Short-lived heap objects add allocator and reference-counting work on the native event loop | Store `#valtype` descriptors inline and use dense `Int32` slot indices for hot-path lookups. |
| **Packet protection** | Each direction and key phase needs independent cipher state | MoonQUIC prefers `ChaCha20-Poly1305` in TLS 1.3. The server probes OpenSSL EVP at endpoint creation and uses the MoonBit implementation when acceleration is unavailable. |
| **UDP I/O** | Byte-by-byte copies and serial waits add work to each packet | The driver uses bulk copies or zero-copy `Bytes` views and batches UDP sends on supported Linux sockets. |
| **QUIC stream scheduling** | Large video bursts can fill transport buffers before the relay can prioritize audio | The relay limits outstanding writes per stream and applies two levels of congestion shedding using LOC metadata and stream resets. |
| **Process and worker overhead** | Each process consumes memory and same-node relaying adds IPC | One executable supplies the supervisor and all worker roles. Worker 0 handles directory coordination. Siblings exchange data over loopback TCP with authenticated 32-byte headers. |
| **Multi-core UDP routing** | Address changes can disrupt affinity with four-tuple hashing | Eight-byte routing CIDs encode the node and worker slot. Both builds support user-space dispatch. The default Linux build also supports eBPF. |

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
   - MOQT readers expose zero-copy `ObjectChunk` views. When metadata is needed, `loc` scans the properties in place to populate the `LocFastMeta` value with the timescale, timestamp, frame markings and audio level.
   - The fast path reads key-value pairs as `KvpView` values and carries a scalar accumulator through one immutable block. Error paths still allocate diagnostics. `scripts/check_loc_allocations.mbtx` checks six parser functions in the server and the same paths plus `extract_loc_configs` in the Native FFI build. It does not measure process RSS or total transport allocations.
   - Each connection reuses its converted `PeerEvent` batch and clears it after processing. MoonQUIC 0.4.2 still copies its own event array in `Session::take_events`. Subgroup headers reach the relay before object callbacks. Bidirectional control data is processed after unidirectional setup.
   - The relay writes the original `raw_props` and `payload` slices into each downstream subgroup stream without re-encoding properties for each subscriber.
4. **Zero String or `Map[Bytes, ...]` Lookups on the Hot Path**:
   - `FullTrackName` resolves once through `NamespaceTrie` during control-plane `PUBLISH` / `SUBSCRIBE` to assign generational handles **`TrackId(SlotKey)`** and **`PeerId(SlotKey)`**;
   - Once active, `track_alias -> TrackId` and subscriber lists inside `RelayEngine` operate over flat dense arrays (`SlotMap[T]` with 32-bit ABA generation tags) for $O(1)$, hash-free, cache-friendly access.
5. **Shared Read-Only `BytesView` + `#valtype` Descriptors**:
   ```moonbit
   ///| The generation counter guards against ABA when slots are reused.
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
| **Active connection footprint** | **`< 64 KiB` RSS increase per connection** | Phase 5 subtracts idle server RSS from RSS under load and divides by the subscriber count. The idle baseline includes the process-wide EVP provider when enabled. |
| **Audio track cache** | **`0 B` by default** | `--media-kind audio` sets `MAX_CACHE_DURATION=0` and the application-specific track property `0x3C01` with value `lunacast/audio`. Relays recognize the exact pair on publish and cascade hops. Older clients can still use names such as `audio`, `opus` and `mic`. |
| **Data track cache** | **1 MiB per track by default** | Explicit data publications use `0x3C01` (`lunacast/data`). An explicit lifetime overrides the 5 s default. The shared budget also applies. A zero lifetime disables replay. |
| **Video Track TrackCache** | **SFU default: current keyframe `Object 0` only (cap `512 KiB / track`, `525,312 B` incl. `1 KiB` header headroom); Broadcast mode configurable up to `1 MiB`** | Retain only the latest keyframe/active-group references needed for instant late-join; evict whole groups immediately once exceeded |
| **Downstream pending queue** | **`128 KiB` and `128` active streams per peer** | `PeerPacer` applies two levels of congestion shedding to keep each subscriber within the queue limits. |
| **QUIC Default Flow Control** | **`256 KiB` conn / `64 KiB` stream / `32` bidi + `32` uni** | `QuicServerConfig::default` caps multi-tenant windows (`max_connections = 16,384`); `high_throughput` sets `16 MB` (`16,000,000 B`) / `960 KiB` / `128` bidi + `128` uni streams |
| **QUIC stream write watermark** | **`20 KiB` by default, `32 KiB` for public picoquic BBR peers and high-throughput MoonQUIC BBR relays** | Limiting outstanding writes keeps scheduling decisions in the relay. The per-peer queue cap applies to both settings. |
| **MoonQUIC media policy** | **Off by default** | The [optional policy](./media-recovery.md) ranks streams. The `keyframe` policy changes a keyframe stream’s rank after initial transmission. An overdue single-picture delta stream may be reset only with a subscriber deadline and a complete newer independent picture handed to the transport. Event timelines consume no video allocation slots. |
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
        DispA["Supervisor A and dispatcher (user-space or Linux eBPF)"]
        WA0["Worker 0 (media and directory coordination)"]
        WA1["Worker 1 (Pure Media Core)"]
    end

    subgraph NodeB["Single-Binary Node B (NodeId=2)"]
        DispB["Supervisor B and dispatcher (user-space or Linux eBPF)"]
        WB0["Worker 0 (media and directory coordination)"]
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
1. **Process model**. A single worker binds UDP directly. For `--workers=N` with `N > 1`, a resident supervisor launches N worker processes from the same executable, monitors `--supervisor-ctrl` and restarts failed slots. Four workers therefore use five processes. On startup or restart, both dispatchers wait for the worker's endpoints and for every worker in the new table to acknowledge installation over authenticated loopback TCP. The eBPF dispatcher also waits for the UDP socket registration. A failed acknowledgement during recovery keeps the replacement out of rotation until the next successful sync. This costs a runtime instance and keeps restart control available even if Worker 0 fails. Worker 0 owns the node's directory integration and relays updates to its siblings over `loop_op_dir_*` control frames.
2. **Room affinity** lets ingress URLs or signaling hints steer members of a room to the same worker for in-process zero-copy fan-out. The cascade connects peers on different workers.
3. **Level 2 Intra-Node Cascade: Fixed 32-Byte Pass-Through Frames**:
   - Sibling workers on the same host share the exact same binary build and communicate over cross-OS `127.0.0.1` Loopback TCP (`TCP_NODELAY` + startup random 256-bit HMAC handshake) using a **fixed 32-byte binary header + raw `raw_props` + `payload`**:
     ```text
     [Magic: 2B][Op: 1B][Flags: 1B][TrackSlot: 4B][GroupId: 8B][SubgroupId: 4B][ObjectId: 4B][Priority: 1B][Status: 1B][LocFlags16: 2B][PropsLen: 2B][PayloadLen: 2B]
     ```
   - This framing avoids a second round of QUIC encryption, Varint encoding and stream state reconstruction on the same host. Linux, macOS and Windows share the same format.
   - Workers of the same version use flag `0x02` on authenticated `SUB_TRACK` for an initial range. Registration and the cache snapshot happen without yielding. The snapshot holds up to 256 chunks of 32 KiB and only complete objects. Control frame `0x1A` carries the original receipt time. The lifetime comes from track properties. Both ends check expiry so a worker hop cannot renew an object.
   - Each live L2 pull buffers at most 256 wire frames and reserves four slots for control messages. A keyframe can evict only complete objects. For objects spanning multiple reads, the sender tracks the group, subgroup, object ID and next expected offset. A gap triggers a reset and later fragments are ignored. If a control frame cannot be admitted safely, that pull ends with `TOO_FAR_BEHIND` and other subscribers continue.
   - Frames `0x1B` and `0x1C` identify the announcing connection and return matches. The target checks the connection generation and active namespace before requesting a track, protecting against slot reuse.
4. **Level 3 Inter-Node / Multi-VM / Multi-Pod Cascade: Deduplicated Raw QUIC MOQT**:
   - Regardless of how many workers or viewers on Node B subscribe to Track `T` owned by Node A, Node B selects one rendezvous worker via consistent hashing to send **exactly 1 Raw QUIC MOQT `SUBSCRIBE`** to Node A (mTLS + `ChaCha20-Poly1305` preferred), then fans out locally via Level 2, keeping cross-node bandwidth and crypto CPU at $O(1)$;
   - Carry `OriginNodeId` and `HopLimit` (default `4`) to prevent routing loops.

### 4.2 Route leases and recovery

- Worker 0 combines local publishers by namespace and withdraws the route when the last publisher leaves. A 10-second lease renews about every 3.33 seconds. Only confirmed writes count as successful. Ordinary route writes retry with backoff from 200 ms to 2 seconds.
- Run the same build on all workers of a node. Alongside immediate deltas, workers exchange chunked ownership snapshots every 3 seconds (L2 opcode `0x17`). Worker 0 also receives L3 pull demand. Receivers apply only complete snapshots and expire a worker's ownership after 10 seconds without updates. Worker 0 refreshes remote directory mirrors every 5 seconds and after sibling restarts.
- Independent `FETCH` starts with authorization on the receiving worker. For a publisher on another local worker, the relay tries exact namespace owners before ancestor announcements over a one-shot, mutually authenticated loopback connection (opcode `0x18`). It forwards no tokens and creates no live subscription. The owner applies the original request ID, range, order, filters and expiry. Delivery rechecks the grant and mute state. Limits are four outstanding reads per peer, 16 per worker in each direction, 2 MiB per response and two seconds per lookup.
- An exact video repair uses a local hit first. A reply from the owner still requires the same active subscription and publisher within 500 ms. For live pulls, the owner drains queued objects before forwarding the terminal `PUBLISH_DONE` status (opcode `0x19`). If the upstream publisher disconnects before sending that status, the owner checks accepted subscriptions and ends only the pulls that have no replacement publisher. Alias reuse can also remove the previous track. The existing 250 ms idle check ends a sink only if that track disappeared. Silence alone keeps the subscription open. During node shutdown, a worker retains its L2 publisher aliases through the final `GOAWAY` flush. If the sibling connection breaks without a terminal frame, either endpoint allows 20 ms for a concurrent shutdown. The owner stops queuing objects immediately and holds the upstream reference during this window so it can deliver `GOAWAY` without first resetting the publisher request. Explicit `PUBLISH_DONE` and `UNSUB_TRACK` take effect immediately.
- Three-tier cascading tracks up to 256 aggregated prefixes. First announcements and path changes share a FIFO token bucket. Renewals and withdrawals have separate schedules. Local publishers take precedence. Backend write latency also limits effective capacity.
- Monitor pending, live and expired origin and cascade routes with `lunacast_route_leases` and failed writes with `lunacast_route_write_failures_total`. Metrics reflect the worker's last confirmation and can briefly diverge from a directory that lost its data.
- `server/directory_sync.mbt` handles heartbeats and deltas. `route_leases.mbt` manages ordinary routes, `route_owners.mbt` tracks sibling ownership, and `route_mirror.mbt` refreshes remote routes. L2 writes time out after 250 ms. Connection setup and authentication share a 1-second deadline. One-time revocation, mute, room and drain broadcasts bypass the 500 ms reconnect backoff. After a worker restart, failed replays are retried with current policy and room state.
- Each L3 connection owns an internal relay peer so that two origins can both use track alias zero. Native and mesh clients advertise replenished stream credit after FIN. With the pinned MoonQUIC fork, the single-path client adapter also tracks authenticated application packets for idle detection. The link clock starts at connection creation and relay cache deadlines use the worker clock. The QUIC and mesh listeners use the same monotonic clock as the worker for pull deadlines and media timestamps.
- QUIC and WebSocket share `media_rate_limiter.mbt` and `sfu_demand.mbt`. Each connection carries fractional byte credits across ticks. The SFU resolves each video track's layer information once per tick. Worker 0 accepts 312-, 392- and 472-byte metrics snapshots. The 472-byte format measures shared upstream setup separately from successful downstream subscription confirmations.
- A positive `RENDEZVOUS_TIMEOUT` lets a late matching prefix start a pull. Without a wait or an available source, the relay returns `DOES_NOT_EXIST`. A worker asks up to 128 distinct matching publishers concurrently, checks for new candidates every 500 ms and gives each shared pull attempt 2.5 s. Each waiting subscriber keeps its own original deadline across attempts. Exhausted capacity can produce `EXCESSIVE_LOAD`. Local and sibling sources compete for one subscription. The first authorized, bound publisher wins. L2 acknowledges only after binding and measures first-frame arrival separately. Its internal `control_only` subscriptions hold upstream references. The TCP sinks handle replay and live objects without a second copy in the peer pacer.
- Each `SUBSCRIBE_NAMESPACE` request combines local publisher counts with the set of external suffixes. A delayed directory event cannot repeat a snapshot announcement. The final source leaving triggers `NAMESPACE_DONE`. After each successful directory sync the worker reconciles up to eight watches in rotation. A watch is cancelled at the next addition beyond 4,096 suffixes or 512 KiB of encoded keys.
- The automatic room catalog tracks each publication by worker, room, participant, track name and instance. Withdrawal and worker restart remove only the matching source. Catalog and Dynacast cleanup wait for the final source. A returning account can prompt a liveness check on its earlier connection while the current owner retains control. Every three seconds workers exchange live publication IDs in independent ranges of up to 256 entries. Missing IDs retire stale records only in the reported range. An owner probe can also confirm withdrawal or reannounce the current instance.
- Recording indicators are scoped to the room. Multiple subscriptions by one recorder count once. Worker 0 accepts a leave notification only from the worker that owns the entry. When the last recorder leaves, the final catalog snapshot and its delta remove `recording-status` even if the room closes at the same time.
- MOQT and WebTransport use `take_events_if_any()` and `take_actions_if_any()` on hot paths. Empty queues return `None`. Nonempty batches are detached so writes made in callbacks are delivered on the next poll.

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
- `NodeId` (16-bit, up to 65,535 nodes) and `WorkerSlotId` (8-bit, up to 256 cores/node) pin each QUIC connection to its owning host and Worker across Wi-Fi/5G migration and sibling restarts. Connections need to be reestablished if their owning Worker exits. Both QUIC v1 and v2 `Initial` and `0-RTT` long-header packets route through the Initial path without dropping `0-RTT`.
- `obfuscated_route = (NodeId || WorkerSlotId) ^ splitmix64_24(cluster_secret, nonce32)` uses a full **32-bit OS CSPRNG nonce** guarded by a 4,096-slot local anti-replay ring (`CidGenerator` fails closed on CSPRNG error without falling back to counters or hardcoded secrets). The 5-bit `Chk5` field acts strictly as a fast noise filter ($1/32$ mismatch rejection), not cryptographic authentication; eBPF decodes the 8-byte CID in $O(1)$ loop-free instructions.

<a id="platform-support"></a>

### 5.2 Cross-Platform Native Support (Linux, macOS & Windows)

| Dimension | Linux (Primary Production: Bare Metal / VM / K8s) | macOS (Dev / Edge Node) | Windows (Native MSVC / IOCP) |
| --- | --- | --- | --- |
| **Toolchain / I/O Engine** | `moonc native` + GCC/Clang / `epoll` | `moonc native` + Apple Clang / `kqueue` | `moonc native` + **MSVC** / `IOCP` |
| **Single-port dispatch** | Both builds default to `--dispatch=pure` with the user-space CID router. The standard build can use `--dispatch=ebpf` with kernel support and privileges. Set `--ebpf-fallback=true` to permit fallback. | User-space CID router | User-space CID router (`--dispatch=pure`) |
| **Single-Core Minimal Mode** | `workers = 1` binds UDP directly (0 dispatch hops) | `workers = 1` binds UDP directly (0 dispatch hops) | `workers = 1` binds UDP directly (0 dispatch hops) |
| **Intra-Node Inter-Worker Link** | `127.0.0.1` Loopback TCP (32B fixed pass-through) | `127.0.0.1` Loopback TCP (32B fixed pass-through) | `127.0.0.1` Loopback TCP (32B fixed pass-through) |

Windows CI runs the full Native and Wasm-GC test suites across all 30 packages, builds all four `.exe` release binaries, runs single-worker and 4-worker `--cluster` QUIC/MOQT E2E tests, and builds the Windows C ABI (`liblunacast_core.lib` / `lunacast_core.dll`). Native WSS (`--ws-listen`) and RTMPS (`lunacast-rtmp-ingest`) terminate TLS 1.3/1.2 in pure MoonBit (`driver/tls_server.mbt` on `moontls`) identically on Linux, macOS and Windows with zero OpenSSL server dependency. All four binaries also register `SIGBREAK` (`CTRL_BREAK_EVENT`) for cooperative Windows graceful drain.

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
  - Public `0x0C` audio levels (VAD + dBov) support speaker detection without payload decryption. When policy requires E2EE, the meeting client hides these levels and disables this signal for the server.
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
- **Upstream confirmation** Raw QUIC and WebTransport process pending upstream responses before subgroup data in the same wake, registering the alias before reading the first subgroup. A paused first request still waits for establishment and receives no media while paused. QMUX publishers share the request, response, cancellation and disconnect lifecycle.
- **Source selection** Viewers can share a lookup while keeping individual deadlines. Rejections, source loss and new announcements trigger another selection within the original window. An expired explicit wait returns error 2. A missing track without a requested wait returns 16. New announcements receive matching requests while the selected source continues delivery.
- **SFrame authentication** reuses expanded AES keys, GCM or HMAC state and the static metadata prefix per stream. Each frame binds its own header, group, object and keyframe flag. The receiver admits a new cache entry and advances its replay window only after authenticating the frame.
- **Large AES-GCM frames** use a four-block AES counter path with scratch space shared within the batch. MoonCrypt supplies key expansion, counter construction and tag verification. MoonQUIC separately prepares the built-in AES packet and header protection ciphers per 1-RTT direction, and binds them to the actual keys after each update.
- **BBR after setup** excludes an idle interval from the first media sample. A ProbeRTT that interrupts Startup resumes bandwidth discovery after the probe. A connection that has found its bandwidth returns to ProbeBW. Following MsQuic’s round tracking, MoonQUIC recovers the send time of the largest newly acknowledged packet from its raw RTT. A plateau counts again when feedback proves that later data arrived. If an ACK-only packet masks the latest RTT sample, acknowledged bytes beyond the previous flight provide that evidence. Losses never advance this byte counter.
- **BBR recovery** uses the measured loss rate only in busy ProbeBW rounds at unit gain. The extra pacing rate is bounded by one eighth of delivery in the first round and one fifth in consecutive qualifying rounds. RTT inflation cancels the allowance. A periodic ProbeRTT from ProbeBW fixes its window at half the smaller of estimated BDP and pre-ACK flight, with a four-datagram floor. Startup and persistent congestion probes retain the floor.
- **Late acknowledgments** settle reliable frames on the first valid ACK for any copy. Each sender retains at most 64 loss receipts for two base PTOs, capped at two seconds, and clears them on migration. With evidence of spurious loss, BBR adapts its packet threshold to the observed gap for 16 smoothed RTTs. The cap is 16 packets for small flights and up to one third of the in-flight datagrams for large flights, bounded by 32. The separate loss timer still allows for RTT variation. Late ACKs do not free flight bytes twice or update the RTT.
- **Server unidirectional stream credit** comes from the peer’s `initial_max_streams_uni` and increasing `MAX_STREAMS` grants. Streams above the limit wait at the sender without spending connection byte credit. Retransmissions on existing streams, bidirectional streams and control frames can still proceed.
- **BBR publisher byte budgets** in `publish_credit` distinguish bytes waiting for first transmission from all unacknowledged bytes. The pre-write queue threshold is a quarter of the congestion window, capped at 5 ms of paced bytes when the rate is known. The total threshold adds this reserve to the congestion window. A whole object can cross a threshold. QUIC still enforces congestion control, pacing and peer flow control on transmission. Client `MoqtClientConfig::new(..., quic_cc=Bbr)` and public server `--quic-cc=bbr` settings are independent. Both default to NewReno.
- **Partial acknowledgments** release limited BBR stream credit when only small retransmissions remain. Every unacknowledged byte still counts. The oldest-to-newest stream span stays at most 24, including holes. The fan-out benchmark attributes each blocked pump interval to one limit, so the reported wait times can be summed.
- **SFU base-layer probing on idle BBR connections** applies only to one video track whose layers use that same track, with no audio reservation. Sparse traffic can leave the pacing estimate too low to generate new samples. With no data in flight or PTO backoff, the allocator may resume the base layer if the window and RTT estimate fits it within the JWT cap. Upgrade headroom and cooldown still apply.
- **Resuming a fully funded BBR base layer** requires one video track shared by all its layers. The same group and track must qualify on two consecutive scheduling ticks, about 100 ms apart. After audio reservations and the JWT cap, the budget must cover 1.2 times the base rate by default, with no PTO and less than 90% of the window in use when known. The SFU can then resume the base layer and request a keyframe. Higher layers keep their original exponential cooldown.
- **BBR probing with audio** applies to one camera group with a base rate of at most 500 kbps. Audio stays reserved. The JWT ceiling must cover the full base and any restart margin. With enough window/RTT budget, 200 ms without PTO and at most half the window in flight permits a base-only trial for 600 to 2,000 ms. Failed trials back off for 2, 4 and then 8 seconds.
- **Long RTT recovery** can also start a trial when RTT is at least 200 ms and the window estimate leaves at least 150 kbps for video but falls short of the full target. Pacing must cover audio, with positive flight of at most a quarter of the window and no PTO for twice the RTT, clamped to 600–1,000 ms. Switching between these qualification rules restarts the timer. The trial reports at most the available video budget.
- **Small windows on long paths** can leave less than 150 kbps after audio. If the recent RTT floor is at least 600 ms, the same trial can start with 80 kbps for video, covering the browser encoder’s 64 kbps minimum plus 25% headroom. This smaller allowance ends immediately when RTT rises 250 ms above the floor or data in flight exceeds 75% of the window. All other startup checks and the full JWT requirement still apply.
- **Audio delivery on long paths** can confirm progress when BBR measures only one active audio track. At a recent RTT floor of 600 ms or more, require groups of three completed audio streams no more than 300 ms old, positive flight up to half the window, at least 24 kbps pacing and 24 kbps spare after the 64 kbps audio reservation. After 1.5–2.5 seconds of evidence, try the lowest camera layer for up to two RTTs plus 500 ms, capped at 4 seconds. The initial video allowance is at most 64 kbps. Only video feedback can extend it. The small-window delay, loss and JWT guards still apply.
- **Protecting audio during queue growth** uses the same single-camera BBR scope. When data is in flight, the SFU pauses video if the RTT at least doubles and adds at least 250 ms for 200 ms, even when the previous pacing estimate still covers video. The reference RTT follows decreases immediately and rises gradually after a route change. An idle path or a gap in sampling clears the delay timer.
- **Video recovery feedback** counts fully drained video streams for the current subscription and track binding. Each three additional drains with at most 75% of the window in flight can extend the base grant to 500 to 1,000 ms from now. Audio, partial writes and the previous rendition do not count. A PTO or 90% window use ends the probe. Higher layers still need the usual budget and cooldown.
- **Browser WebTransport publishing** counts each accepted frame immediately, including frames waiting for SETUP or PUBLISH. Media streams open after the control write, with at most 32 active. At 64 queued objects, the SDK refuses new video deltas and event timelines. At 192, audio and keyframes may replace a queued delta or parity event. Drain waits include frames still waiting for control writes.
- **End of publishing** uses a monotonic clock for `--hold-ms`. CLI publish and recorder replay keep pumping QUIC for the hold duration, then allow up to 15 additional seconds for unacknowledged media before sending `PUBLISH_DONE`. A transport ACK confirms receipt by the peer only.
- **Input integrity** The CLI reads each `len32` length as an unsigned big-endian integer. A length over 16 MiB or EOF inside the header or payload reports the starting byte of the affected frame. The publisher sends `PUBLISH_DONE` with `MALFORMED_TRACK` and exits unsuccessfully. Subscribers retain the complete prefix and report the error.
- **Audio policy** The CLI and Python sidecar declare `MAX_CACHE_DURATION=0` and application property `0x3C01` (`lunacast/audio`) when publishing audio. For older callers that specify audio on the first object, the sidecar carries the same marker in object properties. The relay applies it before insertion, clears previous cache entries and propagates the policy downstream. Once the kind is known, the sidecar rejects conflicting objects.
- **File start** For a positive object count and a file path, the CLI requests an ascending range from `(0,0)`. CLI data with line, raw and len32 framing carries `0x3C03` (`lunacast/groups/1`), requiring one object per group and consecutive groups starting at `(1,0)`. Standard output and unlimited live subscriptions start with the latest group by default.
- **Browser live subscriptions** use `subscribeTrack(..., {deliveryTimeoutMs})` with the new `lunacast_client_subscribe_live` export. The default of 0 keeps the original ABI path. Meetings request 200 ms for audio and 500 ms for video and screen sharing. Independent object streams in the same group use distinct subgroup IDs. Each remote video track reorders frames by SFrame KID and group. By default it waits up to 200 ms for a new group’s keyframe and 120 ms for a gap in the active group, bounded by 8 frames or 512 KiB. A dropped frame in the active group preserves later groups on the same track and key.
- **Browser publication** waits for both the write and the publisher response in `publishConfirmedTrack`. A timeout closes the old session. Each `unpublishTrack` call defaults to a two-second deadline, including any queued writes. The meeting page starts cleanup for all tracks concurrently. Only a verified Auto handoff skips waiting for the old media streams to drain. It still attempts `PUBLISH_DONE` with a 600 ms deadline.
- **Video recovery** retains up to 16 authenticated, scheduled frames within the same 512 KiB limit. Two pending scheduled frames on the current track and key arm a refresh 320 ms after the last displayable submission or IDR. The timer works through a pause in arrivals and is cancelled when the gap closes. A single pending frame in the active group also triggers a request at its repair deadline (320 ms plus available playout lead, capped at 460 ms). Requests share a 400 ms per-track limit. The active group can still recover until 480 ms after the presentation time or 600 ms in the buffer, whichever comes first. Deltas that arrived before the IDR get this same limit only once the first delta advances the decoder chain. They retain their original arrival time and refresh deadline. A new IDR cancels older timers. Deltas more than 120 ms late are never painted. When the immediate successor is ready, a frame with over 320 ms of extra transit time can also serve as a decoder reference only.
- **Keyframe requests** follow the active publisher on the same worker over QUIC, WebTransport or WebSocket QMUX. The relay coalesces duplicate `NEW_GROUP_REQUEST` updates. If a higher request fails dispatch, the previous accepted group remains protected and the subscriber can retry the higher group. Live publisher replacement drops the old cache, pending media and group numbers while preserving the subscription and its cumulative stream count.
- **Browser control streams** use WebTransport send order 200, ahead of audio (100), IDRs (50), optional keyframe parity (40), selective FETCH responses (30), optional sliding parity (15) and base deltas (10). The transport controls actual transmission. A successful subscription update means its local writer accepted the data. Closing or resetting the stream cancels queued updates for that stream. A QMUX stop affects the write direction only. The video reorder buffer keeps up to 128 candidate offsets from the last four seconds to estimate minimum transit time. Older candidates expire while a frame awaits authentication or decoding.
- **Camera pacing** normally requests an IDR after 12 frames or 625 ms. At up to a quarter of nominal bitrate the periodic limit becomes 48 frames or 2 s. A rate cut after a larger IDR or a change of SFrame key keeps a short refresh for one cycle (16 frames or 625 ms). If capture falls below 16 fps or at least 17 of 32 media slots are occupied, the next admitted encode after 625 ms requests an IDR. Low-rate capture leaves at least 60 ms before the first delta after an IDR or when at least 13 of 32 media slots are occupied. A pending refresh on an active layer bypasses normal thinning. Regular capture pauses at 25/32 occupancy and resumes at 13/32.
- **Meeting uplink** enables `liveMedia` for WebTransport on the meeting page. Objects up to 16 KiB including headers can temporarily free up to 40 slots after writing finishes and close starts. At most 32 streams can be opening or writing, with at most 72 unsettled uni streams in total. For camera pacing only, the first 40 eligible closes each cost a quarter of a slot while the queue is empty, at most four other operations are pending and the first close started or a close completed within 500 ms. When at most 40 closes qualify, their combined cost is capped at seven slots to allow bitrate recovery. Other operations cost a full slot. Drain checks and repair traffic still account for every outstanding stream. During a pause the camera may try a fresh capture at one eighth rate at least 100 ms after the last encode. This requires an empty queue, at most four outstanding operations excluding those eligible closes, and room for all active layers plus seven audio slots at the time of the check. A probe leaves the pause in effect.
- **WebSocket delivery** separates local write credit from client receipt. During SFU traffic, the keepalive task sends a ping 250 ms after the previous exchange and tracks the byte position preceding it. Only the matching pong confirms those bytes. RTT growth first reduces the video budget. A late marker with a large backlog or a sustained delay pauses video while audio and control messages continue. A timely pong releases the hold and the SFU requests a keyframe. Decoding and playback are measured separately.
- **Meeting Auto** samples accepted foreground cameras every 500 ms. After live video goes completely silent, a one-off update on the existing catalog subscription distinguishes lost connectivity from an idle call. It can start reauthorization and the WSS and MOQT handshakes up to two seconds before a switch is due. Recovery cancels the candidate. A confirmed handoff restores the room catalog and issues media publication requests in order while awaiting their acknowledgments together. Renewals stay on WSS. See the [meeting guide](meeting-guide.md#auto) for thresholds and exceptions.
- **Meeting continuity** starts subscriptions after both SETUP messages. Audio reordering holds at most five packets or 24 KiB for 60 ms. After a late reference or a gap timeout, unscheduled video can buffer up to 12 frames for 320 ms per gap for four seconds. The output test counts queued PCM and canvas draws separately from decoder callbacks.
- **Optional reference repair** over encrypted WebTransport considers a single-object FETCH for the missing SFrame ciphertext after two authenticated successors in the active group, with one exception for adaptive timing. The four repair presets start with a 100 ms gap threshold. The SFU checks the cache first and can combine up to 32 authorized requests to the same publisher. The copy still has to pass video authentication and replay checks. A timeout never extends the draw deadline. With repair enabled, scheduled deltas that arrive before the IDR can use the full reference window immediately. They retain the earlier refresh deadline. The SFU limits each receiving connection to 16 accepted repair requests per second and 16 outstanding reply streams.
- **Selective FETCH** considers the track’s FETCH round trip, the earliest successor deadline, arrivals from newer groups and local backlog. After three requests without decoder progress, the receiver can wait another 20–45 ms. Authentication of the original or submission of a newer keyframe cancels obsolete requests. The publisher gives pending, encoding and outgoing keyframes precedence over cache-miss replies.
- **Adaptive FETCH** in `adaptive-fetch`, `adaptive-sliding` and `adaptive-idr` can shift the initial threshold by up to 40 ms relative to `adaptive-repair`. The receiver measures how long the frame has been missing and counts the consecutive frames that a repair could release. It checks the track’s recent FETCH round trips, display and reference deadlines, request timeouts and local send pressure. After the full base delay, one authenticated, scheduled immediate successor suffices on a quiet lane with no recent failures or slow replies. The 400–1,600 ms track interval and 8 outstanding FETCH limit still apply.
- **Waiting for a reference** in the three timed presets ends with a request for the next group if at least two scheduled successors still confirm the gap. The receiver waits 80–120 ms for multiple consecutive missing frames or 160–260 ms for a single missing frame, using the track's recent FETCH round trip and remaining display time. After the first delta, the receiver also requires 240 or 280 ms respectively without visible progress. A newer group suppresses this early request. The ordinary 320 ms feedback timer can still fire first. Requests share the 400 ms track limit. A request leaves the existing decoder reference window intact.
- **Keyframe protection** applies to the first three repair presets with SFrame and WebTransport. The sender adjusts the bitrate target and parity count using outstanding bytes, recent write completions and occupied slots. The original LOC object stays intact. Separately encrypted `events-lc-idr-v1` events carry P and Q parity. Cumulative serialized JSON bytes including Base64 are capped at 8% of admitted camera ciphertext. Ordered streams expose only a contiguous prefix, so at most two trailing shards can be recovered. The receiver retains up to 32 candidates for up to 600 ms each. Reconstructed ciphertext must still pass video authentication and replay checks.
- **Adaptive keyframe protection** in `adaptive-idr` retains the original LOC, 8% parity budget and receiver authentication limits. The `events-lc-idr-v2` timeline carries a width profile and up to three independent equations. Receivers send separately encrypted `events-lc-idr-ack-v1` receipts for authenticated originals or reconstructions. The publisher measures elapsed time including the return trip on its monotonic clock. Recent samples and encoded sizes inform the next keyframe bitrate hint. Local backlog control continues without receipts.
- **Keyframe retransmission scheduling** is independently enabled on the SFU with `LUNACAST_QUIC_MEDIA_POLICY=keyframe`. Once MoonQUIC first packetizes FIN on a dedicated keyframe stream, the next media pump promotes that stream if the picture is current and bytes remain unacknowledged. When a new keyframe supersedes it, the older stream keeps reliable delivery at base video priority.
- **Sliding delta FEC** in `adaptive-sliding` sends separately encrypted XOR equations on `events-lc-slide-v1`. Each covers four consecutive camera deltas from one publisher, track, group and key. Windows can overlap by two frames. Three authenticated sources and one equation can restore the fourth ciphertext. It must pass the same authentication and replay checks before decoding or use in another window. The receiver deduplicates originals, FETCH replies and reconstructions on one queue. The additional 8% byte budget is independent of keyframe parity and FETCH.
- **Other browser experiments** limit the original four-frame XOR mode (`--camera-fec-window 4`) and H.264 temporal scalability to [paired tests](./media-recovery.md). The SFU can allocate bandwidth using LOC temporal IDs and measured rates per layer. A receiver skips enhancement pictures only when the authenticated dependency matches its decoder chain.
- **MSF Catalog (`draft-ietf-moq-msf-02`)**: supports independent catalogs (`version: "draft-02"`), `MSF_COMPRESSION (0x78)` GZIP framing, `deltaUpdate` operations (`add` / `remove` / `clone` / `update`), and standard `encryptionScheme: "sframe"` + mandatory `cipherSuite` metadata; aggregates room track `["lunacast", "v1", "room", room_id]` / `"catalog"` (JSON, `packaging: "loc"`, `renderGroup` for A/V sync, `altGroup` for simulcast renditions isolated between cleartext and `*-sframe` tracks and switching seamlessly on `Independent=1` group boundaries). Cross-worker Simulcast `altGroup` discovery reads either the local `RoomManager` or the worker's cached room catalog (memoized per `group_id`); native subscribers without a room catalog fall back to single-track temporal SVC.
- **Cross-Target Wasm-GC SDK (`wasm_sdk`, Done), RFC 9605 `sframe` Core & Zero-Bundler `web/` Demo**: compiles `moqt` + `loc` + `msf` + 500 ppm `SlewClock` / `SharedSyncPlayhead` / `LunaClient` (§8.8 confirmed Token Alias FSM + `on_stream_reset` quota recovery) into a zero-import `foreign_library` binary (`web/lunacast_wasm.wasm`, built with `scripts/build_web_wasm.sh`) driving `web/` over WebTransport (auto `/certificate.sha256` + WebSocket `QMUX-v1` fallback), Annex-B WebCodecs, and bit-isomorphic **RFC 9605 (`SFrame`) + RFC 10079** media E2EE (`sframe/` Sans-I/O package & `web/e2ee_crypto.js` zero-dependency WebCrypto stack with canonical variable-length headers, HKDF key derivation/ratcheting, 64-bit `KID`s, and per-publisher 128-frame sliding anti-replay windows).

---

## 7. Bare-Metal, Multi-VM & Kubernetes Production Rules

1. **Kubernetes Zero-Conntrack & Zero-CFS-Throttle Rules**:
   - Deploy as a `DaemonSet` or anti-affinity `StatefulSet` with **`hostNetwork: true`** and `dnsPolicy: ClusterFirstWithHostNet` (or Cilium eBPF kube-proxy replacement with `externalTrafficPolicy: Local`) to bypass iptables/IPVS UDP conntrack bottlenecks;
   - **Never configure tight CPU `limits`** that induce Linux CFS throttling pauses; use `requests.cpu` with dedicated cores / Static CPU Manager for deterministic low jitter.
2. **Zero-Downtime Rolling Upgrades (Make-Before-Break Graceful Drain)**:
   - Configure `PodDisruptionBudget`, `service-headless.yaml`, dynamic `--node-id-from-hostname` / `LUNACAST_NODE_ID` identity, split `/livez` + `/readyz` (`503` while draining), and generous `terminationGracePeriodSeconds`;
   - On `SIGTERM`, Worker 0 marks the node `Draining` in `ClusterDirectory` (halting new Initial traffic) and all workers emit MOQT **`GOAWAY(new_session_uri)`** plus WebTransport **`DRAIN_WEBTRANSPORT_SESSION (0x78ae)`**, surfacing `SessionDraining` events so clients can reconnect to a healthy node before closing. The supervisor stops admitting new connections first. It keeps the UDP route open in both directions until workers drain and are reaped. The hard timeout for a child is the drain grace period plus 500 ms. When a local QUIC or QMUX peer exits during node shutdown, the relay releases subscriptions without sending extra resets or terminal notifications to peers receiving `GOAWAY`. Administrative drain alone preserves normal unsubscribe and end-of-publication notifications. For older imquic clients see the opt-in session GOAWAY compatibility switch in the [interop guide](./build-and-interop.md).
3. **Bare-Metal / Multi-VM Hybrid Meshes**:
   - Split dual advertised endpoints: `--public-uri` (`public_uri`, external client ingress URI) and `--mesh-advertise` (`mesh_advertise` / `NodeRecord.mesh_addr`, private high-speed inter-node cascading);
   - `ClusterDirectory` (Seam 5) ships four zero-third-party-dependency adapters (`EtcdDirectory`, `RedisDirectory`, `StaticGossipDirectory` 256-bit `HMAC-SHA256`, and `StandaloneDirectory`) replicating both namespace routes and cluster-wide governance policies (room-scoped `"room/<room_id>/<uid>"` Max-Semilattice `SubjectRevocation` kick generations surviving node restarts without affecting same-named `uid`s in other rooms, surfacing `503` / `cluster_synced: false` on directory publish failure + LWW `TrackMuteRecord` including `@role:<role>` wildcards).

---

## 8. Compact Repository Layout

Source and portable builds use the pinned [MoonQUIC fork](https://github.com/websprit/moonquic/tree/lunacast-mooncakes). It includes fixes for [PTO acknowledgment handling](https://github.com/moonbitstack/moonquic/pull/1) and [BBR timing](https://github.com/moonbitstack/moonquic/pull/2). Run `git submodule update --init --recursive` after pulling changes. The boundary check requires the pinned source. CI also unpacks the LunaCast ZIP outside this workspace and tests an external consumer with [`websprit/moonquic@0.4.2`](https://mooncakes.io/docs/websprit/moonquic). The Git revision updates the opaque `Pacer` declaration and generated interfaces for rc3. The ZIP excludes the workspace, example and submodule.

```text
LunaCast/
├── moon.mod                          # websprit/lunacast (Apache-2.0)
├── moon.work                         # LunaCast, MoonQUIC and examples/consumer
├── vendor/moonquic/                  # Pinned transport for source builds
├── Dockerfile                        # Multi-stage non-root (UID 10001) production container build
├── AGENTS.md                         # Repository engineering & package-boundary rules
├── .github/workflows/                # Linux and Windows CI, manual macOS checks, optional macOS release archive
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
│   └── windows/                      # Windows Server service templates (--dispatch=pure, IOCP)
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
│   ├── e2e_chrome_meeting.py         # Multi-party HTTPS Chrome E2E on loopback by default (WT <-> WSS, screen share, TLS hot-reload)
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

## 9. Verification and performance limits

The table lists test workloads and the checks for each one. The [performance report](./performance.md) records results by environment and workload.

| Phase | Scope | How to verify |
| --- | --- | --- |
| **Phase 1** | Packet protection and transport | `bench/phase1_probe` measures AES-128-GCM and ChaCha20-Poly1305 seal/open, in-memory QUIC and UDP loopback separately. It also exercises datagrams and `RESET_STREAM`. |
| **Phase 2** | UDP, CID routing and WebTransport draft-17 | `scripts/bench_phase2_udp.sh` reports minimum, median and maximum throughput for two loopback processes. `scripts/interop_phase2_chrome.sh` checks WebTransport streams, datagrams, MOQT draft-23 pub/sub and graceful shutdown in Chrome. |
| **Phase 3** | MOQT draft-23, LOC and MSF | Native and Wasm-GC tests cover wire vectors, malformed input, session transitions and zero-copy `ObjectChunk` delivery. `scripts/interop_phase5_imquic.sh` checks raw QUIC and WebTransport interoperability. |
| **Phase 4** | Relay fan-out, `TrackCache` and `PeerPacer` | `scripts/bench_phase4_relay.sh` measures 1-to-100 fan-out of 4 KiB objects and the peak RSS delta for 1,000 peers. The soak exercises the 64 MiB cache cap, peer churn, congestion shedding and teardown. Set `SOAK_SECONDS` to change its duration. |
| **Phase 5** | Worker failure, port migration, eBPF steering, mTLS cascade and live QUIC RSS | `scripts/bench_phase5_cluster.sh` pauses at group 10 and checks worker 3's PID, signal and exit before continuing. It requires at least 6 surviving subscribers, 180 delivered objects and 18 port migrations. A separate healthy loopback run checks the group, object ID and payload once per receiver. All 100 default subscribers must receive the object, with an average RSS increase below 64 KiB per subscriber. |
| **Phase 6** | SFU, SFrame, Wasm-GC SDK, JWT authentication and room administration | Chrome tests load `web/lunacast_wasm.wasm` and check cross-transport delivery over WebTransport and WebSocket `QMUX-v1`, MSF room catalogs and LOC keyframes. `scripts/test_sframe_webcrypto.mjs` checks encryption and key rotation across MoonBit and WebCrypto. |
| **Phase 7** | Simulcast, `RelayEngine::rebind_subscription_track` and room tokens | The browser demo exercises MSF `altGroup` switching on independent keyframes, stable subscriber `tx_alias` and room access using JWTs minted by `lunacast token`. |
| **Evolution stages 1–4** | Protocol matrix, SFrame epoch rotation, cluster routing, tenant quotas and CLI | `scripts/check_protocol_matrix.py` checks the versioned protocol matrix. `scripts/test_cli_e2e.sh` exercises the media pipe and `scripts/bench_netem_matrix.sh` measures delivery under configured loss, delay and reordering. |
| **v0.2 stages 5–8** | Range filters, `moq-secure-objects`, MSF timelines, SVC, C ABI, SDKs, agents, recording, RTMP ingest and deployment | The Python and TypeScript SDK tests and the AI voice and RTMP demos exercise application integrations. `scripts/bench_chaos_k8s.sh` checks cascade recovery, SFrame under loss, tenant isolation and Helm. `scripts/verify_local_k8s.sh` checks encrypted Chrome calls in both directions. |
