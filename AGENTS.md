# LunaCast Repository Guidelines

LunaCast (`websprit/lunacast`) is a pure MoonBit Media over QUIC (`draft-ietf-moq-transport-23`) Relay & SFU targeting both Native (server, multi-process cluster, benchmarks) and Wasm-GC (Sans-I/O protocol & relay core).

## Package Architecture & Boundaries

Top-level packages follow a strict four-layer dependency DAG enforced by [`scripts/check_package_boundaries.py`](scripts/check_package_boundaries.py):

1. **Sans-I/O Cross-Target Core (Native + Wasm-GC, zero I/O / async / socket deps)**:
   - `.` — Root module metadata & version helpers (`lunacast.mbt`)
   - `cid/` — 8-byte two-level routing CID (`SplitMix64`, bit-for-bit isomorphic with `bpf/cid_reuseport.c`)
   - `webtransport_h3/` — HTTP/3 & WebTransport server state machine (`constants.mbt`, `h3_wire.mbt`, `wt_capsule.mbt`, `wt_server.mbt`)
   - `moqt/wire/` — MOQT `draft-23` wire codecs, varints, control messages, Auth Token codecs, subgroup & datagram framing (`wire_{types,codec,auth}.mbt`, `data_{subgroup,fetch_dg}.mbt`)
   - `moqt/session/` — MOQT `draft-23` session state machine & Token Alias cache (`session_{state,streams,requests,auth}.mbt`)
   - `loc/` — Low Overhead Media Container (`draft-ietf-moq-loc-05`) fast metadata parser/encoder (`IMMUTABLE_PROPERTIES 0x0B`, `timestamp_us`, RFC 9626/6464)
   - `msf/` — MOQ Streaming Format (`draft-ietf-moq-msf-02`) catalog codec, GZIP (`0x78`), and `CatalogAggregator` (`msf.mbt`, `msf_wire.mbt`)
   - `sframe/` — RFC 9605 (SFrame) & RFC 10079 media frame encryption codec, HKDF key schedule, 128-frame anti-replay, and room passphrase keyring (`header.mbt`, `crypto.mbt`, `room_keyring.mbt`)
   - `relay/` — Zero-copy `RelayEngine`, `TrackCache` (TTL + LRU), `PeerPacer`, subscription & namespace routing (`types.mbt`, `trie.mbt`, `cache_{store,query}.mbt`, `pacer_{rings,state,sched}.mbt`, `engine_{state,publish,subscribe,media,query}.mbt`)
   - `sfu/` — Sans-I/O conferencing intelligence: `ActiveSpeakerObserver`, `DynacastController`, `PeerBandwidthAllocator`, `SimulcastSwitcher`, `RoomManager` (`active_speaker.mbt`, `dynacast.mbt`, `allocator.mbt`, `switcher.mbt`, `room.mbt`)
   - `wasm_sdk/` — Cross-target Wasm-GC `foreign_library` SDK reusing `moqt` + `loc` + `msf` with 500 ppm `SlewClock`, `SharedSyncPlayhead`, and scalar browser ABI (`sync_clock.mbt`, `client{,_streams}.mbt`, `wasm_bridge.mbt` -> `web/lunacast_wasm.wasm`)
2. **Native Transport, Directory & Runtime Layer (`supported_targets = "native"`)**:
   - `driver/` — `moonquic` + `moontls` UDP server, deterministic P-256 / mTLS certs, 16B HMAC proxy return path
   - `cluster/` — `ClusterDirectory` trait (`directory.mbt`, `types.mbt`, `etcd.mbt`, `redis.mbt`, `gossip.mbt`)
   - `cascade/` — Level-1 CID UDP router (`cid_router.mbt`), Level-2 32B HMAC Loopback TCP cascade (`loop_{frame,stream}.mbt`), Level-3 Raw QUIC mTLS mesh client (`mesh_quic.mbt`)
   - `server/` — Unified node runtime (`async_util.mbt`, `config{,_parse}.mbt`, `auth.mbt`, `token_cli.mbt`, `worker_{node,loop}.mbt`, `peer_{bridge,control,subscribe,upstream}.mbt`, `ws_{qmux,qmux_wire,qmux_ctrl,tls}.mbt`, `sfu_{runtime,scheduler,room_sync}.mbt`, `l2_cascade.mbt`, `l3_mesh.mbt`, `admin_http.mbt`, `supervisor.mbt`)
3. **Production Executable**:
   - `cmd/lunacast/` — Unified single binary (`--role=standalone|router|worker`). Never pull `testkit` or `bench/*` into its transitive production dependency closure.
4. **Test Harness, Benchmarks & eBPF**:
   - `testkit/` — Native QUIC/MOQT network test client (`MoqtNetClient`). Allowed only in `for "test"` imports and `bench/*`.
   - `bench/` — Reproducible benchmarks & probes (`phase1_probe`, `phase2_udp_bench`, `phase4_relay_bench`, `wt_echo`, `lunacast_bench`).
   - `bpf/` — Linux `SO_ATTACH_REUSEPORT_EBPF` C program & host selftest (`make -C bpf selftest`).

## Coding & Review Standards

- **Keep `.mbti` surfaces tight**: Mark internal helpers, types, and runtime state fields `priv` so `pkg.generated.mbti` exposes only deliberate cross-package contracts. Test private internals via `*_wbtest.mbt` white-box tests rather than widening `pub`.
- **Keep files focused (`<= 1,000` lines hard CI gate)**: Non-test `.mbt` files must stay at or below 1,000 lines (hard-enforced in `.github/workflows/ci.yml`); split cohesive concerns across sibling files within the same package (`etcd.mbt`/`redis.mbt`/`gossip.mbt`, `peer_bridge.mbt`/`peer_control.mbt`, etc.) without fragmenting hot-path packages unnecessarily.
- **Avoid macOS `sockaddr_in.sin_len` pitfalls**: Never compare `@socket.Addr` with raw `==` (macOS `recvfrom` populates `sin_len` differently from `Addr::parse`). Use `@driver.addr_eq` across packages (`gossip_addr_eq` is a package-private helper inside `cluster/`).
- **Preserve MOQT subgroup causal ordering**: Always invoke `on_subgroup_header` synchronously before `on_object` when feeding unidirectional streams into `MoqtSession`.
- **Cancellation & error hygiene**: In `moonbitlang/async`, cancellation bypasses `catch` automatically — never re-raise ordinary I/O errors inside `catch` when `@async.is_being_cancelled()` is true (doing so turns graceful teardown resets into `TaskGroup` failures); instead check `!@async.is_being_cancelled()` in loop conditions and prefer `defer` over catch-and-rethrow. Never call `Tcp::close()` from another coroutine to interrupt a blocked reader (`IoHandle::close()` detaches the fd without waking `Waiting` readers); use cooperative cancellation via a stop queue + `TaskGroup::return_immediately`.
- **Lossless async queue & stream timeouts**: Never wrap `@async.Queue::get()` or stateful stream `ws.recv()` directly in `@async.with_timeout` / `@async.with_timeout_opt` (timer expiration races with `Queue::try_put` point-to-point handoff and silently drops items, or cancels WebSocket frame reads mid-frame). Always use `queue_get_timeout` in `server/async_util.mbt` and dedicated reader coroutines for stateful stream transports (enforced by `scripts/check_package_boundaries.py`).
- **Dual-language docs parity**: Keep `docs/architecture.md` and `docs/architecture.zh-CN.md` strictly synchronized in content and line count (`wc -l`, enforced by `.githooks/pre-commit` and CI); also keep paired `README*.md`, `examples/README*.md`, `docs/meeting-guide*.md`, and `docs/performance*.md` in sync.

## Required Verification Before Commit

```sh
python3 scripts/check_package_boundaries.py
python3 scripts/check_deploy_manifests.py
make -C bpf selftest
moon fix --target native
moon fix --target wasm-gc . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
moon fmt
moon info --target native
moon check --target native --deny-warn
moon check --target wasm-gc --deny-warn . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
./scripts/build_web_wasm.sh
moon test --target native
moon test --target wasm-gc . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
./scripts/interop_phase2_chrome.sh
```

Enable the local pre-commit hook via:

```sh
git config --local core.hooksPath .githooks
```
