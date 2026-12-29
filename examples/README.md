# LunaCast Runnable Examples

English | [简体中文](./README.zh-CN.md)

From the repository root, run `git submodule update --init --recursive`, `moon update`, then `python3 scripts/check_package_boundaries.py` to verify MoonQUIC. The [consumer example](./consumer) uses the public protocol and transport APIs. Run `moon test --target native examples/consumer/core examples/consumer/transport` and `moon test --target wasm-gc examples/consumer/core`. To test a published library, copy `examples/consumer` from the corresponding release tag outside the checkout and run `moon update` first. The main branch can reference an upcoming version.

These scripts build from source. Example 02 passes an ephemeral certificate seed as a command-line argument. Examples 05 and 06 use fixed test credentials, and 06 passes tokens to subprocesses on the command line. Run them in an isolated local environment and keep production credentials separate. See the [meeting guide](../docs/meeting-guide.md) for LAN testing and deployment.

| Script | Scenario | Command |
| --- | --- | --- |
| [`01_single_node_jwt_room.sh`](./01_single_node_jwt_room.sh) | Single-node authenticated SFU, built-in `lunacast token` EdDSA (Ed25519) JWT minting, synthesized MSF `altGroup` catalog fetch, one-way Mute redline (`403` on remote Unmute), and instant Kick revocation. | `./examples/01_single_node_jwt_room.sh` |
| [`02_cluster_4workers_cascade.sh`](./02_cluster_4workers_cascade.sh) | One supervisor and four workers share a UDP port with user-space CID routing (`--workers=4 --dispatch=pure`). The example exercises L2 fan-out over loopback TCP with a 32-byte header and live client port migration. | `./examples/02_cluster_4workers_cascade.sh` |
| [`03_browser_simulcast_demo.sh`](./03_browser_simulcast_demo.sh) | Compiles `web/lunacast_wasm.wasm` and launches a live browser conferencing stage (`WebTransport` + `WS QMUX-v1` fallback + Annex-B `WebCodecs` + synthetic canvas fallback) with pre-minted URLs for Alice (`180p+360p` Simulcast), Bob (`300 kbps` capped -> `180p`), and Carol (uncapped -> `360p`). Add `--smoke-check` for a non-interactive readiness check. | `./examples/03_browser_simulcast_demo.sh` |
| [`04_browser_meeting_demo.sh`](./04_browser_meeting_demo.sh) | Development only. Defaults to loopback. `--e2e` uses HTTPS and a random access code. On a trusted LAN, opt in with `--bind=0.0.0.0`. Interactive LAN use also requires `LUNACAST_MEETING_ACCESS_CODE` (16+ characters). Use the [VM runbook](../deploy/meeting/README.md) for private invitations. | `./examples/04_browser_meeting_demo.sh --e2e` |
| [`05_ai_voice_agent_demo.sh`](./05_ai_voice_agent_demo.sh) | Realtime AI Voice & Multimodal Agent (`ai_agent_echo.py` + `sdk/python`): verifies HMAC-signed `agent.dispatch` webhooks, MSF Catalog auto-discovery, streaming 48kHz TTS Subgroup audio + `eventtimeline` subtitles, and Barge-In `RESET_STREAM(CANCELLED=0x0)`. | `./examples/05_ai_voice_agent_demo.sh --smoke-check` |
| [`06_obs_rtmp_to_moq_demo.sh`](./06_obs_rtmp_to_moq_demo.sh) | Verifies recorder presence, `.moqa` and CMAF output, file permissions, VOD replay and DVR seek. A built-in RTMP publisher then sends test data and the subscriber checks the exact H.264 Annex-B bytes. Without `--smoke-check` the script builds the four programs and prints their paths. | `./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check` |
| [`07_mediamtx_rtsp.mbtx`](./07_mediamtx_rtsp.mbtx) | Pass ten H.264 frames from LunaCast to MediaMTX and verify RTSP playback. | `moon run --target native --deny-warn examples/07_mediamtx_rtsp.mbtx` |
| [08 · moq-mbt](./consumer/core/moq_mbt_test.mbt) | Exchange media with moq-mbt and verify delivery to two subscribers. | `moon test --target native --deny-warn examples/consumer/core/moq_mbt_test.mbt` |

## Play the received H.264 video through MediaMTX

Add FFmpeg with `libx264` and [MediaMTX v1.23.0](https://github.com/bluenviron/mediamtx/releases/tag/v1.23.0) to `PATH`. Run example 07 from the repository root. It builds the Native server and CLI, and uses a temporary directory, ephemeral loopback ports and synthetic video.

1. FFmpeg generates one second of 160×90 H.264 video. `lunacast-cli publish` sends it in Annex B format on `studio/camera`. The subscriber collects ten objects and compares the bytes with the source.
2. FFmpeg copies the captured video without re-encoding and [publishes it](https://mediamtx.org/docs/publish/ffmpeg) on a loop to `/camera` in MediaMTX. FFmpeg bridges MOQT and RTSP. Only RTSP over TCP is enabled in MediaMTX.
3. A second FFmpeg process [plays the RTSP stream](https://mediamtx.org/docs/read/ffmpeg). The script compares the decoded YUV420P pixels of all ten frames against the original clip. It prints `MEDIAMTX_RTSP_PASSED` when both comparisons pass and cleans up the processes and temporary files on exit.

## Cross-check the two MoonBit codecs

[OJII3/moq-mbt](https://github.com/OJII3/moq-mbt) (MIT, draft 22) provides the independent encoder and decoder. The consumer module pins version 0.9.0 and imports only its protocol package for tests. The LunaCast library and production binaries have no dependency on it.

1. Run example 08 from the repository root. The two implementations encode and decode 216 data packets and 1,296 subgroup headers, crossing all nine integer widths. They must agree on the bytes and decoded fields. Both parsers must report incomplete input on all 17,280 truncated header prefixes.
2. The external encoder produces eight objects. Each subscriber receives all eight objects with its negotiated track alias. The external decoder checks metadata, payload and the final end-of-group flag. Expect `RELAY_INTEROP 16` and three passing tests.
3. Replace `native` in the example 08 command with `wasm-gc` or `js` to check the other targets. The `js` target requires Node.js.
4. This covers shared media formats in memory. It does not test a draft-22 session against a draft-23 server. CI tests Native and Wasm-GC against the candidate Mooncakes ZIP and JavaScript from the source checkout. After release, `moon run --deny-warn scripts/check_mooncakes.mbtx -- --published` checks it against the published module.

### Measure the cost of reading and copying payloads

Run the [datagram decode benchmark](./consumer/core/datagram_bench_test.mbt) on the same 100 packets with each decoder. It tests 160-byte and 1,150-byte payloads separately. Encoding and content checks finish before timing starts.

```sh
moon bench --target native --deny-warn examples/consumer/core/datagram_bench_test.mbt
moon bench --target wasm-gc --deny-warn examples/consumer/core/datagram_bench_test.mbt
```

`moq-mbt` returns independent payload bytes. Compare it with `LunaCast + copy` when the payload needs to outlive the input packet. For immediate access, `LunaCast view` reads directly from the original packet and retains its buffer as long as the view lives. Times are per batch of datagrams. Network transfer and video decoding are outside the measurement.

## Native CLI Pipelines (`cmd/lunacast-cli`)

Run `./scripts/test_cli_e2e.sh` for automated SHA-256 verification of plaintext, RFC 9605 SFrame Annex-B, `fetch`, and `probe --json`.

To test a [Linux AMD64 release](https://github.com/websprit/LunaCast/releases/latest) without rebuilding, verify the archive against `SHA256SUMS.txt` and unpack it. From the current source checkout, run the following commands under Bash with Python 3 and `shasum` on PATH. Set `release` to the unpacked directory.

```sh
release=/path/to/lunacast-0.2.15-linux-amd64
./scripts/test_cli_e2e.sh --bin-dir "$release/bin"
./scripts/test_cli_e2e.sh --bin-dir "$release/pure"
```

Both commands should print `ALL_CLI_E2E_PASSED`. The test keeps the publisher online until both FETCH requests finish. With an incorrect passphrase, the client must report an SFrame authentication failure and write no video. With the correct passphrase it must recover the original two frames byte for byte.

Start a fresh [local server](../README.md#room-setup). After `LUNACAST_READY`, stay in the same Bash terminal. Alice publishes a JSON event. Bob reads the event and the room catalog while Alice is online. Follow the main README to stop the server afterwards.

```sh
printf '{"role":"agent","text":"hello"}\n' | \
  ALICE_JWT="$ALICE_JWT" "$CLI" publish \
    --addr "$ADDR" --insecure-dev-cert --token-env ALICE_JWT \
    --ns room/demo/alice --track events --framing line --media-kind data --hold-ms 4000 &
PUB_PID=$!
sleep 0.5
BOB_JWT="$BOB_JWT" "$CLI" fetch \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns room/demo/alice --track events --start-group 1 --end-group 1 --framing line
BOB_JWT="$BOB_JWT" "$CLI" fetch \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns lunacast/v1/room/demo --track catalog --start-group 1 --end-group 1 --framing raw
wait "$PUB_PID"
```

### Capture a short data file

In the same room, start Bob first and immediately publish three lines as Alice. `cmp` exits with status zero when all three arrive byte for byte. `--hold-ms` keeps the publisher connected after EOF. The replay window is bounded by cache size and lifetime. For longer transfers, wait for all subscription confirmations before writing to the publisher’s standard input.

```sh
(
  set -eu
  dir=$(mktemp -d)
  trap 'rm "$dir/src" "$dir/dst" 2>/dev/null || true; rmdir "$dir"' EXIT
  printf 'head\nbody\ntail\n' > "$dir/src"
  BOB_JWT="$BOB_JWT" "$CLI" subscribe \
    --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
    --ns room/demo/alice --track sample --framing line --media-kind data \
    --output "$dir/dst" --max-objects 3 --timeout-ms 5000 &
  sub_pid=$!
  ALICE_JWT="$ALICE_JWT" "$CLI" publish \
    --addr "$ADDR" --insecure-dev-cert --token-env ALICE_JWT \
    --ns room/demo/alice --track sample --framing line --media-kind data \
    --input "$dir/src" --hold-ms 1800 --data-replay-ms 5000
  wait "$sub_pid"
  cmp "$dir/src" "$dir/dst"
)
```
