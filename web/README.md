# LunaCast Browser Conference Demo (`web/`)

Zero-bundler browser client directly powered by the compiled MoonBit Wasm-GC SDK (`web/lunacast_wasm.wasm`, built from [`wasm_sdk/`](../wasm_sdk/)):
- **Single-source protocol core (`wasm-gc`)**: all MOQT `draft-23` framing/session state, LOC-05 `LocFastMeta`, MSF Catalog snapshot+delta decoding, and 500 ppm `SlewClock` / `SharedSyncPlayhead` execute inside `lunacast_wasm.wasm` (zero host imports)
- **MOQT `draft-23` over WebTransport (HTTP/3 QUIC)** with automatic `/certificate.sha256` self-signed digest fetch
- **Auto** in the meeting tries WSS if WebTransport cannot open. [Meeting transport checks](./meeting_transport.js) also detect persistent video stalls after joining and prepare a newly authorized WSS session before switching. [See thresholds and exclusions](../docs/meeting-guide.md#auto).
- **WebCodecs H.264 / optional H.265 (`VideoEncoder` / `VideoDecoder`) & dynamic Opus / AAC-LC (`mp4a.40.2`) (`AudioEncoder` / `AudioDecoder`)** media stage with MSF Room Catalog subscription (`lunacast/v1/room/<id>/catalog`), Barge-In `AudioWorklet` flush (`SubgroupAborted`), and `E2eeEpochCoordinator` automatic epoch rotation

## Pages

- [`playground.html`](./playground.html) + [`playground.js`](./playground.js) + [`playground_loopback.js`](./playground_loopback.js): Zero-server interactive Wasm-GC sandbox wiring two real `WasmLunaClient` instances (Publisher & Subscriber) over an in-browser MOQT `draft-23` loopback relay with live LOC-05 framing, MSF `draft-02` catalog decoding, RFC 9605 SFrame E2EE (epoch ratchet, tamper & replay rejection), `EventTimeline`, and AI Barge-In `RESET_STREAM` (`SubgroupAborted`). Deployed live via GitHub Pages at `https://websprit.github.io/LunaCast/`.
- [`meeting.html`](./meeting.html) uses the same-origin issuer and [`meeting_security.js`](./meeting_security.js). In production, personal invitations bind the room and UID. Protected meetings require the independent media key before capture. The development controls are disabled.
- [`watch.html`](./watch.html): Standalone live broadcast player for OBS RTMP/RTMPS -> MOQT streams (`cmd/lunacast-rtmp-ingest`), dynamically configuring `VideoDecoder` (H.264/H.265) and `AudioDecoder` (`mp4a.40.2` AAC-LC with `audioConfig` or `opus`) from MSF Catalog over WebTransport or WS `QMUX-v1`.
- [`index.html`](./index.html) + [`app.js`](./app.js): Low-level Simulcast & bandwidth-cap diagnostic stage (`./examples/03_browser_simulcast_demo.sh`).

## Quick Start (Local & Multi-Machine LAN HTTPS Video Meeting)

> Full user & production deployment guide: [English](../docs/meeting-guide.md) | [简体中文](../docs/meeting-guide.zh-CN.md)

```bash
./examples/04_browser_meeting_demo.sh
```
Open the printed loopback URL for development. To test over a private LAN, set a random code and provide a certificate trusted by every test device.
```bash
export LUNACAST_MEETING_ACCESS_CODE="$(openssl rand -hex 24)"
BIND_HOST=0.0.0.0 PUBLIC_HOST=meet.lan.example.com TLS_CERT=/path/fullchain.pem TLS_KEY=/path/privkey.pem ./examples/04_browser_meeting_demo.sh
```
Share the code outside the link. Never expose the development portal publicly. See the [invitation issuer and VM runbook](../deploy/meeting/README.md).

## Manual Start (`index.html`)

1. Build the Wasm-GC SDK artifact into `web/lunacast_wasm.wasm`:
   ```bash
   ./scripts/build_web_wasm.sh
   ```
2. Start LunaCast locally with Admin/DX HTTP + WebSocket QMUX enabled:
   ```bash
   moon run --target native cmd/lunacast -- \
     --allow-unauthenticated=true \
     --enable-debug-http=true \
     --listen=127.0.0.1:4433 \
     --admin-http=127.0.0.1:8080 \
     --allowed-origins=http://127.0.0.1:3000,http://localhost:3000
   ```
3. Serve `web/` on `http://localhost:3000`:
   ```bash
   python3 -m http.server 3000 --bind 127.0.0.1 --directory web
   ```
4. Open `http://localhost:3000` in Chrome/Edge and click **Join Room**.
