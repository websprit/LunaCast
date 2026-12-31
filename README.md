# LunaCast

[![CI](https://github.com/websprit/LunaCast/actions/workflows/ci.yml/badge.svg)](https://github.com/websprit/LunaCast/actions/workflows/ci.yml)
[![Mooncakes](https://img.shields.io/badge/mooncakes.io-websprit%2Flunacast-0ea5e9)](https://mooncakes.io/docs/websprit/lunacast)
[![Live Playground](https://img.shields.io/badge/Wasm--GC-Live_Playground-22c55e)](https://websprit.github.io/LunaCast/)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](https://github.com/websprit/LunaCast/blob/main/LICENSE)

English | [简体中文](./README.zh-CN.md)

**LunaCast** is a [MoonBit](https://www.moonbitlang.com/) relay and selective forwarding unit (SFU) for Media over QUIC. Its Sans-I/O core runs on Native and Wasm-GC. The server routes named audio, video and data tracks for conferencing, live streaming and real-time applications.

> **LunaCast source `v0.2.15`** · [Live playground](https://websprit.github.io/LunaCast/) · [Local CLI test](#send-a-track-over-loopback) · [MoonBit example](#use-lunacast-as-a-library) · [OCI meeting by invitation](#live-meeting-across-two-oci-servers) · [Downloads](https://github.com/websprit/LunaCast/releases/latest)
>
> **No invitation needed.** In a browser with WebCodecs, watch **Video TX / RX** in the playground. Turn on **Simulate Relay Congestion**. The relay forwards only video keyframes, so RX rises more slowly. Turn it off to resume normal playback. Both MoonBit Wasm-GC clients run locally with synthetic video.

**[Linux CI for release 0.2.15](https://github.com/websprit/LunaCast/actions/runs/52539961074)** passed 1,722 Native tests and 456 Wasm-GC tests. Native line coverage reached **96.76%** across the 30 LunaCast packages.

[moqa-inspect 0.1.1](https://mooncakes.io/docs/websprit/moqa_inspect@0.1.1) uses LunaCast 0.2.15 to inspect `.moqa` recordings. Its [integration tests](https://github.com/websprit/moqa-inspect/actions/runs/52549102863) read a real recording, reject a truncated copy and locate a damaged length field beyond 4 GiB.

## Send a track over loopback

On Linux or macOS, install [MoonBit](https://www.moonbitlang.com/download/) with `moonc` 1.0.0-rc3 or newer, a C compiler, Git, Bash, Python 3 and `shasum`.

**The build requires the pinned MoonQUIC submodule.** If you cloned without `--recurse-submodules` or MoonBit cannot find `vendor/moonquic`, run `git submodule update --init --recursive` at the repository root and resume at `moon update`. The GitHub source ZIP omits this submodule. Use the clone command below for a complete checkout.

```sh
git clone --recurse-submodules https://github.com/websprit/LunaCast.git
cd LunaCast
moon update
moon run --deny-warn scripts/check_toolchain.mbtx
./scripts/test_cli_e2e.sh
```

The script builds the relay and CLI, publishes three objects and compares the subscriber’s output with the input by SHA-256. It also tests encrypted video and cached retrieval. Look for `ALL_CLI_E2E_PASSED` on the last line.

<a id="live-meeting"></a>

## Live meeting across two OCI servers

**Invitation required** · [Server A · AMD64](https://138.2.113.196/meeting.html) · [Server B · ARM64](https://138.2.117.197/meeting/)

1. Ask the organizer to invite two presenters to the same room before either joins. Each needs a unique UID and personal code. Share the room’s media key separately over an authenticated channel. Keep both secrets out of URLs.
2. Open A on one device and B on the other in Chrome. Enter the same room ID and media key, then your own UID and code. Start with **Auto**, **H.264** and **720p**. Allow microphone and camera access. Check that each presenter can see and hear the other.
3. Watch the transport badge. If video stalls, [Auto](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.md#auto) can switch from WebTransport to WSS on the same server. A short pause is possible. If either connection remains slow, rejoin at **360p**. To try H.265, first check [encoder and decoder support](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.md#h265).

![Server A (AMD64) and Server B (ARM64) are peer SFUs. Each pulls media from the other over WireGuard. Only A holds invitations and issues tickets.](https://raw.githubusercontent.com/websprit/LunaCast/main/docs/meeting-cascade.svg)

- **Server A and Server B are peers for media.** Both SFUs serve participants, share visible track catalogs via Gossip and pull subscribed media over QUIC with mutual TLS. During a two-way call, check that `lunacast_cascade_bytes_total` increases on [both nodes](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.md#two-sfus-in-one-meeting).
- **Only Server A issues tickets.** Server B forwards [invitation checks](https://github.com/websprit/LunaCast/blob/main/deploy/meeting/README.md) to A. If A goes offline, neither site can admit new participants or renew tickets. There is no automatic failover.

## Build options and CI

- The default Native driver uses five C files for acceleration and platform support. Run `moon run --deny-warn scripts/build_pure.mbtx` to omit them. Both builds require the Native runtime and a C compiler. `--dispatch=pure` selects user-space routing at runtime.
- `--workers=4` starts five processes. Worker 0 coordinates the directory and a separate supervisor restarts failed workers. See the [process model](https://github.com/websprit/LunaCast/blob/main/docs/architecture.md).

CI runs on Linux and Windows for pushes and pull requests to `main`. [Run the macOS checks](https://github.com/websprit/LunaCast/actions/workflows/macos.yml) manually. The [Release workflow](https://github.com/websprit/LunaCast/actions/workflows/release.yml) builds a macOS arm64 archive only when `include_macos` is selected. If a release has no macOS archive, follow the source build instructions above.

---

## Why LunaCast?

- **Built for MoQ, Free of Legacy WebRTC Baggage**: Traditional WebRTC SFUs carry five layers of historical complexity (`SDP + ICE + DTLS + SRTP + SCTP`). LunaCast unifies real-time media pub/sub directly over **QUIC**, **WebTransport over HTTP/3** (`draft-ietf-webtrans-http3-17`), and **WebSocket `QMUX-v1`** fallback using IETF **MOQT `draft-23` + LOC `draft-05` + MSF `draft-02`**.
- **One Core, Dual Targets (Native + Wasm-GC)**: Wire codecs, session state machines, LOC fast metadata scanners, MSF catalog aggregators, and SFU schedulers are 100% Sans-I/O MoonBit. The exact same protocol core powers both the **native multi-worker server** and a **zero-host-import `wasm-gc` browser SDK** (`web/lunacast_wasm.wasm`).
- **Media forwarding** uses `#valtype` descriptors, indexed `SlotMap` lookups and read-only `BytesView` slices to share payloads across subscribers. The benchmark suite measures relay latency and live QUIC memory separately.
- **Encrypted meetings** use SFrame for media. When publishers expose audio levels or video frame markings in LOC properties, the SFU can prioritize speakers and switch video layers without reading the media. The browser hides audio levels when the meeting requires end-to-end encryption. Server-side speaker selection cannot use hidden levels.

---

## Use Cases

| Use Case | Why LunaCast Fits |
| --- | --- |
| **Interactive Video Conferencing & Collaboration** | The meeting example supports `altGroup` Simulcast switching, LOC active-speaker prioritization, Dynacast, `1080p` screen sharing and routing of end-to-end encrypted media. |
| **Live Streaming & Co-Hosting** | For online classes, live commerce and interactive broadcasts, the relay shares each payload across subscribers, serves cached keyframes to late joiners via `TrackCache` and connects regions over an L3 mTLS cascade. |
| **Cloud Gaming & Remote Desktop** | Under congestion the relay can use `RESET_STREAM` to skip to a recent keyframe. Browsers play media via WebTransport and WebCodecs. |
| **Robotics Teleoperation, Drones & V2X** | An 8-byte CID routes packets to the same worker when the client’s UDP port changes. [Example 02](https://github.com/websprit/LunaCast/blob/main/examples/02_cluster_4workers_cascade.sh) exercises port migration on loopback. Connectivity during a cellular or Wi-Fi handover depends on the network. |
| **Real-Time Multimodal AI Agents** | Low-latency duplex Opus audio, video frames, and structured event tracks between clients and cloud AI models; instant barge-in cancellation via `RESET_STREAM` with strict audio priority. |
| **Edge Surveillance & IoT Video Backhaul** | Dynacast pauses idle uplinks and `FETCH` supports short-window replay on edge gateways. |
| **High-Frequency Real-Time Data & Telemetry Pub/Sub** | MOQT namespaces (`NamespaceTrie`) and binary data tracks carry market updates, device telemetry and shared whiteboard changes. |

---

## Quick Start

<a id="relay-example"></a>

### Use LunaCast as a library

Publish one object on the `events` track under `room/demo` and check that both subscribers receive `hello` in group 2. This test runs in memory without a server. Run these commands outside the LunaCast checkout. [Mooncakes](https://mooncakes.io/docs/websprit/lunacast) installs [MoonQUIC](https://mooncakes.io/docs/websprit/moonquic) automatically.

```sh
moon new relay_demo --user local --name relay_demo
cd relay_demo
moon add websprit/lunacast@0.2.15
mkdir demo
cd demo
```

In the new `demo` directory, save the following as `moon.pkg`.

```moonbit
import {
  "websprit/lunacast/moqt/wire",
  "websprit/lunacast/relay",
} for "test"

supported_targets = "all"
```

Save the following test as `readme_test.mbt` in the same directory.

```moonbit
///|
test "one publication reaches two subscribers" {
  let engine = @relay.RelayEngine::new()
  let source = engine.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"demo"], },
    name: b"events",
  }
  assert_true(engine.register_publisher(source, track, 1UL) is Some(_))
  let viewers = [engine.add_peer().unwrap(), engine.add_peer().unwrap()]
  for viewer in viewers {
    assert_true(engine.subscribe(viewer, 0UL, track) is Ok(..))
  }
  // MOQT datagram with track alias 1, group 2 and payload "hello".
  let input = @wire.parse_object_datagram(b"\x0c\x01\x02hello"[:]).unwrap()
  assert_eq(engine.on_object_chunk(source, input, 10UL), 2)
  for viewer in viewers {
    guard engine.poll_peer_next(viewer, 11UL) is SendDatagram(raw) else {
      fail("expected a forwarded datagram")
    }
    let output = @wire.parse_object_datagram(raw).unwrap()
    assert_eq(output.data, b"hello"[:])
    assert_eq(output.group_id, 2UL)
  }
}
```

Run both commands in `demo`. Each should print `Total tests: 1, passed: 1, failed: 0.` The transport driver and server require Native.

```sh
moon test --target native --deny-warn
moon test --target wasm-gc --deny-warn
```

### Download prebuilt tools

Check the [release page](https://github.com/websprit/LunaCast/releases/latest) for available versions and assets. Linux x86-64 and macOS arm64 archives contain the default tools in `bin/`, the portable server and CLI in `pure/`, and browser files in `web/`. The optional macOS arm64 build targets macOS 15 or later. Windows x86-64 archives contain native executables in `bin/`, browser files in `web/`, and deployment templates in `deploy/windows/`. Running as a Windows service requires a wrapper. See the [Windows deployment notes](https://github.com/websprit/LunaCast/blob/main/deploy/windows/README.md). To verify all assets, download the complete set to one directory and run `shasum -a 256 -c SHA256SUMS.txt`. See the [source build guide](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.md) for other platforms.

### Build from source

Source builds use a pinned [MoonQUIC checkout](https://github.com/websprit/moonquic/commit/a1ef57162af207bde2e471d69190561d4e5f86c8) with the rc3-compatible `Pacer` declaration. Library users get [`websprit/moonquic@0.4.2`](https://mooncakes.io/docs/websprit/moonquic) with the same transport algorithms. Clone with `git clone --recurse-submodules https://github.com/websprit/LunaCast.git`. After pulling changes, update and verify the submodule before building.

```sh
git submodule update --init --recursive
moon update
python3 scripts/check_package_boundaries.py
```

Run MoonBit commands from the repository root. The fork includes the PTO and BBR fixes and keeps NewReno as the default. The workspace includes LunaCast, MoonQUIC and a [consumer example](https://github.com/websprit/LunaCast/tree/main/examples/consumer). With Git and `unzip` available, stage the intended files and run `moon run scripts/check_mooncakes.mbtx` to verify the ZIP against the index, run the example using the extracted library and check the installed transport manifest. After publishing, run `moon run --deny-warn scripts/check_mooncakes.mbtx -- --published` from the matching source tag. It installs both modules from the registry and runs the README example and dual-target tests outside the checkout.

### Choose a server build

The default Native build uses LunaCast C bindings for socket helpers, UDP batching, optional packet protection acceleration, eBPF and external QUIC engines. The portable build stages only MoonBit sources for the server, CLI and built-in MoonQUIC transport. Both use the MoonBit Native runtime, a C compiler and the platform I/O provided by `moonbitlang/async`.

```sh
moon run --deny-warn scripts/check_toolchain.mbtx
moon build --target native --release cmd/lunacast cmd/lunacast-cli
moon run --deny-warn scripts/build_pure.mbtx
_build/pure/bin/lunacast --version
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure --cluster
```

The portable build needs `nm` and writes to `_build/pure/bin/` without changing the main build. Use `--quic-engine=moonquic --dispatch=pure`. The dispatch flag selects user-space routing in either binary. With four workers, one supervisor and four workers run the same executable. Worker 0 manages directory coordination. See the [architecture](https://github.com/websprit/LunaCast/blob/main/docs/architecture.md) for the trade-offs and [local container builds](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.md) for the server, recorder and RTMP gateway.

### Publish and subscribe locally

Run [`./scripts/test_cli_e2e.sh`](https://github.com/websprit/LunaCast/blob/main/scripts/test_cli_e2e.sh) from the repository root with Bash, Python 3 and `shasum` available. The script starts a local relay, sends three objects on the `data` track in the `cli/plain/test` namespace and compares the subscriber’s output with the original input using SHA-256. It also checks encrypted delivery and cached retrieval. A successful run ends with `ALL_CLI_E2E_PASSED`.

To capture a fixed number of objects, run `lunacast-cli subscribe --output <path> --max-objects <N>` with a positive count. This requests an ascending range from the beginning. The CLI reorders up to 32 objects or 8 MiB of payloads and properties across QUIC streams. After `PUBLISH_DONE`, it waits for outstanding streams within the idle timeout. With `--timeout-ms 0`, live reception has no idle timeout. The initial subscription and the wait for late streams still have five-second limits. Use `--rendezvous-ms` to set the publisher wait independently from 0 to 30000 ms. Zero retains a network response timeout and requests an immediate answer for a missing track (error 16). A positive wait that expires returns error 2. The default follows the initial subscription timeout.

A short capture, an interrupted subscription, a subgroup reset or an object that precedes already written data causes a nonzero exit. The partial file remains available. Standard output and open-ended subscriptions still emit each receive batch immediately.

For a short data file, start subscribers first and publish with `--media-kind data --input <path>`. The publisher advertises a 5 s replay window by default. Set `--data-replay-ms 0` to disable caching. A finite capture of CLI data with line, raw or len32 framing must start at group 1, object 0 and be contiguous. A later group cannot silently replace the first one.

Replay is bounded by time, the shared cache budget, the track limit (1 MiB by default) and the cross-worker snapshot (256 chunks). For a longer transfer, keep `publish --input -` open, wait for every subscriber to create a distinct, previously absent output file, then write the first byte. Use an explicit readiness message across hosts and a deadline. Check the exit codes and compare the files.

For `publish --framing len32`, each big-endian length precedes a payload of at most 16 MiB. A truncated header or payload, or a length above the limit, ends the publication with a nonzero exit and a byte offset on stderr. Complete frames may already have reached subscribers.

If another publisher owns the track, `publish` immediately reports MOQT error 10 by default. Use `--publish-wait-ms 35000` to allow time for the old connection to expire. The maximum is 120000 ms. The CLI waits for confirmation before reading input, stops immediately on authorization errors and attempts a graceful connection close on exit.

Use `publish --media-kind audio` or `await client.publish_track("room/demo/alice", "speech", 1, media_kind="audio")` with the Python SDK. Custom audio tracks are live-only. `FETCH` returns `NOT_SUPPORTED`. Later objects inherit the declared kind. The sidecar rejects a conflicting kind. If omitted at publication, the first object selects the kind and defaults to audio. Update the Python SDK, CLI and relay together. The SDK refuses to publish through older CLIs that lack track type support.

### Choose a QUIC engine

The public listener accepts `--quic-engine=moonquic|msquic|quiche|picoquic`. MoonQUIC remains the built-in default. The other three require the [Linux plugin image](https://github.com/websprit/LunaCast/blob/main/docs/quic-engines.md), `--workers=1` and `--dispatch=pure`. Check `quic_engine` and `quic_cc` in the ready line after a restart. See the [Kubernetes and Chrome comparison](https://github.com/websprit/LunaCast/blob/main/docs/performance.md#quic-engines).

MoonQUIC and picoquic default to NewReno. MsQuic and quiche default to Cubic. Select `--quic-cc=bbr` independently for `lunacast`, `lunacast-cli`, `lunacast-recorder` or `lunacast-rtmp-ingest`. The server setting applies to its public listener. Native clients and the internal mTLS mesh use MoonQUIC. Browser uplinks choose their own controller. The `quic_cc` value in `lunacast-cli probe --json` describes the client.

### Run the examples

These checks run unattended. For an interactive browser demo, run 03 or 04 without `--smoke-check` and press Ctrl+C when done. Example 06 uses a built-in RTMP publisher and requires no OBS installation.

```sh
# 1) Single-node authenticated SFU + built-in 'lunacast token' JWT minting + MSF Catalog + Mute/Kick
./examples/01_single_node_jwt_room.sh

# 2) One supervisor and four workers on a single port (--dispatch=pure), L2 cascade and NAT migration
./examples/02_cluster_4workers_cascade.sh

# 3) Check the simulcast server and Wasm-GC SDK
./examples/03_browser_simulcast_demo.sh --smoke-check

# 4) Check local HTTPS meeting access
./examples/04_browser_meeting_demo.sh --smoke-check

# 5) Real-Time AI Voice Agent (HMAC agent.dispatch, MSF eventtimeline, RESET_STREAM Barge-In)
./examples/05_ai_voice_agent_demo.sh --smoke-check

# 6) RTMP to MOQT ingest, .moqa and CMAF recording, VOD replay and DVR seek
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
```

### Play the received H.264 video through MediaMTX

[Example 07](https://github.com/websprit/LunaCast/blob/main/examples/07_mediamtx_rtsp.mbtx) makes H.264 received over LunaCast available to RTSP players. FFmpeg copies the video into an RTSP stream and publishes it to MediaMTX. Install FFmpeg with `libx264` and [MediaMTX v1.23.0](https://github.com/bluenviron/mediamtx/releases/tag/v1.23.0), put both executables on `PATH`, and run this from the repository root.

```sh
moon run --target native --deny-warn examples/07_mediamtx_rtsp.mbtx
```

The script compares the original H.264 bytes with the ten reassembled MOQT objects. A second FFmpeg process reads the RTSP stream over TCP and compares all ten decoded frames pixel by pixel. Look for `MEDIAMTX_RTSP_PASSED`. The example uses synthetic video on loopback and needs no camera.

### Exchange media objects with another MoonBit implementation

[Example 08](https://github.com/websprit/LunaCast/blob/main/examples/consumer/core/moq_mbt_test.mbt) uses [OJII3/moq-mbt 0.9.0](https://mooncakes.io/docs/OJII3/moq-mbt@0.9.0) to encode eight datagrams. LunaCast forwards each one to two subscribers. The other codec decodes all 16 outputs and checks the assigned track aliases, properties and payloads.

```sh
moon test --target native --deny-warn examples/consumer/core/moq_mbt_test.mbt
moon test --target wasm-gc --deny-warn examples/consumer/core/moq_mbt_test.mbt
moon test --target js --deny-warn examples/consumer/core/moq_mbt_test.mbt
```

The third command also needs Node.js. Each target should print `RELAY_INTEROP 16`. The tests also compare 216 datagram encodings and 1,296 subgroup headers in both directions. The implementations share these media formats. Their session handshakes use different drafts (22 and 23), so the example runs in memory. Only the example's tests import `moq-mbt`.

> Use [the meeting guide](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.md) for local testing and [the VM runbook](https://github.com/websprit/LunaCast/blob/main/deploy/meeting/README.md) for invitation-only meetings. Never expose the development issuer.

<a id="room-setup"></a>

### Issue room tokens and start the server manually

Use one Bash terminal for this section and the [video example](#native-media--ai-pipeline-cli-lunacast-cli). From a source checkout run the first three lines to build and select both programs. From an extracted release skip those lines and set `LUNACAST=./bin/lunacast` and `CLI=./bin/lunacast-cli`, or use `./pure/` for both. Use the same version for all workers on a node.

OpenSSL generates a temporary signing seed. Alice can publish under `room/demo/alice`. Bob has read-only access to the room. Both tickets last ten minutes. Keep the tickets and signing seed out of command arguments, logs and source files.

```sh
moon build --target native --release cmd/lunacast cmd/lunacast-cli
LUNACAST=./_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe
CLI=./_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe

ADDR=127.0.0.1:4433
export LUNACAST_AUTH_ED25519_SEED_HEX="$(openssl rand -hex 32)"
VERIFY_KEY="$("$LUNACAST" token --print-ed25519-pub)"
ALICE_JWT="$("$LUNACAST" token --alg=EdDSA --sub=alice --room=demo --sources=camera,microphone --ttl-sec=600)"
BOB_JWT="$("$LUNACAST" token --alg=EdDSA --sub=bob --room=demo --can-publish=false --ttl-sec=600)"
unset LUNACAST_AUTH_ED25519_SEED_HEX

LUNACAST_AUTH_JWT_ED25519_PUB="$VERIFY_KEY" \
LUNACAST_CLUSTER_SECRET="$(openssl rand -hex 32)" \
LUNACAST_CERT_SEED="$(openssl rand -hex 32)" \
LUNACAST_ADMIN_TOKEN="$(openssl rand -hex 32)" \
LUNACAST_AUTH_REQUIRED_ROOT=room \
"$LUNACAST" --role=standalone --dispatch=pure --workers=4 \
  --listen="$ADDR" --admin-http=127.0.0.1:0 --auto-room-catalog=true &
SERVER_PID=$!
```

Wait for `LUNACAST_READY` before continuing. The server generates a development certificate from `LUNACAST_CERT_SEED`. Use `--insecure-dev-cert` only for this loopback test. For a server with a trusted certificate, use its DNS name and specify the CA bundle with `--ca-cert /path/to/ca.pem` and the matching `--sni`.

> **Secure-by-Default Runtime Policy**:
> - Issue new tickets with matching `iss` and `aud` (defaults `lunacast` and `lunacast-moq`), `nbf` and `exp`. Maximum validity is 12 hours. The production issuer uses 10-minute Ed25519 tickets. HS256 requires at least 32 bytes of random key material.
> - The example binds to loopback. Public browser meetings require authentication, exact HTTPS origins, a persistent revocation journal and a trusted TLS frontend. Keep admin and telemetry on loopback. Use TLS for remote etcd, Redis and webhooks.

---

## Architecture Overview

See [docs/architecture.md](https://github.com/websprit/LunaCast/blob/main/docs/architecture.md) for the complete `v0.2.15` engineering blueprint.

![LunaCast v0.2 Panoramic Architecture](https://raw.githubusercontent.com/websprit/LunaCast/main/docs/architecture-overview.svg)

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

### Benchmark results

| Test | Measurement | Source |
| --- | --- | --- |
| 100 live QUIC subscribers | RSS increase per connection of 59.80 KiB on Ubuntu and 58.56 KiB on macOS | [CI, 2026-12-13](https://github.com/websprit/LunaCast/actions/runs/49037961413) |
| Four engines, BBR, SFrame and 10 subscribers | At 5%, 10% and 20% loss, MoonQUIC delivered 15,000/15,000 frames per profile. Median write-to-receipt P99 was 306, 411 and 579 ms. | [Native matrix](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/media-quic-20261213.md) |
| MoonQUIC `7a7e132`, clean path, 100 subscribers | One and six workers each delivered 37,500/37,500 frames in three trials. Median receive rates were 993.64 and 994.43 Mbps. | [Local fan-out](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/media-quic-20261213.md) |
| Chrome, 20% loss, ten 10-minute calls per group | Ordinary adaptive video passed 10/10 and the original FETCH-only mode passed 9/10. Median draw P99 was 359.6 and 359.3 ms, median match 96.87% and 97.21%, and longest gap 797.5 and 1054.3 ms respectively. | [Reference recovery](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/reference-recovery-20261213.md) |
| Chrome, 20% loss, four-frame XOR (v2, paired test) | In a separate paired test, XOR passed 10/10 with 347.25 ms median draw P99 and a 943.4 ms longest gap. Median PSNR fell by 3.95 dB compared with the paired FETCH group. | [Reference recovery](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/reference-recovery-20261213.md) |

The default meeting preset stays the same. Live WebTransport calls request low-latency sending and retry a camera reference once if opening its stream fails. In an SFrame-encrypted WebTransport call, choose `adaptive-repair` on both ends to adjust keyframe bitrate to the send backlog, protect the keyframe tail with parity and skip FETCH requests unlikely to help the decoder. See the [keyframe recovery comparison](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/keyframe-recovery-20261213.md).

Two experimental [meeting presets](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.md) build on `adaptive-repair`. Use `adaptive-fetch` to time FETCH requests according to how many frames are waiting to decode. Choose `adaptive-sliding` to add overlapping parity windows for camera deltas. In [ten-minute comparisons](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/sliding-recovery-20261213.md), the combined build shortened the worst gap without a consistent draw P99 improvement.

In an encrypted WebTransport call, select `adaptive-idr` on both ends to try adaptive shard widths, up to three keyframe parity equations and delivery receipts. Set `LUNACAST_QUIC_MEDIA_POLICY=keyframe` separately on the SFU for MoonQUIC downlink retry scheduling. Both are off by default. See the [test guide](https://github.com/websprit/LunaCast/blob/main/docs/media-recovery.md) and [results](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/stream-open-20261214.md).

See the [performance guide](https://github.com/websprit/LunaCast/blob/main/docs/performance.md) for test conditions, per-run data, limits and reproduction commands.


---

## Package & Directory Layout

Package boundaries follow a strict four-layer DAG enforced by [`scripts/check_package_boundaries.py`](https://github.com/websprit/LunaCast/blob/main/scripts/check_package_boundaries.py) (see [`AGENTS.md`](https://github.com/websprit/LunaCast/blob/main/AGENTS.md)):

| Path | Responsibility | Targets |
| --- | --- | --- |
| `.`, `cid/`, `webtransport_h3/` | Version metadata, 8B two-level routing CID (`SplitMix64`), HTTP/3 WebTransport (`draft-17` + Chrome compat) | Native, Wasm-GC |
| `moqt/{wire,session}/`, `loc/`, `msf/`, `sframe/` | MOQT `draft-23` wire codecs, session & §8.8 Token Alias FSM, LOC `0x0B` fast metadata, MSF `draft-02` catalog + GZIP, IETF `RFC 9605` / `RFC 10079` SFrame E2EE | Native, Wasm-GC |
| `relay/` | Zero-copy `RelayEngine`, TTL + $O(1)$ LRU `TrackCache`, two-level `PeerPacer`, atomic `altGroup` track rebinding | Native, Wasm-GC |
| `sfu/` | `ActiveSpeakerObserver`, `DynacastController`, water-filling `PeerBandwidthAllocator`, `SimulcastSwitcher`, `RoomManager` | Native, Wasm-GC |
| `wasm_sdk/` & `web/` | Scalar-ABI `foreign_library` SDK (`LunaClient`, `EventTimeline`, `SubgroupAborted`, 500 ppm `SlewClock`) & zero-bundler `playground.html` / `meeting.html` / `watch.html` (H.264, optional H.265, AAC-LC/Opus) | Wasm-GC / Browser |
| `driver/`, `cluster/`, `cascade/`, `server/` | UDP QUIC/mTLS driver, `etcd`/`redis`/`gossip`/`standalone` directory, L1/L2/L3 + 3-tier tree cascade, JWT auth (`e2ee-ctrl` admin guard), WS `QMUX-v1`, Room HTTP/Webhooks & `agent.dispatch` | Native |
| `client/`, `archive/`, `rtmp/`, `ffi/`, `sdk/` | Layer-2 Native QUIC client, `.moqa`/CMAF/S3 SigV4 archive, pure MoonBit RTMP/FLV demuxer, pure sync C ABI (`liblunacast_core`), Python `asyncio` & `@lunacast/client` TS SDKs | Native / Polyglot |
| `cmd/{lunacast,lunacast-cli,lunacast-recorder,lunacast-rtmp-ingest}/` | Isolated production binaries: core server (`lunacast`), FFmpeg/AI pipe & sidecar CLI (`lunacast-cli`), compliance recorder/VOD replay (`lunacast-recorder`), zero-transcode RTMP/RTMPS ingest (`lunacast-rtmp-ingest`) | Native |
| `deploy/`, `examples/`, `bpf/`, `bench/`, `testkit/` | Helm Chart, Grafana (26 metrics), PrometheusRule/ServiceMonitor, K8s/systemd/Windows (`check_deploy_manifests.py`), runnable examples, Linux eBPF router, chaos/netem benchmarks & test harness | Native / Ops |

---

## Roadmap

- [x] **Phase 0 — Bootstrap**: Repository setup, architectural boundaries, and bilingual blueprints.
- [x] **Phase 1 — Transport benchmarks** cover packet protection and the `moonquic` + `moontls` stack in `bench/phase1_probe`.
- [x] **Phase 2 — WebTransport over HTTP/3** includes `webtransport_h3`, `driver`, `cid`, `bench/wt_echo`, UDP benchmarks and headless Chrome tests.
- [x] **Phase 3 — Sans-I/O MOQT core** implements `moqt/{wire,session}` (draft-23), `loc` (draft-05) and `msf` (draft-02) with 100k fuzz cases. CI runs seven `imquic` cases per transport (Raw QUIC and WebTransport), both individually and continuously, and verifies object contents on direct publication, on-demand pulls and recovery against our pinned [`websprit/imquic`](https://github.com/websprit/imquic/tree/lunacast-interop) fork of `meetecho/imquic` `134ccba` (which adds only GLib event-loop and shutdown lifecycle synchronization; protocol codecs, deadlines and TAP assertions are unchanged). On both Linux x86-64 and ARM64, CI runs two 26-stage release rounds under batch scheduling and two full 26-stage rounds under default Linux scheduling. Any failed round blocks release, including a crash or GLib critical error after a complete TAP report. See the [reproduction guide](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.md) and [interop test results for `ea86cca`](https://github.com/websprit/LunaCast/actions/runs/52204370195). For full logs, look for `lunacast-<version>-imquic.zip` in the [release assets](https://github.com/websprit/LunaCast/releases/latest) for that version.
- [x] **Phase 4 — MoQ Relay Engine**: Implemented zero-copy `RelayEngine`, a per-worker 64 MiB default LRU `TrackCache` / `FETCH`, and two-level `PeerPacer` shedding (`bench/phase4_relay_bench`).
- [x] **Phase 5 — Multi-Process Cluster & Cascading**: Implemented `cluster` (`etcd`/`redis`/`gossip`/`standalone`), L2 32B Loopback TCP + L3 Raw QUIC mTLS cascade, `SIGKILL` survival, and `GOAWAY` drain (`bench/lunacast_bench`, `bpf/`).
- [x] **Phase 6 — SFU Layer, Browser Wasm-GC SDK & Deploy Manifests**: Implemented `sfu/`, `wasm_sdk/` (`web/lunacast_wasm.wasm`), `web/` WebTransport + WS `QMUX-v1` + WebCodecs stage, HS256/EdDSA/JWK JWT auth, Room Admin APIs + SSRF-safe HMAC Webhooks, and K8s/systemd manifests.
- [x] **Phase 7 — True Multi-Track Simulcast, Token CLI & Delivery Polish**: Wired atomic MSF `altGroup` cross-track IDR cutover (`rebind_subscription_track`), built-in `lunacast token` CLI, dual-rendition browser Simulcast with synthetic fallback, and runnable `examples/`.
- [x] **Evolution Stages 1–4 — Protocol Conformance, Cluster Governance, Pure Relay & Native CLI Ecosystem**: Added machine-checked `docs/protocol-matrix.json`, 4-package Fuzz/conformance suites, MoonBit <-> WebCrypto flat dual-slot SFrame epoch rotation & E2EE hidden audio-level privacy mode, backward-compatible `LO`/`LS` `hop_path`/cost/`node_epoch` fencing, multi-tenant quotas + `429` rate limits + redacted `[AUDIT]` JSON, `--server-mode=relay` pure MoQ mode, whole-node L2 Prometheus histogram aggregation, rootless `scripts/bench_netem_matrix.sh`, Layer 2 `client/`, and `cmd/lunacast-cli` (`publish` / `subscribe` / `fetch` / `probe` for FFmpeg & AI pipes).
- [x] **v0.2 Stages 5–8 — Standards, AI Agents, Live Streaming/Recording & Enterprise K8s Operations**: Added MOQT `draft-23` Range Filters (`0x25–0x29`), standard `moq-secure-objects` + LOC `0x0A`, MSF `eventtimeline`/`mediatimeline`, dynamic WT flow-control credits & SVC `LID+TID` shedding (Stage 5); pure sync C ABI (`ffi/`), Python `asyncio` & `@lunacast/client` TS SDKs, Barge-In `RESET_STREAM`, and HMAC `agent.dispatch` (Stage 6); `archive/` + `cmd/lunacast-recorder` (`.moqa`/CMAF/S3 SigV4/DVR + `● REC` compliance marker) and `rtmp/` + `cmd/lunacast-rtmp-ingest` + browser AAC-LC `web/watch.html` (Stage 7); 3-tier `Edge->Mid->Origin` `--cascade-reannounce` tree routing, admin-only `e2ee-ctrl` PCS coordinator, Grafana/PrometheusRule/Helm Chart, and `scripts/bench_chaos_k8s.sh` (Stage 8).

---

<a id="cli-video"></a>

## Native Media & AI Pipeline CLI (`lunacast-cli`)

Continue in the [same terminal](#issue-room-tokens-and-start-the-server-manually) with FFmpeg built with `libx264`. The commands generate a ten-frame H.264 sample, subscribe as Bob, then publish as Alice. Both clients use Alice’s SFrame publisher ID and the same fresh passphrase. The server receives neither the passphrase nor the signing seed.

```sh
BOB_JWT="$BOB_JWT" "$CLI" probe --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT --json
DEMO="$(mktemp -d)"
E2EE_PASS="$(openssl rand -hex 32)"
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=160x90:rate=5 \
  -frames:v 10 -c:v libx264 -threads 1 -tune zerolatency -g 10 -f h264 "$DEMO/input.h264"

BOB_JWT="$BOB_JWT" E2EE_PASS="$E2EE_PASS" "$CLI" subscribe \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns room/demo/alice --track video-sframe --media-kind video --framing raw \
  --sframe-room demo --sframe-publisher alice --sframe-passphrase-env E2EE_PASS \
  --max-objects 10 --timeout-ms 5000 --output "$DEMO/live.h264" &
SUB_PID=$!
sleep 0.3
ALICE_JWT="$ALICE_JWT" E2EE_PASS="$E2EE_PASS" "$CLI" publish \
  --addr "$ADDR" --insecure-dev-cert --token-env ALICE_JWT \
  --ns room/demo/alice --track video-sframe --media-kind video --framing annexb \
  --sframe-room demo --sframe-publisher alice --sframe-passphrase-env E2EE_PASS \
  --input "$DEMO/input.h264" --hold-ms 4000 &
PUB_PID=$!
wait "$SUB_PID"
cmp "$DEMO/input.h264" "$DEMO/live.h264" && echo LIVE_OK

BOB_JWT="$BOB_JWT" E2EE_PASS="$E2EE_PASS" "$CLI" fetch \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns room/demo/alice --track video-sframe --media-kind video --framing raw \
  --sframe-room demo --sframe-publisher alice --sframe-passphrase-env E2EE_PASS \
  --start-group 1 --end-group 1 --timeout-ms 3000 --output "$DEMO/cache.h264"
cmp "$DEMO/input.h264" "$DEMO/cache.h264" && echo FETCH_OK
wait "$PUB_PID"
```

Look for `LIVE_OK` and `FETCH_OK`. Each compares the decrypted video byte for byte with the input. The second read uses a new connection while the publisher remains online. Play it with `ffplay -f h264 "$DEMO/live.h264"` if available. Stop the local server and clear the credentials when finished.

```sh
unset ALICE_JWT BOB_JWT E2EE_PASS VERIFY_KEY
kill "$SERVER_PID"
wait "$SERVER_PID" || [ "$?" -eq 143 ]
unset SERVER_PID
```

---

## Browser and TypeScript SDK

Run `./scripts/build_web_wasm.sh` to build the browser files and stage the same runtime for `sdk/ts`. In `sdk/ts`, run `npm pack` to rebuild and package the SDK. When lifecycle scripts are disabled, run the build before `npm pack --ignore-scripts`. The archive includes `@lunacast/client`, `/timeline`, `/e2ee` and the `@lunacast/client/lunacast_wasm.wasm` asset. Serve that asset beside the page or pass its URL or bytes as `wasmUrl` to `LunaCastSession`.

For a connected session, `await session.publishConfirmedTrack(["room", "demo", "alice"], "audio", 1n, {timeoutMs: 5000})` returns the request stream ID after the write and acknowledgement. Use `delays` and `onRetry` to control retries for a busy track. A timeout closes the session. Reconnect before publishing again. `await session.unpublishTrack(id, {timeoutMs: 2000})` returns `false` if cleanup times out.

## Verification & Toolchain

Use **`moonc` 1.0.0-rc3 or newer** on Linux (x86-64 or arm64) or macOS (Apple Silicon). Install the [MoonBit toolchain](https://www.moonbitlang.com/download/). To reproduce the checked-in `.mbti` files, use `moon 0.1.20261218` and `moonc v1.0.0-rc3+59b6157b9`. The rc2 toolchain uses a different generated header. The version check reads the compiler version separately from the CLI version.

For the full checks below, also install Make, Clang, OpenSSL, curl and Chrome or Chromium. Use Node.js 24 with npm for the SDK tests. They load the generated Wasm-GC module and install an npm tarball into a temporary project offline. Node.js 18 cannot load this module.

Linux CI requires **95% Native line coverage overall**, **90% in each of the 30 LunaCast packages** and **98% in each of the 11 cross-target core packages** listed in the Wasm-GC checks below. The total counts executable lines across all packages, including the root, four commands and six benchmarks. The two WSS files `server/ws_tls.mbt` and `server/ws_qmux.mbt` each have an additional 80% minimum.

Run `moon run --deny-warn scripts/check_coverage.mbtx` from a Git checkout. It builds the worker and benchmark binaries in a fresh directory, starts local processes on loopback and exercises worker replacement. On Linux and macOS, the driver tests use `cc` to build a temporary QUIC plugin even in a regular `moon test --target native` run. The coverage run enables media and group diagnostics on synthetic test tracks. The report includes each package's lines exercised by any test in this Native run. It excludes external dependencies and counts hits in the instrumented test processes only.

The check compares exact counts before rounding and saves `_build/coverage/native.json`. To recheck that report against the same source revision, run `moon run --deny-warn scripts/check_coverage.mbtx -- --report _build/coverage/native.json`.

```sh
moon version --all
node --version
npm --version
git submodule update --init --recursive
moon update
moon run --deny-warn scripts/check_toolchain.mbtx
python3 scripts/check_package_boundaries.py
python3 scripts/check_protocol_matrix.py
python3 scripts/check_deploy_manifests.py
make -C bpf selftest
./scripts/build_web_wasm.sh
moon check --target native --deny-warn
moon check --target wasm-gc --deny-warn . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
moon test --target native
moon run --deny-warn scripts/check_coverage.mbtx
moon test --target wasm-gc . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
moon test --target native --release -j 2
moon test --target wasm-gc --release . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
node scripts/test_sframe_webcrypto.mjs
./scripts/interop_phase2_chrome.sh
python3 scripts/e2e_chrome_invites.py
python3 scripts/test_demo_startup.py
LUNACAST_E2E_LOOPBACK_WORKERS=4 python3 scripts/e2e_chrome_meeting.py
./scripts/test_cli_e2e.sh
moon run --deny-warn scripts/test_cli_capture.mbtx
moon run --deny-warn scripts/test_cli_capture.mbtx -- --cluster
moon run --deny-warn scripts/check_loc_allocations.mbtx
./scripts/build_ffi.sh
python3 sdk/python/tests/test_python_sdk.py -v
node --test sdk/ts/test/*.test.mjs
./examples/05_ai_voice_agent_demo.sh --smoke-check
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
./scripts/bench_chaos_k8s.sh --skip-k8s
QUICK=1 ./scripts/bench_netem_matrix.sh
```

For [local Kubernetes verification](https://github.com/websprit/LunaCast/blob/main/docs/performance.md#local-k8s), run `./scripts/verify_local_k8s.sh` on OrbStack with Google Chrome installed. Set `IMQUIC_EXAMPLES_DIR` to include independent interoperability tests. The script prints the results directory and deletes its temporary namespace on exit.

The [build and interoperability guide](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.md) lists the external revisions, both interop modes, the allocation check and image overrides.

---

## License

LunaCast is licensed under [Apache-2.0](./LICENSE). [NOTICE](./NOTICE) lists design references, adaptations and upstream notices.
