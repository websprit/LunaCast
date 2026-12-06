# LunaCast Browser Conference Demo (`web/`)

Zero-bundler browser client directly powered by the compiled MoonBit Wasm-GC SDK (`web/lunacast_wasm.wasm`, built from [`wasm_sdk/`](../wasm_sdk/)):
- **Single-source protocol core (`wasm-gc`)**: all MOQT `draft-23` framing/session state, LOC-05 `LocFastMeta`, MSF Catalog snapshot+delta decoding, and 500 ppm `SlewClock` / `SharedSyncPlayhead` execute inside `lunacast_wasm.wasm` (zero host imports)
- **MOQT `draft-23` over WebTransport (HTTP/3 QUIC)** with automatic `/certificate.sha256` self-signed digest fetch
- **Automatic WebSocket `QMUX-v1` (`/ws`) fallback** for corporate firewalls blocking UDP 443
- **WebCodecs H.264 (`VideoEncoder` / `VideoDecoder`)** media stage with MSF Room Catalog subscription (`lunacast/v1/room/<id>/catalog`)

## Quick Start

1. Build the Wasm-GC SDK artifact into `web/lunacast_wasm.wasm`:
   ```bash
   ./scripts/build_web_wasm.sh
   ```
2. Start LunaCast locally with Admin/DX HTTP + WebSocket QMUX enabled:
   ```bash
   moon run --target native cmd/lunacast -- \
     --listen=127.0.0.1:4433 \
     --admin-http=127.0.0.1:8080 \
     --allowed-origins=http://127.0.0.1:3000,http://localhost:3000
   ```
3. Serve `web/` on `http://localhost:3000`:
   ```bash
   python3 -m http.server 3000 --directory web
   ```
4. Open `http://localhost:3000` in Chrome/Edge and click **Join Room**.
