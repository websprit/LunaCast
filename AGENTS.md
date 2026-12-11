# LunaCast Repository Guidelines

LunaCast (`websprit/lunacast`) is a pure MoonBit Media over QUIC (`draft-ietf-moq-transport-23`) Relay & SFU targeting both Native (server, multi-process cluster, benchmarks) and Wasm-GC (Sans-I/O protocol & relay core).

## Package Architecture & Boundaries

Top-level packages follow a strict four-layer dependency DAG across **30 packages** (11 cross-target Sans-I/O + 19 Native/bin/bench/testkit) enforced by [`scripts/check_package_boundaries.py`](scripts/check_package_boundaries.py):

1. **Sans-I/O Cross-Target Core (11 packages, Native + Wasm-GC, zero I/O / async / socket deps)**:
   - `.` — Root module metadata & version helpers (`lunacast.mbt`)
   - `cid/` — 8-byte two-level routing CID (`SplitMix64`, bit-for-bit isomorphic with `bpf/cid_reuseport.c`)
   - `webtransport_h3/` — HTTP/3 & WebTransport server state machine (`constants.mbt`, `h3_wire.mbt`, `wt_capsule.mbt`, `wt_flow_control.mbt`, `wt_server.mbt`)
   - `moqt/wire/` — MOQT `draft-23` wire codecs, varints, control messages, Range Filters (`0x25–0x29`), Auth Token codecs, subgroup & datagram framing (`wire_{types,codec,auth}.mbt`, `range_filter.mbt`, `data_{subgroup,fetch_dg}.mbt`)
   - `moqt/session/` — MOQT `draft-23` session state machine & Token Alias cache (`session_{state,streams,requests,auth}.mbt`)
   - `loc/` — Low Overhead Media Container (`draft-ietf-moq-loc-05`) fast metadata parser/encoder (`IMMUTABLE_PROPERTIES 0x0B`, Private Properties `0x0A`, `timestamp_us`, RFC 9626/6464)
   - `msf/` — MOQ Streaming Format (`draft-ietf-moq-msf-02`) catalog codec, strict validator, `eventtimeline`/`mediatimeline` (`timeline.mbt`), GZIP (`0x78`), and `CatalogAggregator` (`msf.mbt`, `msf_wire.mbt`, `validator.mbt`)
   - `sframe/` — RFC 9605 (SFrame), RFC 10079 & `moq-secure-objects` media encryption, HKDF key schedule, 128-frame anti-replay, and room epoch keyring (`header.mbt`, `crypto.mbt`, `room_keyring.mbt`, `secure_objects.mbt`)
   - `relay/` — Zero-copy `RelayEngine`, `TrackCache` (TTL + LRU), `PeerPacer` (with single-track SVC `LID+TID` shedding), Range Filter evaluator, subscription & namespace routing (`types.mbt`, `trie.mbt`, `cache_{store,query}.mbt`, `pacer_{rings,state,sched}.mbt`, `range_filter_eval.mbt`, `engine_{state,publish,subscribe,media,query}.mbt`)
   - `sfu/` — Sans-I/O conferencing intelligence: `ActiveSpeakerObserver`, `DynacastController`, `PeerBandwidthAllocator`, `SimulcastSwitcher`, `RoomManager` (`active_speaker.mbt`, `dynacast.mbt`, `allocator.mbt`, `switcher.mbt`, `room.mbt`, `room_auto_catalog.mbt`)
   - `wasm_sdk/` — Cross-target Wasm-GC `foreign_library` SDK reusing `moqt` + `loc` + `msf` with 500 ppm `SlewClock`, `EventTimeline`, `SubgroupAborted`, and scalar browser ABI (`sync_clock.mbt`, `event_timeline.mbt`, `client{,_streams}.mbt`, `wasm_bridge.mbt` -> `web/lunacast_wasm.wasm`)
2. **Native Transport, Directory, Runtime & Ecosystem Libraries (7 packages, `supported_targets = "native"`)**:
   - `driver/` — `moonquic` + `moontls` UDP server, deterministic P-256 / mTLS certs, 16B HMAC proxy return path
   - `cluster/` — `ClusterDirectory` trait (`directory.mbt`, `types.mbt`, `route_select.mbt`, `etcd.mbt`, `redis.mbt`, `gossip.mbt`)
   - `cascade/` — Level-1 CID UDP router (`cid_router.mbt`), Level-2 32B HMAC Loopback TCP cascade (`loop_{frame,stream}.mbt`), Level-3 Raw QUIC mTLS mesh client (`mesh_quic.mbt`)
   - `server/` — Unified node runtime (`async_util.mbt`, `config{,_parse,_secrets}.mbt`, `auth.mbt`, `token_cli.mbt`, `worker_{node,loop,sub_miss}.mbt`, `peer_{bridge,control,subscribe,upstream,auth_lifecycle}.mbt`, `ws_{qmux,qmux_wire,qmux_ctrl,tls}.mbt`, `sfu_{runtime,scheduler,room_sync}.mbt`, `agent_dispatch.mbt`, `cascade_tree.mbt`, `l2_cascade.mbt`, `l3_mesh.mbt`, `metrics.mbt`, `quota_audit.mbt`, `webhook_ssrf.mbt`, `admin_http.mbt`, `supervisor{,_ebpf}.mbt`)
   - `client/` — Standalone Native QUIC/MOQT client (`moqt_client.mbt`, `subgroup_stream.mbt`, `framing.mbt`, decoupled from `cluster/`/`server/`)
   - `archive/` — Pure MoonBit `.moqa` lossless archiver, ISO BMFF CMAF fMP4 muxer, and post-DNS/IPv6 SSRF-hardened S3 SigV4 Multipart uploader (`moqa_format.mbt`, `fmp4_muxer.mbt`, `s3_ssrf.mbt`, `s3_upload.mbt`)
   - `rtmp/` — Pure MoonBit RTMP 1.0 / Enhanced RTMP chunk stream, AMF0 & FLV H.264/H.265/AAC-LC/Opus demuxer (`amf0.mbt`, `chunk_stream.mbt`, `flv_demux.mbt`)
3. **Production Binaries & C ABI Core (5 isolated Layer-3 packages)**:
   - `cmd/lunacast/` — Core server binary (`--role=standalone|router|worker`, `--server-mode=sfu|relay`, `lunacast token`). Closure is locked strictly to `{"cascade", "server"}` (zero `client/`, `ffi/`, `archive/`, `rtmp/`, `testkit/`, or `bench/*` leakage).
   - `cmd/lunacast-cli/` — Native media/AI pipe CLI & Python SDK binary stdio sidecar (`publish`/`subscribe`/`fetch --from-ms`/`probe`/`agent-stdio`).
   - `cmd/lunacast-recorder/` — Decoupled compliance recorder & VOD/DVR replay binary (`record`/`replay`).
   - `cmd/lunacast-rtmp-ingest/` — Zero-transcode OBS RTMP/RTMPS -> MOQT ingest gateway.
   - `ffi/` — Pure synchronous C ABI library (`liblunacast_core.{a,so,dylib}`, zero async runtime deps), paired with `sdk/python/` & `sdk/ts/`.
4. **Test Harness, Benchmarks & eBPF (7 packages)**:
   - `testkit/` — Thin QUIC/MOQT test harness over `client/`. Allowed only in `for "test"` imports and `bench/*`.
   - `bench/` — Reproducible benchmarks & proxies (`phase1_probe`, `phase2_udp_bench`, `phase4_relay_bench`, `wt_echo`, `lunacast_bench`, `udp_netem_proxy`).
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
python3 scripts/check_protocol_matrix.py
python3 scripts/check_deploy_manifests.py
make -C bpf selftest
moon fmt
moon info --target native
moon check --target native --deny-warn
moon check --target wasm-gc --deny-warn . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
./scripts/build_web_wasm.sh
moon test --target native
moon test --target wasm-gc . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
node scripts/test_sframe_webcrypto.mjs
./scripts/test_cli_e2e.sh
./scripts/build_ffi.sh
python3 sdk/python/tests/test_python_sdk.py -v
node --test sdk/ts/test/*.test.mjs
./examples/05_ai_voice_agent_demo.sh --smoke-check
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
./scripts/bench_chaos_k8s.sh --skip-k8s
./scripts/interop_phase2_chrome.sh
```

Enable the local pre-commit hook via:

```sh
git config --local core.hooksPath .githooks
```
