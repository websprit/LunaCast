# LunaCast Runnable Examples

English | [简体中文](./README.zh-CN.md)

Run `git submodule update --init --recursive` at the repository root before building the examples.

All scripts build from source and allocate ephemeral secrets in memory (zero plaintext CLI secrets). For the full video meeting usage and production deployment guide, see [`docs/meeting-guide.md`](../docs/meeting-guide.md).

| Script | Scenario | Command |
| --- | --- | --- |
| [`01_single_node_jwt_room.sh`](./01_single_node_jwt_room.sh) | Single-node authenticated SFU, built-in `lunacast token` HS256 JWT minting, synthesized MSF `altGroup` catalog fetch, one-way Mute redline (`403` on remote Unmute), and instant Kick revocation. | `./examples/01_single_node_jwt_room.sh` |
| [`02_cluster_4workers_cascade.sh`](./02_cluster_4workers_cascade.sh) | 4-Worker single-port pure-MoonBit CID router cluster (`--workers=4 --dispatch=pure`), 32B Loopback TCP L2 cascade fan-out, and live QUIC client UDP port migration. | `./examples/02_cluster_4workers_cascade.sh` |
| [`03_browser_simulcast_demo.sh`](./03_browser_simulcast_demo.sh) | Compiles `web/lunacast_wasm.wasm` and launches a live browser conferencing stage (`WebTransport` + `WS QMUX-v1` fallback + Annex-B `WebCodecs` + synthetic canvas fallback) with pre-minted URLs for Alice (`180p+360p` Simulcast), Bob (`300 kbps` capped -> `180p`), and Carol (uncapped -> `360p`). | `./examples/03_browser_simulcast_demo.sh` |
| [`04_browser_meeting_demo.sh`](./04_browser_meeting_demo.sh) | Minimal closed-loop local & LAN multi-machine browser video meeting (`web/meeting.html`) backed by `meeting_dev_server.py` (HTTPS on `0.0.0.0` with external Let's Encrypt `--tls-cert`/`--tls-key` live hot-reload, `mkcert`, or `openssl` LAN IP SAN fallback; same-origin `certSha256`, `/ws` QMUX proxy, and `POST /api/token`). Supports HD `720p`/`1080p` Camera Simulcast, optional H.265 with H.264 fallback, Opus 48kHz AudioWorklet + RFC 6464 speaking ring, dynamic 1080p screen share, mobile portrait orientation baking, and `--smoke-check` / `--e2e`. | `./examples/04_browser_meeting_demo.sh` |
| [`05_ai_voice_agent_demo.sh`](./05_ai_voice_agent_demo.sh) | Realtime AI Voice & Multimodal Agent (`ai_agent_echo.py` + `sdk/python`): verifies HMAC-signed `agent.dispatch` webhooks, MSF Catalog auto-discovery, streaming 48kHz TTS Subgroup audio + `eventtimeline` subtitles, and Barge-In `RESET_STREAM(CANCELLED=0x0)`. | `./examples/05_ai_voice_agent_demo.sh --smoke-check` |
| [`06_obs_rtmp_to_moq_demo.sh`](./06_obs_rtmp_to_moq_demo.sh) | Live Streaming & Compliance Recording: verifies `lunacast-recorder` (`has_active_recorder=true`, `.moqa`, CMAF fMP4, `0600` perms, VOD replay + `--from-ms` DVR seek) and zero-transcode `lunacast-rtmp-ingest` (OBS RTMP/RTMPS H.264/H.265/AAC-LC/Opus -> MOQT + `web/watch.html`). | `./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check` |

## Native CLI Pipelines (`cmd/lunacast-cli`)

Run `./scripts/test_cli_e2e.sh` for automated SHA-256 verification of plaintext, RFC 9605 SFrame Annex-B, `fetch`, and `probe --json`.

```sh
# Publish newline-delimited JSON events (AI Agent / telemetry stream)
printf '{"role":"agent","text":"hello"}\n' | \
  ./_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe publish \
    --addr 127.0.0.1:4433 --ca-cert cert.pem \
    --ns ai/agent1 --track events --framing line --media-kind data

# Fetch cached room MSF catalog snapshot
./_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe fetch \
  --addr 127.0.0.1:4433 --ca-cert cert.pem \
  --ns lunacast/v1/room/demo --track catalog --start-group 1 --end-group 1 --framing raw
```
