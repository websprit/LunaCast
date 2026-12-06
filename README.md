# LunaCast

English | [简体中文](./README.zh-CN.md)

**LunaCast** is a pure [MoonBit](https://www.moonbitlang.com/) **MoQ (Media over QUIC) Relay & SFU** designed around a strict **Sans-I/O** architecture, targeting sub-second real-time media distribution across Native servers and WebAssembly browser clients.

> **Project Status: Alpha (`v0.1.0` — Phase 1–5 Complete, Phase 6 In Planning)**
>
> Phases 1–5 (Raw QUIC & WebTransport/H3 ingress, Sans-I/O MOQT `draft-23` + LOC + MSF core, zero-copy Relay engine, and multi-process / multi-node cascade with `meetecho/imquic` cross-stack interop) are implemented and benchmarked. Phase 6 (SFU room layer, browser Wasm SDK, and deployment manifests) is not yet implemented; evaluate against your workload before production deployment.

---

## Why LunaCast?

- **Built for MoQ, not legacy WebRTC baggage**: Traditional WebRTC SFUs carry five layers of historical complexity (`SDP + ICE + DTLS + SRTP + SCTP`). MoQ (`draft-ietf-moq-transport`) unifies real-time media pub/sub directly over **QUIC** and **WebTransport over HTTP/3**.
- **One Core, Dual Targets (Native + Wasm)**: By keeping the MOQT wire codec and session state machine strictly Sans-I/O in MoonBit, the same core logic can compile into both a **native server Relay/SFU** and a **compact WebAssembly browser SDK** (paired with `WebTransport` + `WebCodecs`).
- **Predictable Memory & Ergonomics**: Explores building real-time media infrastructure with MoonBit's algebraic data types, exhaustive pattern matching, structured concurrency, and reference-counted native compilation — without traditional stop-the-world GC pauses or Rust's borrow-checker complexity.
- **Modular Ecosystem Contribution**: Rather than a monolithic server, LunaCast aims to split reusable building blocks (`webtransport-h3`, `moqt-core`, `moq-relay`) for the MoonBit (`mooncakes.io`) ecosystem.

---

## Architecture Overview

See [docs/architecture.md](./docs/architecture.md) for the full `v0.1.0` engineering architecture blueprint (hot/cold path separation, `#valtype` zero-allocation forwarding, two-level QUIC-LB CID, multi-OS pure MoonBit / optional Linux eBPF dispatch, and distributed `ClusterDirectory`).

LunaCast separates OS-level I/O from pure protocol and routing logic:

```text
+-----------------------------------------------------------------------+
| L5: SFU Conference Layer (Room / Auth / Catalog / Simulcast Switching)|
+-----------------------------------------------------------------------+
| L4: MoQ Relay Core (Sans-I/O: Pub/Sub Router / Fan-out / Cache / QoS) |
+-----------------------------------------------------------------------+
| L3: MOQT Protocol & Session (Sans-I/O: Native Server + Wasm Browser)  |
+-----------------------------------+-----------------------------------+
| L2a: Raw QUIC Ingress / Cascade   | L2b: HTTP/3 + WebTransport        |
|      (Native & Relay-to-Relay)    |      (Browser Ingress via CONNECT)|
+-----------------------------------+-----------------------------------+
| L1: QUIC & TLS 1.3 Transport (moonquic + moontls, ChaCha20 & mTLS)    |
+-----------------------------------------------------------------------+
| L0: Native UDP Event Loop & Multi-Process Worker Pool                 |
+-----------------------------------------------------------------------+
```

### Target Specifications

- **MOQT**: Tracking IETF [`draft-ietf-moq-transport`](https://datatracker.ietf.org/doc/draft-ietf-moq-transport/) (aligning toward the latest `-23` specification and active interop profiles).
- **Transport**: Raw QUIC (RFC 9000 / RFC 9221 Datagrams) and **WebTransport over HTTP/3** (Extended `CONNECT` + Capsules) for browser compatibility.

---

## Explicit Design Trade-offs

Building a real-time media server in a young language requires facing runtime constraints upfront:

1. **Multi-Process Workers for Multi-Core Scaling**: MoonBit's current native runtime uses a single-threaded cooperative event loop with non-atomic reference counting. LunaCast adopts a **mediasoup-style multi-process worker model** (room-level sharding or `SO_REUSEPORT` routing) to utilize multiple CPU cores while isolating per-worker faults.
2. **Pluggable Cryptography Boundary**: Pure MoonBit software AEAD makes zero-dependency builds and Wasm reuse straightforward, but lacks direct AES-NI / ARMv8 Crypto acceleration. LunaCast abstracts packet protection behind a pluggable trait so pure MoonBit remains the default while hardware-accelerated backends can be swapped in if benchmarks demand it.
3. **Zero-Copy Fan-out & Slow-Consumer Isolation**: Upstream media payloads are shared via reference-counted read-only `Bytes` slices across subscribers rather than copied per viewer. Under congestion, per-subscriber queues enforce priority scheduling — preserving audio and issuing `RESET_STREAM` on stale video groups to keep latency bounded.
4. **Sans-I/O Fuzzing & Verification**: Protocol codecs and state machines live in pure packages, enabling `quickcheck` property/fuzz testing against malformed network packets and exploratory invariant checks with `moonc-prove`.

---

## Package Layout

Package dependencies follow a four-layer DAG enforced by [`scripts/check_package_boundaries.py`](./scripts/check_package_boundaries.py) (see [`AGENTS.md`](./AGENTS.md) for engineering rules):

| Package | Role | Target Backends |
| --- | --- | --- |
| `.`, `cid/`, `webtransport_h3/` | Root metadata, two-level QUIC-LB routing CID & HTTP/3 WebTransport (`draft-17`) | Native, Wasm-GC |
| `moqt/{wire,session}/`, `loc/`, `msf/` | Sans-I/O MOQT `draft-23` codecs, session state machine, LOC & MSF catalog | Native, Wasm-GC |
| `relay/` | Zero-copy `RelayEngine`, `TrackCache`, `PeerPacer`, namespace & subscription routing | Native, Wasm-GC |
| `driver/`, `cluster/`, `cascade/`, `server/` | Native UDP QUIC/mTLS transport, `ClusterDirectory`, L2/L3 cascade, multi-worker runtime | Native |
| `cmd/lunacast/` | Unified production binary (`--role=standalone\|router\|worker`) | Native |
| `testkit/`, `bench/`, `bpf/` | Isolated test harness (`MoqtNetClient`), reproducible benchmarks/probes & optional Linux eBPF router | Native / Linux eBPF |

---

## Roadmap

- [x] **Phase 0 — Bootstrap**: Repository setup, architectural framing, and bilingual documentation.
- [x] **Phase 1 — Transport & Throughput Spike**: Audited and benchmarked `moonquic` + `moontls` server handshake, QUIC Datagrams, `RESET_STREAM`, single-core encrypted throughput (`ChaCha20-Poly1305` 1.12 Gbps duplex / 671 Mbps full stack), and UDP loopback (`bench/phase1_probe`).
- [x] **Phase 2 — WebTransport over HTTP/3**: Implemented server-side WebTransport (`webtransport_h3`, `driver`, `cid`, `bench/wt_echo`) and validated 358 Mbps median UDP downlink plus live Chrome `new WebTransport(...)`.
- [x] **Phase 3 — Sans-I/O MOQT Core**: Implemented `moqt/{wire,session}` (`draft-23`), `loc`, and `msf`, passing fuzz suites and live cross-stack `meetecho/imquic` interop (Raw QUIC 7/7 + WebTransport 7/7).
- [x] **Phase 4 — MoQ Relay Engine**: Implemented `relay` zero-copy fan-out (`P99 ~180 us` for 1-to-100), LRU Group cache / `FETCH`, and two-level congestion shedding (`bench/phase4_relay_bench`).
- [x] **Phase 5 — Multi-Process Cluster & Cascading**: Implemented `cluster` (`etcd`/`redis`/`gossip`/`standalone`), `cascade`, `server`, `cmd/lunacast`, `testkit`, and `bpf/cid_reuseport.c` with mid-flight `SIGKILL` survival and graceful `GOAWAY` drain (`bench/lunacast_bench`).
- [ ] **Phase 6 — SFU Layer & Browser Wasm SDK**: Room namespace auth, Catalog signaling, Simulcast track switching, and an end-to-end Chrome `WebTransport + WebCodecs` demo.

---

## Toolchain Requirements

LunaCast targets **MoonBit `v1.0.0-rc1` or later** (macOS Apple Silicon / Linux x86-64 & ARM64).

See the [MoonBit Download Guide](https://www.moonbitlang.com/download/) to install the `moon` CLI toolchain.

---

## License

Licensed under the [Apache License 2.0](./LICENSE).
