# LunaCast Video Meeting User & Deployment Guide

English | [简体中文](./meeting-guide.zh-CN.md)

This guide covers end-to-end usage, local/LAN multi-device testing (desktop + mobile), TLS configuration, and production deployment (Docker, Kubernetes, `systemd`) for the **LunaCast MOQT `draft-23` Browser Video Meeting** (`web/meeting.html`).

---

## 1. Overview & Architecture

The LunaCast meeting stack pairs a pure MoonBit multi-worker SFU (`cmd/lunacast`) with a zero-bundler browser client powered by the compiled MoonBit `wasm-gc` SDK (`web/lunacast_wasm.wasm`):

```text
Browser (PC / Mobile)                              LunaCast Server / Portal
┌───────────────────────────────────────┐          ┌──────────────────────────────────────────┐
│ web/meeting.html + meeting.js         │  HTTPS   │ Dev Portal (examples/meeting_dev_server) │
│  • WebCodecs H.264 / H.265 + Opus 48k │ ───────▶ │  • Static web/, /api/config, /api/token  │
│  • AudioWorklet ring jitter buffer    │  (8090)  │  • Same-origin /ws & /certificate.sha256 │
│  • Mobile portrait rotation baking    │          └────────────────────┬─────────────────────┘
│  • Wasm-GC control / zero-copy media  │                               │ (loopback admin/ws)
│                                       │  QUIC/H3 (4433/udp)           ▼
│  WebTransport (primary) ──────────────┼──────────────────▶ ┌────────────────────────────────┐
│  WSS QMUX-v1 (fallback) ──────────────┼── (8443/tcp TLS) ─▶│ lunacast (--role=standalone)   │
└───────────────────────────────────────┘                    │  • Multi-worker CID router     │
                                                             │  • Native WSS + /cert.sha256   │
                                                             │  • Admin HTTP (127.0.0.1 only) │
                                                             └────────────────────────────────┘
```

Key capabilities:
- **Dual Transport with Automatic Fallback**: Prefers **WebTransport over HTTP/3** (`moqt-23`) with automatic `/certificate.sha256` pinning; automatically falls back to **WSS `QMUX-v1`** (`/ws`) on browsers or corporate networks where UDP/WebTransport is unavailable (such as iOS Safari).
- **Zero-Copy Wasm-GC Data Path**: `lunacast_wasm.wasm` handles MOQT `draft-23` control/session state, ~20-byte LOC headers, MSF Catalog diffs, and `SlewClock`, while media payloads stream directly in JS without Wasm heap copies.
- **Audio & Video Features**:
  - Camera Simulcast (`360p+720p`, `360p+1080p`, `180p+360p`, or single layer), optional H.265/HEVC with automatic H.264 fallback.
  - Opus 48 kHz audio played through a persistent `AudioWorkletNode` ring jitter buffer (`web/audio_ring_worklet.js`) with `DynamicsCompressorNode` and RFC 6464 active-speaker halo.
  - Dynamic `1080p` screen sharing (with synthetic test-card fallback when camera/mic are absent).
  - Automatic mobile portrait camera rotation baking and dynamic portrait/landscape encoder switching.
  - Optional **IETF RFC 9605 (`SFrame`) End-to-End Media Encryption (E2EE)** (`web/e2ee_crypto.js`, bit-isomorphic with the MoonBit `sframe/` package): derives a room-bound PRK via `PBKDF2-HMAC-SHA256` (`100,000` iterations), HKDF-expands per-stream `base_key`s (`AES_128_GCM_SHA256_128` by default, supporting all 8 RFC 9605 + RFC 10079 cipher suites) with canonical variable-length SFrame headers, 64-bit `KID`s, 128-frame sliding anti-replay windows, and length-prefixed contextual `metadata` AAD `(room, uid, kind, groupId, objectId, isKeyframe)`. Published `*-sframe` tracks advertise `"encryptionScheme": "sframe"` in the MSF catalog with isolated `altGroup` IDs, while public `LOC (0x0B)` properties keep SFU active-speaker ranking, Dynacast, and Simulcast switching intact without decrypting payloads.

---

## 2. Prerequisites & Browser Matrix

### Build & Local Run Requirements
- Run `git submodule update --init --recursive` in the checkout before building from source or with Docker. The workspace loads `vendor/moonquic`.
- **MoonBit toolchain** (`moon`) for building `cmd/lunacast` (Native) and `wasm_sdk` (`wasm-gc`).
- **Python 3.10+** (standard library only) for `examples/meeting_dev_server.py`.
- **OpenSSL** (bundled on macOS/Linux) for automatic LAN self-signed TLS certificates; optional **`mkcert`** for locally trusted certificates.
- Optional for production deployment: **Docker**, **Kubernetes (`kubectl`)**, or **Linux `systemd`**.

### Browser Compatibility

| Platform / Browser | Transport Used | Video / Audio | Notes |
| :--- | :--- | :--- | :--- |
| Desktop Chrome / Edge (macOS, Windows, Linux) | WebTransport (QUIC/H3) → WSS fallback | WebCodecs H.264/H.265 + Opus + AudioWorklet | Full feature set including 1080p screen share |
| Android Chrome | WebTransport (QUIC/H3) → WSS fallback | WebCodecs H.264 + Opus + AudioWorklet | Portrait camera auto-rotated & encoded upright |
| iOS / iPadOS Safari (16.4+) | WSS `QMUX-v1` (automatic fallback) | WebCodecs H.264 + Opus + AudioWorklet | Tap page/Join once to unlock WebAudio playback |
| Firefox | WSS `QMUX-v1` (or WebTransport) | WebCodecs H.264 + Opus | Uses `VideoFrame(videoEl)` capture fallback |

---

## 3. Quick Start: Local & Multi-Device LAN Testing

### 3.1 One-Command Launch

From the repository root:

```bash
./examples/04_browser_meeting_demo.sh
```

What this script does automatically:
1. Builds `web/lunacast_wasm.wasm` and the release native binary `_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe`.
2. Generates ephemeral secrets in memory (no plaintext secrets on CLI) and starts `lunacast` listening on `0.0.0.0:4433/udp` (QUIC/WebTransport) with `admin-http` strictly bound to `127.0.0.1:8080`.
3. Starts `examples/meeting_dev_server.py` over HTTPS on `0.0.0.0:8090` using `mkcert` (if installed) or an auto-generated OpenSSL SAN certificate covering `127.0.0.1`, `localhost`, and all detected LAN IPs.

If `127.0.0.1:8080` is already in use by another local service, override the ports via environment variables:

```bash
ADMIN_PORT=18080 WEB_PORT=8090 QUIC_PORT=4433 ./examples/04_browser_meeting_demo.sh
```

### 3.2 Joining from PC + Mobile on the Same Wi-Fi

1. Ensure the PC and phone are on the **same Wi-Fi / LAN**.
2. Open the printed LAN URL (for example `https://192.168.8.153:8090/meeting.html`):
   - PC: `https://<LAN-IP>:8090/meeting.html?room=standup&uid=pc`
   - Phone: `https://<LAN-IP>:8090/meeting.html?room=standup&uid=phone`
3. **First-time self-signed certificate prompt**: Click **Advanced → Proceed** (or Safari **Show Details → visit this website**) once on each device. HTTPS `SecureContext` is mandatory for browsers to expose Camera, Microphone, Screen Share, WebCodecs, and WebTransport on LAN IPs.
4. **Enter `Server Access Code` (required on non-loopback) & optional `E2EE Media Key`**:
   - Copy the `auto-generated Meeting Access Code: <8-hex-chars>` printed in the portal terminal log (or the operator's `LUNACAST_MEETING_ACCESS_CODE`) into **`Server Access Code`**.
   - Optionally enter a shared passphrase agreed among participants into **`E2EE Media Key`** (leave blank for standard cleartext SFU forwarding).
5. Click **Join Meeting** and grant camera/microphone permissions (use a **distinct `UID`** per browser window/device).

### 3.3 `Server Access Code` vs. `E2EE Media Key`

The two password fields on the lobby form serve completely different roles and must not be confused:

| Dimension | `Server Access Code` (Portal Token-Minting Gate) | `E2EE Media Key` (End-to-End Media Passphrase) |
| :--- | :--- | :--- |
| **Who sets it?** | **Set centrally by the server operator** (`LUNACAST_MEETING_ACCESS_CODE` / `--access-code`, or auto-generated as an 8-hex-char code in startup logs on non-loopback binds)<br><sub>Note: NOT a per-room password chosen by the meeting creator; arbitrary values will fail.</sub> | **Chosen privately by the participants** (any arbitrary passphrase)<br><sub>Note: The meeting organizer and peers can agree on any secret string for their room.</sub> |
| **Required?** | **Required** by default on non-loopback LAN/K8s binds (field auto-reveals); hidden on `--loopback-only` | **Optional** (leave empty to disable E2EE) |
| **Sent to server?** | **Yes** (sent only to `POST /api/token` to block unauthorized strangers from minting room JWTs) | **Never leaves the browser** (derives RFC 9605 `SFrame` stream keys locally via WebCrypto `PBKDF2-HMAC-SHA256` + `HKDF-SHA256`) |
| **What happens on mismatch?** | Join fails immediately with `401 invalid or missing meeting access code` | Participant enters the room, but **0 video/audio/screen frames decode** (top-bar `E2EE: SFrame` fingerprint differs, cleartext downgrade tracks are rejected at signaling & frame layers, and `e2eeAuthFailures` increments; zero plaintext leakage) |

> **Session Identity Binding (`ParticipantIdentityLedger`) & Remote K8s SFU Peering**
> `POST /api/token` binds each browser session via an HMAC-signed `identityToken`: another tab or device attempting to claim an active `UID` in the same room receives `409 Conflict`, and a `/kick`-revoked session cannot evade revocation by renaming its `UID`. Room Admin `POST /rooms/<id>/participants/<uid>/kick` revocations are strictly scoped to `(room_id, uid)` (never disconnecting a same-named `UID` in other rooms) and return `503` (`cluster_synced: false`) if cluster directory replication fails. When connecting the portal to a remote K8s SFU pod, pass `--ws-url=wss://<k8s-node>:8443/ws` and `--upstream-tls-ca=<tls.crt>` to target the SFU's native TLS listener directly.

### 3.4 URL Query Parameters (`meeting.html`)

| Parameter | Example | Description |
| :--- | :--- | :--- |
| `room` | `standup` | Room ID (`[A-Za-z0-9_-]{1,32}`) |
| `uid` | `alice` | Participant UID / display name (`[A-Za-z0-9_-]{1,32}`, must be distinct per window/device in the same room) |
| `mode` | `auto` \| `wt` \| `ws` | Transport mode (`auto` prefers WebTransport then falls back to WS QMUX-v1) |
| `vmode` | `720p` \| `1080p` \| `360p` \| `single720` \| `single1080` \| `adaptive-ramp` \| `adaptive-repair` \| `adaptive-fetch` \| `adaptive-sliding` \| `adaptive-idr` | Camera Simulcast / single-layer preset. Choose Adaptive Single Layer under Video Quality to start at 360p with a low bitrate and change resolution at keyframes based on send pressure. With WebSocket fallback the camera still ramps up, but WebTransport backlog feedback is unavailable. See §3.6 for the four repair presets. |
| `codec` | `h264` \| `h265` | Video codec preference (`h265` probes HW support and falls back to H.264) |
| `rate` | `0` (or `500000`) | Optional receiver bitrate cap in bps (`0` = uncapped) |
| `wt` | `https://host:4433/moq` | Dev override for WebTransport URL (auto-minted same-origin JWTs are blocked from being sent to untrusted external hosts) |
| `admin` | `https://host:8443` | Dev override for `/certificate.sha256` & `/ws` base URL (same untrusted-host JWT exfiltration guard applies) |
| `code` (or `#code=`) | `my-portal-code` | Pre-fill operator-configured `Server Access Code` (stripped from the URL bar immediately via `history.replaceState`) |
| `#e2ee` (fragment only) | `my-e2ee-passphrase` | Pre-fill participant-agreed `E2EE Media Key` via URL fragment (stripped immediately via `history.replaceState`; never sent to HTTP server or SFU) |

### 3.5 Built-In Smoke Test & Headless Chrome E2E

```bash
# Fast non-interactive HTTPS + security guard + HEAD/host-sanitization smoke check
./examples/04_browser_meeting_demo.sh --smoke-check

# Full 2-party Headless Chrome E2E (WT <-> WSS AV, 1080p screen share, leave/rejoin, TLS hot-reload)
./examples/04_browser_meeting_demo.sh --e2e
```

### 3.6 Weak-network audio and video

Choose the same preset on both ends under **Video Quality** or set `vmode` in the meeting link. Enable SFrame and WebTransport for repair. Without encryption or on WebSocket the camera uses ordinary adaptive recovery. To disable repair, rejoin with `adaptive-ramp`. The default meeting preset is unchanged.

| Video Quality | Meeting link | When to use it |
| --- | --- | --- |
| Adaptive + frame repair | `vmode=adaptive-repair` | Start with a 100 ms wait before requesting a missing frame. |
| Adaptive + timed FETCH | `vmode=adaptive-fetch` | A single immediate successor can trigger a repair. Persistent gaps can trigger an earlier keyframe request based on measured response times. Experimental. |
| Adaptive + timed FETCH and sliding FEC | `vmode=adaptive-sliding` | Add overlapping four-frame windows to timed FETCH. The receiver can reconstruct one missing camera delta per window. Extra parity can consume up to 8% of the admitted camera ciphertext bytes. Experimental. |
| Adaptive + keyframe FEC and delivery feedback | `vmode=adaptive-idr` | Keep timed FETCH and vary the keyframe shard width with available capacity. An encrypted receipt after authentication helps the sender adjust the next keyframe bitrate. Experimental. |

Live WebTransport calls request low-latency sending from the browser. The camera keeps at most one spare unidirectional stream. If a reference frame cannot open a stream, the sender retries it once and requests a keyframe if the retry fails. Two consecutive failed groups can delay the next encode by 100 ms. Audio, screen shares and disposable enhancement frames skip this recovery path.

At low bitrates, `adaptive-idr` temporarily lowers the target by 7% when large delta frames coincide with repeated spikes in stream close time. This can reduce both frame size and picture quality. See the [Chrome uplink measurements](./benchmarks/stream-open-20261214.md).

All four presets protect keyframes. The sender briefly lowers the keyframe bitrate target when writes back up and sends parity when capacity permits. A receiver with a contiguous prefix can complete up to two trailing shards in the first three presets and up to three in `adaptive-idr`. If an earlier gap hides more bytes, the receiver still needs the original or a new keyframe. It also fetches missing deltas on demand and skips requests unlikely to meet the decoder deadline. See the [recovery tests](./media-recovery.md).

The camera normally requests a keyframe every 12 encoded frames or 625 ms. At low bitrates the interval can extend to 48 frames or 2 s. Reordering is bounded per track. A late authenticated video frame can repair dependencies without reaching the canvas. Audio output starts after the previous meeting finishes releasing its resources.

`./scripts/verify_local_k8s.sh` runs bidirectional encrypted calls in Google Chrome. For 8% and 10% loss it checks both directions over 15 seconds. Each direction must enqueue at least 25 PCM blocks per second and draw at least 10 video frames per second on average, with no gap reaching one second. Queuing measures the browser audio path up to the worklet or scheduled buffer. It cannot confirm sound from a speaker.

---

## 4. TLS & Certificate Architecture

### 4.1 Native `lunacast` WSS TLS (Recommended for Production)

`lunacast` natively terminates TLS on `--ws-listen` when `--tls-cert-file` and `--tls-key-file` are provided:

```bash
lunacast \
  --role=standalone \
  --workers=4 \
  --dispatch=pure \
  --high-throughput \
  --listen=0.0.0.0:4433 \
  --ws-listen=0.0.0.0:8443 \
  --tls-cert-file=/var/run/lunacast/tls/tls.crt \
  --tls-key-file=/var/run/lunacast/tls/tls.key \
  --admin-http=127.0.0.1:8080 \
  --allowed-origins=https://meet.example.com \
  --auto-room-catalog=true \
  --cluster-secret-file=/var/run/lunacast/secrets/cluster-secret \
  --cert-seed-file=/var/run/lunacast/secrets/cert-seed \
  --admin-token-file=/var/run/lunacast/secrets/admin-token \
  --auth-jwt-secret-file=/var/run/lunacast/secrets/auth-jwt-secret
```

**Strict Control-Plane Isolation & Secure Defaults**:
- **Fail-Closed Auth & Debug HTTP**: `lunacast` requires a valid JWT key (`--auth-jwt-secret-file` / `LUNACAST_AUTH_JWT_SECRET` / `LUNACAST_AUTH_JWT_ED25519_PUB`) by default and refuses unauthenticated startup unless `--allow-unauthenticated=true` is explicitly passed for local dev. `--enable-debug-http` defaults to `false` (`/announced` and `/fetch/*` stay disabled).
- The public `--ws-listen` port (`8443/tcp`) exposes **only** `GET /ws` (RFC 6455 `QMUX-v1`) and public read-only `GET/HEAD/OPTIONS /certificate.sha256` (with CORS headers).
- `/metrics`, `/drain`, `/rooms/*`, `/healthz`, `/readyz`, and `/livez` return **`404`** on `--ws-listen` and stay strictly isolated on `--admin-http` (`127.0.0.1:8080`).

### 4.2 External Let's Encrypt Certificates with Live Hot-Reload (Dev Portal)

To run `04_browser_meeting_demo.sh` with a valid Let's Encrypt domain cert (`dns-01` pointing to LAN IP) or short-lived public IP cert (automatically hot-reloaded on file mtime change):

```bash
PUBLIC_HOST=meet.lan.example.com \
TLS_CERT=/etc/letsencrypt/live/meet.lan.example.com/fullchain.pem \
TLS_KEY=/etc/letsencrypt/live/meet.lan.example.com/privkey.pem \
./examples/04_browser_meeting_demo.sh
```

---

## 5. Production Deployment

### 5.1 Port Matrix

| Port | Protocol | Flag | Exposure | Purpose |
| :--- | :--- | :--- | :--- | :--- |
| `4433` (or `443`) | UDP | `--listen` | Public / LAN | QUIC `moqt-23` + WebTransport HTTP/3 (`h3`) |
| `8443` (or `443`) | TCP | `--ws-listen` | Public / LAN | Native TLS WSS `QMUX-v1` (`/ws`) + read-only `/certificate.sha256` |
| `8080` | TCP | `--admin-http` | Loopback / Private | `/healthz`, `/readyz`, `/livez`, `/metrics`, `POST /drain`, `/rooms/*` |
| `4434` | UDP | `--mesh-listen` | Private Cluster | Inter-node L3 Raw QUIC mTLS 1.3 cascade |
| `7946` | UDP | `--gossip-listen` | Private Cluster | Optional authenticated cluster gossip (`--cluster=gossip`) |

### 5.2 Docker Multi-Stage Build & Run

The repository ships a production multi-stage [`Dockerfile`](../Dockerfile) (non-root UID `10001:10001`, `.dockerignore` excludes build artifacts):

```bash
# Build production image
docker build -t lunacast:latest -f Dockerfile .

# Prepare secrets and TLS files on host (chmod 0440, owned by 10001:10001)
mkdir -p /srv/lunacast/secrets /srv/lunacast/tls
openssl rand -hex 32 > /srv/lunacast/secrets/cluster-secret
openssl rand -hex 32 > /srv/lunacast/secrets/cert-seed
openssl rand -hex 16 > /srv/lunacast/secrets/admin-token
openssl rand -hex 24 > /srv/lunacast/secrets/auth-jwt-secret
# Place your TLS certificate at /srv/lunacast/tls/tls.crt and tls.key

# Run with host networking (avoids Docker userland NAT UDP overhead)
docker run -d --name lunacast --restart unless-stopped \
  --network host \
  --read-only \
  -v /srv/lunacast/secrets:/var/run/lunacast/secrets:ro \
  -v /srv/lunacast/tls:/var/run/lunacast/tls:ro \
  -e LUNACAST_AUTH_REQUIRED_ROOT=room \
  -e LUNACAST_AUTH_JWT_SECRET="$(cat /srv/lunacast/secrets/auth-jwt-secret)" \
  lunacast:latest \
    --role=standalone \
    --workers=4 \
    --dispatch=pure \
    --high-throughput \
    --listen=0.0.0.0:4433 \
    --ws-listen=0.0.0.0:8443 \
    --tls-cert-file=/var/run/lunacast/tls/tls.crt \
    --tls-key-file=/var/run/lunacast/tls/tls.key \
    --admin-http=127.0.0.1:8080 \
    --allowed-origins=https://meet.example.com \
    --auto-room-catalog=true \
    --drain-grace-ms=30000 \
    --cluster-secret-file=/var/run/lunacast/secrets/cluster-secret \
    --cert-seed-file=/var/run/lunacast/secrets/cert-seed \
    --admin-token-file=/var/run/lunacast/secrets/admin-token
```

### 5.3 Kubernetes Deployment

Production manifests live in [`deploy/k8s/`](../deploy/k8s/) and enforce LunaCast's runtime invariants:
- `hostNetwork: true` + `dnsPolicy: ClusterFirstWithHostNet` (zero-conntrack UDP path; namespace uses `pod-security.kubernetes.io/enforce: privileged` with `warn: baseline`).
- `requests.cpu` **only — no `limits.cpu`** (eliminates Linux CFS quota throttling on real-time media pacing).
- Zero plaintext CLI secrets (mounted via Kubernetes `Secret` files / env vars).
- Make-before-break graceful drain via `preStop` + `--drain-grace-ms=30000` + `terminationGracePeriodSeconds: 90`.

Steps:

```bash
# 1. Validate manifests against CLI flags & env vars before applying
python3 scripts/check_deploy_manifests.py

# 2. Create namespace and secrets (replace placeholders with real random hex & certs)
kubectl apply -f deploy/k8s/namespace.yaml
kubectl -n lunacast create secret generic lunacast-secrets \
  --from-literal=cluster-secret="$(openssl rand -hex 32)" \
  --from-literal=cert-seed="$(openssl rand -hex 32)" \
  --from-literal=admin-token="$(openssl rand -hex 16)" \
  --from-literal=auth-jwt-secret="$(openssl rand -hex 24)"
kubectl -n lunacast create secret tls lunacast-tls \
  --cert=/path/to/fullchain.pem \
  --key=/path/to/privkey.pem

# 3. Review deploy/k8s/configmap.yaml (LUNACAST_ALLOWED_ORIGINS, LUNACAST_PUBLIC_URI, etc.)
#    and update the container image in daemonset.yaml (or statefulset.yaml) if using a custom registry.
#    Note: daemonset.yaml / statefulset.yaml bind `--ws-listen=127.0.0.1:8443` (loopback-only) by default
#    so plaintext WS is never exposed publicly without TLS (for sidecar/reverse-proxy TLS termination).
#    To terminate native WSS/HTTPS directly on 8443, switch to `--ws-listen=0.0.0.0:8443`, mount `lunacast-tls`
#    at `/var/run/lunacast/tls`, and add `--tls-cert-file=/var/run/lunacast/tls/tls.crt` & `--tls-key-file=/var/run/lunacast/tls/tls.key`.
#    Because authentication is fail-closed by default, ensure `auth-jwt-secret` (or Ed25519 pubkey) is populated in `lunacast-secrets`.
kubectl apply -k deploy/k8s/

# 4. Verify readiness and (when native TLS flags are mounted) WSS TLS isolation
kubectl -n lunacast get pods -o wide
curl -sS https://<NODE-IP>:8443/certificate.sha256
# Must return 404 on the public WSS port:
curl -sS -o /dev/null -w "%{http_code}\n" https://<NODE-IP>:8443/metrics
```

### 5.4 Linux Bare-Metal / VM (`systemd`)

Templates live in [`deploy/systemd/`](../deploy/systemd/):

```bash
# 1. Apply kernel UDP socket buffer tuning
sudo cp deploy/systemd/99-lunacast-udp.conf /etc/sysctl.d/
sudo sysctl --system

# 2. Create service user and install binary, env file, and systemd unit
sudo useradd --system --no-create-home --shell /usr/sbin/nologin lunacast
sudo install -m 0755 _build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe /usr/local/bin/lunacast
sudo install -d -m 0750 -o root -g lunacast /etc/lunacast /etc/lunacast/secrets
sudo cp deploy/systemd/lunacast.env.example /etc/lunacast/lunacast.env
sudo chmod 0600 /etc/lunacast/lunacast.env   # Fill in LUNACAST_* secret files/vars
sudo cp deploy/systemd/lunacast.service /etc/systemd/system/
# Edit /etc/systemd/system/lunacast.service ExecStart for your topology:
#   - Set --cluster=standalone (single-node) or your real https:// --cluster-endpoints (etcd)
#   - `--auto-room-catalog=true` and `--enable-debug-http=false` are pre-set; configure `--allowed-origins=https://meet.example.com`
#   - Ensure a JWT key is provided in /etc/lunacast/lunacast.env (startup is fail-closed without JWT unless --allow-unauthenticated=true)
#   - For native WSS fallback, add --ws-listen=0.0.0.0:8443 --tls-cert-file=... --tls-key-file=...
sudo systemctl daemon-reload
sudo systemctl enable --now lunacast
```

### 5.5 Production Frontend Integration (Replacing `meeting_dev_server.py`)

`examples/meeting_dev_server.py` is designed for local/LAN development. In production:
1. Run `./scripts/build_web_wasm.sh` and deploy the complete `web/` directory to your CDN or Nginx/Caddy HTTPS site (`https://meet.example.com`). Keep all `.html`, `.js` and `.wasm` files together, including dynamically imported modules and audio worklets. Serve `.wasm` as `application/wasm`.
2. Add `https://meet.example.com` to `lunacast`'s `--allowed-origins`.
3. Implement `POST /api/token` in your application backend to authenticate users and mint scoped HS256 or EdDSA room JWTs (matching `lunacast token --sub=<uid> --room=<room> --sources=camera,microphone,screen --ttl-sec=3600`).
4. Return `wtUrl: "https://media.example.com:4433/moq"` and `adminUrl: "https://media.example.com:8443"` (native `lunacast --ws-listen` TLS port) from `/api/config`.

### 5.6 v0.2 Enterprise Add-Ons (Helm, Compliance Recording, OBS RTMP Ingest, AI Agents & Auto E2EE PCS)

- **Helm & Observability**: Deploy on Kubernetes with [`deploy/helm/lunacast/`](../deploy/helm/lunacast/) (`helm lint` & `helm template` verified; supports `DaemonSet`/`StatefulSet`, `--server-mode=sfu|relay`, 3-tier `--cascade-reannounce`, optional `recorder` & `rtmpIngest`), import [`deploy/grafana/lunacast-overview.json`](../deploy/grafana/lunacast-overview.json) (26 Prometheus metrics), and apply [`deploy/k8s/monitoring/`](../deploy/k8s/monitoring/).
- **Compliance Recording & DVR Replay**: Mint a recorder JWT (`lunacast token --room=<id> --sub=rec1 --hidden=true --recorder=true --can-publish=false`) and run `lunacast-recorder record --room <id> --format both` (`.moqa` + CMAF fMP4 + optional S3 SigV4 Multipart). Every participant in `web/meeting.html` automatically sees the **`● REC`** compliance indicator via MSF catalog track `com.lunacast.recording.active.v1`. `cmaf_outputs` reports each track’s segment and decryption failure counts. A requested media track with no CMAF segment causes a nonzero exit. Replay with `lunacast-recorder replay` and seek with `lunacast-cli fetch --from-ms <pts_ms>`. Mixed archives rebuild a timeline per track from `.moqa` records. The CLI discovers each timeline through the catalog’s `depends` field, with `--timeline-track` available for manual selection.
- For **OBS live ingest**, run `lunacast-rtmp-ingest --rtmp-listen=0.0.0.0:1935 --tls-cert-file=... --tls-key-file=... --relay-addr=...` and open `web/watch.html` to play H.264/H.265 video and AAC-LC (`mp4a.40.2`) or Opus audio from OBS over RTMP/RTMPS without transcoding.
- **AI Voice Agents & Automatic E2EE Rotation**: Configure `--agent-dispatch-webhook=<https-url>` for first-human auto-dispatch + Barge-In `RESET_STREAM(CANCELLED=0x0)` (`examples/05_ai_voice_agent_demo.sh`). Mint an admin JWT (`lunacast token --room=<id> --sub=mod --admin=true`) to publish `lunacast.e2ee.epoch.v1` events on `e2ee-ctrl` for automatic bounded epoch rotation (`cur < next <= cur + 64`) and pluggable KMS/MLS PCS injection; `/kick` webhooks include `"recommended_e2ee_rotation": true`.

---

## 6. Observability & Troubleshooting

### Prometheus Metrics (`http://127.0.0.1:8080/metrics`, requires `Authorization: Bearer <admin-token>`)

| Metric | Healthy Expectation |
| :--- | :--- |
| `lunacast_active_peers` | External connected peers (excludes internal virtual peers; drops to `0` after everyone leaves) |
| `lunacast_active_tracks` | Active published tracks (drops to `0` ~3s after room empties) |
| `lunacast_cache_bytes_used` | Bounded below `lunacast_cache_cap_bytes` (returns to `0` on empty room) |
| `lunacast_node_draining` | `0` during normal operation; `1` during graceful drain |
| `lunacast_cascade_active_pulls` | Active inter-worker / inter-node pulls |
| `lunacast_route_leases` | Last confirmed lease states for `origin` and `cascade`. Expect zero `expired` routes during normal renewals |
| `lunacast_route_write_failures_total` | Failed publications or withdrawals. Check directory connectivity and write latency if it keeps rising |
| `lunacast_sfu_tick_duration_ms` | Duration of the SFU control tick per worker, in milliseconds |
| `lunacast_sfu_tick_overruns_total` | Count of ticks longer than 100 ms. Check CPU and room subscriptions if it keeps rising |

### Common Issues

- **`Failed to join meeting: invalid or missing meeting access code` (`401`)**: The portal requires its operator-configured token-minting code; it cannot be left blank or filled arbitrarily. Check the portal startup log for `auto-generated Meeting Access Code: <code>` (or the configured `LUNACAST_MEETING_ACCESS_CODE` / `--access-code`) and enter it into **`Server Access Code`**.
- **`participant uid '...' is already claimed by another active session` (`409`)**: `ParticipantIdentityLedger` binds each active `(room, uid)` to one browser session to prevent impersonation. Enter a different `UID` (e.g. `alice`, `bob`) when joining from a second tab, incognito window, or another device.
- **Joined with E2EE enabled, but remote video is blank / no audio**: Confirm every participant in the room entered the exact same **`E2EE Media Key`** (verify the `E2EE: SFrame` key fingerprint in the top bar matches across peers; mismatched keys or unencrypted downgrade tracks are rejected by RFC 9605 SFrame AEAD verification).
- **Port `8080` already in use**: Start with `ADMIN_PORT=18080 ./examples/04_browser_meeting_demo.sh`.
- **Camera / Microphone / WebCodecs disabled on LAN IP**: You opened plain `http://` instead of `https://`. Always use `https://<LAN-IP>:8090/meeting.html` and accept the certificate once.
- **Phone cannot reach the page**: Confirm both devices are on the same Wi-Fi (guest Wi-Fi with AP isolation blocks device-to-device traffic) and macOS/Linux firewall allows `8090/tcp`, `4433/udp` (and `8443/tcp` in native WSS mode).
- **No audio on iOS Safari**: iOS requires a user gesture to resume `AudioContext`; click **Join Meeting** or tap **Speaker** once after joining.
- **WebTransport falls back to WS `QMUX-v1`**:
  - **iOS / iPadOS Safari**: Safari does not currently support WebTransport and automatically falls back to `WSS QMUX-v1` (expected; you may append `&mode=ws` to skip the 3.5s WebTransport probe).
  - **Android Chrome / LAN Desktop Chrome**: If a LAN phone or peer falls back to `WS QMUX-v1` instead of connecting via WebTransport, check: (1) macOS/Linux host firewall rules allowing inbound LAN UDP on your QUIC port (default `4433/udp`, or custom `QUIC_PORT` such as `14433/udp`); (2) Wi-Fi router AP / client isolation settings blocking peer-to-peer UDP; (3) that `/api/config`'s `wtUrl` (`--wt-url`) advertises the host's reachable LAN IP rather than a host-only VM/container virtual IP; and (4) that `/certificate.sha256` is reachable and returns a 64-char hex digest.
