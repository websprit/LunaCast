# LunaCast Browser Conference Demo (`web/`)

Zero-bundler browser client directly powered by the compiled MoonBit Wasm-GC SDK (`web/lunacast_wasm.wasm`, built from [`wasm_sdk/`](../wasm_sdk/)):
- **Single-source protocol core (`wasm-gc`)**: all MOQT `draft-23` framing/session state, LOC-05 `LocFastMeta`, MSF Catalog snapshot+delta decoding, and 500 ppm `SlewClock` / `SharedSyncPlayhead` execute inside `lunacast_wasm.wasm` (zero host imports)
- **MOQT `draft-23` over WebTransport (HTTP/3 QUIC)** with automatic `/certificate.sha256` self-signed digest fetch
- **Automatic WebSocket `QMUX-v1` (`/ws`) fallback** for corporate firewalls blocking UDP 443/4433
- **WebCodecs H.264 / optional H.265 (`VideoEncoder` / `VideoDecoder`) & Opus (`AudioEncoder` / `AudioDecoder`)** media stage with MSF Room Catalog subscription (`lunacast/v1/room/<id>/catalog`)

## Pages

- [`meeting.html`](./meeting.html) + [`meeting.js`](./meeting.js) + [`e2ee_crypto.js`](./e2ee_crypto.js): Closed-loop multi-party video meeting (720p/1080p Camera Simulcast, optional H.265 with H.264 fallback, Opus 48kHz audio + RFC 6464 speaking ring, dynamic 1080p screen share, optional zero-dependency WebCrypto **RFC 9605 (`SFrame`)** end-to-end encryption, mic/cam/speaker controls). Recommended entry: `./examples/04_browser_meeting_demo.sh` (keeps `admin-http` strictly on `127.0.0.1` while serving LAN HTTPS, `/ws` QMUX proxy, and same-origin `POST /api/token`; pass `--access-code=<secret>` or `--loopback-only` on shared/untrusted networks).
- [`index.html`](./index.html) + [`app.js`](./app.js): Low-level Simulcast & bandwidth-cap diagnostic stage (`./examples/03_browser_simulcast_demo.sh`).

## Quick Start (Local & Multi-Machine LAN HTTPS Video Meeting)

> Full user & production deployment guide: [English](../docs/meeting-guide.md) | [简体中文](../docs/meeting-guide.zh-CN.md)

```bash
./examples/04_browser_meeting_demo.sh
```
Open the printed `https://<LAN-IP>:8090/meeting.html` URL on two or more computers on the same LAN (or `https://127.0.0.1:8090/meeting.html` locally), enter any room/name, and click **Join Meeting**.
To supply a Let's Encrypt certificate (`dns-01` LAN domain or `shortlived` public IP) with automatic hot-reload:
```bash
PUBLIC_HOST=meet.lan.example.com TLS_CERT=/path/fullchain.pem TLS_KEY=/path/privkey.pem ./examples/04_browser_meeting_demo.sh
```

## Manual Start (`index.html`)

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
