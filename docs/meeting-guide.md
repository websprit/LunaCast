# LunaCast Video Meeting User & Deployment Guide

English | [简体中文](./meeting-guide.zh-CN.md)

Use the [VM runbook](../deploy/meeting/README.md) to host a public invitation-only meeting. For local development, start with section 3.

## 1. Joining and hosting a protected meeting

1. Receive the room link, assigned UID and personal invitation from the organizer. Receive the media key through a separate authenticated channel. Keep both secrets out of the URL.
2. Open the HTTPS link. Enter your assigned UID, personal code and 64-character media key. Use **Auto** for transport and start with 360p on a limited uplink. If you are a presenter, grant camera and microphone permission when prompted.
3. Check the encryption badge before sharing. A viewer joins without capture and cannot publish. Only presenters can share their own camera, microphone and screen. Select **Leave** to disconnect.
4. The browser reauthorizes before ticket expiry and reconnects. A short interruption is expected. Audio and camera choices are retained. Start screen sharing again after reconnecting.
5. The organizer must enroll everyone before the first ticket is issued. Removing a member ends the protected room. The remaining members receive new personal codes and an independent media key in a new room.

### Production paths

| Public path | Destination | Purpose |
| --- | --- | --- |
| HTTPS `/meeting.html` and local JS/Wasm | Nginx | Trusted client code |
| HTTPS `/api/config`, `/api/token` | Gunicorn Unix socket | Fixed endpoints and signed, short-lived authorization |
| HTTPS `/certificate.sha256`, WSS `/ws` | SFU browser listener on loopback | QUIC certificate digest and media fallback |
| UDP 4433, WebTransport `/moq` | SFU | Browser media transport |
| No public route | `127.0.0.1:8080` | Operations, metrics and room administration |

The organizer controls membership locally. The issuer stores invitation and media-key hashes in SQLite. Anyone holding a personal code may request a ticket under its identity. Use an authenticated account backend when you need device binding or individual sign-in.

### Auto

**Auto** tries WebTransport first. If it cannot open, the meeting tries WSS QMUX on the same server. On the shared ARM host the WebSocket endpoint is `/meeting/ws`. Selecting WebTransport or WebSocket manually disables automatic switching.

- **During a call**, Auto samples accepted foreground cameras every 500 ms. It shows `Video unstable` below 3 decoded frames per second over 2 seconds. A freeze triggers a switch after 4 seconds if video still arrives or writes are blocked, or after 5 seconds if only audio continues. Auto allows 8 seconds for the first picture when only audio arrives. It also switches after 6 seconds below 3 fps without recent recovery.
- **If both media streams stop** after video was playing, Auto checks the existing room catalog subscription once after 2 seconds of silence. A successful write with no control response for 2 more seconds can start WSS preparation. At 4 seconds without a response, Auto can switch. Returning media or a control reply cancels this check. An idle meeting that has never received video does not trigger it.
- **Before switching**, Auto can start preparing WSS up to 2 seconds early. It requests a fresh ticket and verifies both WebSocket and MOQT while WebTransport carries the call. Recovery, a camera change or leaving cancels the candidate. If preparation fails, the current call continues and quality-based retries wait at least a minute. If WebTransport fails unexpectedly, Auto can reuse an ongoing check or start a fresh WSS connection. A normal disconnect, server drain or explicit leave ends automatic recovery.
- **After switching**, the room, identity, media key and mute settings stay the same. Media may pause briefly as tracks reconnect. Renewals stay on WSS. Leave and join again to retry WebTransport. Quality checks pause in the background and while presenting your screen. Idle calls and authentication errors do not count as poor video.
- **On WSS**, the SFU uses ping replies to detect data queuing beyond the reverse proxy. It can reduce video quality or pause video briefly to keep audio flowing. When the queue clears, the SFU requests a fresh keyframe.

When a participant turns off their camera, the meeting adds an empty `events-lc-camera-off` track to that participant’s room catalog entry, with a `-sframe` suffix in encrypted rooms. Auto ignores that camera until the entry disappears. The SFU and room members can see the status. It carries no media. Older senders that omit this signal may still trigger a switch during a long audio-only interval.

### Media features
- **Zero-Copy Wasm-GC Data Path**: `lunacast_wasm.wasm` handles MOQT `draft-23` control/session state, ~20-byte LOC headers, MSF Catalog diffs, and `SlewClock`, while media payloads stream directly in JS without Wasm heap copies.
- **Audio & Video Features**:
  - Camera Simulcast (`360p+720p`, `360p+1080p`, `180p+360p`, or single layer) with H.264 by default and optional [H.265/HEVC](#h265).
  - Opus 48 kHz audio played through a persistent `AudioWorkletNode` ring jitter buffer (`web/audio_ring_worklet.js`) with `DynamicsCompressorNode` and RFC 6464 active-speaker halo.
  - Dynamic `1080p` screen sharing (with synthetic test-card fallback when camera/mic are absent).
  - Automatic mobile portrait camera rotation baking and dynamic portrait/landscape encoder switching.
  - Protected meetings require RFC 9605 SFrame. All senders verify their media key before device capture. The SFU checks track labels. Only trusted clients and secure key distribution provide media confidentiality.

---

## 2. Prerequisites & Browser Matrix

### Build & Local Run Requirements
- Run `git submodule update --init --recursive` and `python3 scripts/check_package_boundaries.py` in the checkout to select and verify the pinned `vendor/moonquic` before a source or Docker build.
- **MoonBit toolchain** (`moon`) for building `cmd/lunacast` (Native) and `wasm_sdk` (`wasm-gc`).
- **Python 3.10+** (standard library only) for `examples/meeting_dev_server.py`.
- **OpenSSL** (bundled on macOS/Linux) for automatic LAN self-signed TLS certificates; optional **`mkcert`** for locally trusted certificates.
- A Linux VM uses systemd, Nginx and a dedicated Python virtual environment for Gunicorn.

### Browser Compatibility

| Platform / Browser | Transport Used | Video / Audio | Notes |
| :--- | :--- | :--- | :--- |
| Desktop Chrome / Edge (macOS, Windows, Linux) | WebTransport (QUIC/H3) → WSS fallback | WebCodecs H.264, optional H.265, Opus and AudioWorklet | Start with H.264 at 720p. If bandwidth is limited, choose 360p before joining. |
| Android Chrome | WebTransport (QUIC/H3) → WSS fallback | WebCodecs H.264 + Opus + AudioWorklet | Portrait camera auto-rotated & encoded upright |
| iOS / iPadOS Safari (16.4+) | WSS `QMUX-v1` (automatic fallback) | WebCodecs H.264 + Opus + AudioWorklet | Tap page/Join once to unlock WebAudio playback |
| Firefox | WSS `QMUX-v1` (or WebTransport) | WebCodecs H.264 + Opus | Uses `VideoFrame(videoEl)` capture fallback |

### H.265

For a two-way HEVC call, **both devices need encoding and decoding support**. Availability depends on the browser, operating system and hardware. The meeting asks WebCodecs to prefer hardware acceleration. A successful probe does not confirm which hardware will run the codec.

- **Sender**. Choose H.265 under **Video Codec** before joining. If the encoder probe fails for the selected resolution, the sender logs `falling back to H.264` and uses H.264.
- **Viewer**. If the video tile says `Unsupported: H.265`, ask the sender to leave, select H.264 and rejoin. The SFU forwards the original media. Switching between WebTransport and WSS cannot change its codec.

---

## 3. Local and LAN development

### 3.1 Loopback

```sh
./examples/04_browser_meeting_demo.sh
```

Open the printed loopback URL in two windows with the same room and different UIDs. Plain HTTP is limited to the local test path. The wrapper starts the development server with the explicit `--development-only` flag. Do not proxy this service to the Internet.

### 3.2 Private LAN

```sh
export LUNACAST_MEETING_ACCESS_CODE="$(openssl rand -hex 24)"
BIND_HOST=0.0.0.0 PUBLIC_HOST=meet.lan.example.com \
TLS_CERT=/path/fullchain.pem TLS_KEY=/path/privkey.pem \
./examples/04_browser_meeting_demo.sh
```

Use a private test network. Supply a certificate trusted by all devices, and set a shared code of at least 16 characters before starting. Provide the value separately. Restrict the test ports to the LAN and leave the admin listener on loopback. The wrapper also supports a local development CA.

### 3.3 Invitation and media credentials

| Field | Invitation-only service | Development portal |
| --- | --- | --- |
| Room and UID | Must match an active invitation | Chosen by the test participant |
| Access code | Personal, revocable, bound to room, UID and role | Shared LAN gate, optional on loopback |
| Media key | Required for protected rooms, distributed independently | Optional matching passphrase for SFrame tests |
| Rate | Fixed by the issuer | Capped by the server even for a zero request |

### 3.4 Links

Only `room` and `uid` can prefill a production meeting. The copy button includes only `room`. Both identifiers use 1–32 ASCII letters, digits, underscores or hyphens. Production ignores transport and codec overrides in links. Debug server addresses, credentials and rate overrides cannot be imported from URLs.

The development portal additionally accepts `mode` (`auto`, `wt`, `ws`), `codec` (`h264`, `h265`) and `vmode` (camera preset). Never put secrets in a fragment or query string.

### 3.5 Built-In Smoke Test & Headless Chrome E2E

```bash
# Fast non-interactive HTTPS + security guard + HEAD/host-sanitization smoke check
./examples/04_browser_meeting_demo.sh --smoke-check

# Full 2-party Headless Chrome E2E (WT <-> WSS AV, 1080p screen share, leave/rejoin, TLS hot-reload)
./examples/04_browser_meeting_demo.sh --e2e

# Verify two-way media, interrupt the publisher’s UDP path and rejoin under the same identity.
moon build --target native --release cmd/lunacast cmd/lunacast-cli bench/udp_netem_proxy
./scripts/build_web_wasm.sh
moon run --deny-warn scripts/test_room_rejoin.mbtx
```

The default is loopback. `--e2e` uses a temporary HTTPS certificate and a random access code. Pass `--bind=0.0.0.0` only for testing on a trusted LAN. Use `--loopback-only` to restrict listeners to the local machine. `CHROME_SIMULCAST_OK` reports the rendered 1080p → 360p → 1080p transition on one subscription as screen sharing starts and stops, with its track alias, keyframe checks, decoder errors and longest paint gap.

### 3.6 Weak-network audio and video

Choose the same **Video Quality** preset on both ends. Repair requires SFrame and WebTransport. The camera uses ordinary recovery over WSS or when media encryption is disabled.

| Video Quality | Development link only | When to use it |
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

## 4. Transport and credential boundaries

For a VM, terminate HTTPS on Nginx and bind the SFU browser port to `127.0.0.1:8443`. Its browser routes are exactly `/ws` and `/certificate.sha256`. Never use `--admin-http` as a general upstream. WebTransport uses an independent certificate whose digest is fetched over the same trusted origin. The issuer, origin allowlist, audience, Nginx host and CSP must agree. A direct external WSS listener requires TLS and the explicit HTTPS origin policy.

Pin the issuer and audience with `--auth-issuer` and `--auth-audience` on the SFU. Use `--issuer` and `--audience` when manually minting tickets. The defaults are `lunacast` and `lunacast-moq`. Supply both `nbf` and `exp` with a window up to 43,200 seconds. An HS256 key needs at least 32 random bytes. Prefer an independent Ed25519 key pair for each deployment.

## 5. Production deployment

Follow the [systemd installation, secure invitations and recovery runbook](../deploy/meeting/README.md). Its production endpoint accepts only `room`, `uid` and `accessCode` on a same-origin HTTPS JSON POST. Rate, role, namespace, encryption policy and lifetime come from the issuer. Credentials are never accepted through links. The operator controls membership from SSH.

| Setting | Shipped example | Scope |
| --- | --- | --- |
| Issued JWT | 600 s, up to 4 Mbit/s of outgoing media | One member in one room, renewed after reauthorization |
| Ingress | 12 Mbit/s, 1 s burst | Application bytes per peer on QUIC and QMUX |
| Publication | 120 objects/s | Per track |
| Admission | 32 rooms, 32 connections per room, 256 clients | Single worker, including viewers. Use smaller values on constrained VMs. |
| Revocations | Pre-provisioned `--revocation-file`, checksummed, capped at 64 MiB | Keep on persistent storage and monitor growth |

### Additional deployments and integrations

- For Docker, build the current source and mount only the necessary credentials and private persistent state for UID 10001. Publish UDP 4433 through a reviewed network path. The container image provides the SFU. Supply the trusted portal separately.
- The [optional orchestration templates](../deploy/README.md) require prepared state and secrets. Deploy the same tested build. An older image may not recognize the security flags.
- Remote directories need `rediss://` or HTTPS for etcd. A remote SFU reads the directory before admitting clients. An incomplete scan or directory failure suspends new grants on that worker. Cluster replication is asynchronous. A successful local kick does not prove every remote worker has disconnected. Verify every node before relying on a cluster for a protected meeting.
- Keep webhooks and agents off unless required. Use HTTPS and a separate high-entropy signing key of at least 32 bytes. Validate signatures and deduplicate deliveries. Use the durable membership and revocation stores for access decisions.
- A recorder, AI agent or RTMP source requires separate authorization, explicit key distribution and a retention decision. A ratchet derived from an old secret cannot exclude its former holders.

### Two SFUs in one meeting

For a small private cluster, enable `--gossip-room-catalog=true` on both nodes. Each SFU builds a local MSF catalog from its publishers and visible tracks announced by the other node. Media crosses the mTLS QUIC link on demand. A publisher leaving one node leaves the other node's tracks intact.

Keep each node's authentication, origin, revocation file and admission limits. Replace its standalone directory settings with the flags below. These example addresses belong to an encrypted private network. On the second node use ID `2`, swap the addresses and trust the first node's mesh CA.

```sh
--role=standalone --workers=1 --server-mode=sfu --node-id=1 \
--auto-room-catalog=true --gossip-room-catalog=true --cluster=gossip \
--gossip-listen=10.20.0.1:7946 --cluster-endpoints=10.20.0.2:7946 \
--mesh-listen=10.20.0.1:4434 --mesh-advertise=10.20.0.1:4434 \
--trusted-cert-files=/etc/lunacast/peer-mesh-ca.der
```

Use the same cluster secret and separate node certificate seeds. Allow UDP 7946 and 4434 only between the two peers. A stateful firewall must also allow replies from UDP 4434 to the initiating peer's ephemeral port. Gossip authenticates metadata without encrypting it. Use one invitation database and sign tickets for each portal's own HTTPS origin and audience. Keep the signing key on the issuer. Admin HTTP stays on loopback.

This option defaults to off and requires one worker per node. Each publisher snapshot carries at most 64 visible track names and must fit in 5,992 bytes. Snapshots refresh every second and expire after five seconds without a refresh. Hidden publishers, recorders and administrative key-control tracks are excluded. Use a separate recording notification policy if recording is needed.

Test with a disposable encrypted room and a presenter on each portal. Confirm audio and video in both directions. On each node, check that `lunacast_cascade_active_pulls` is positive **and** `lunacast_cascade_bytes_total` increases during the call. A pending pull can already count as active. Confirm that a departing publisher disappears and closing the room disconnects both sides. One successful local kick does not confirm remote removal.

### Local regression suite

```sh
moon build --target native --release cmd/lunacast
./scripts/build_web_wasm.sh
moon test --target native server cluster
node scripts/test_sframe_webcrypto.mjs
node --test scripts/test_meeting_security.mjs
python3 scripts/test_meeting_issuer.py -v
python3 scripts/e2e_chrome_invites.py
python3 scripts/e2e_chrome_invites.py --realtime-renewal
```

The final command waits for both clients to renew under their actual timers. The shorter test triggers the same callback directly. Neither test needs a public site.

---

## 6. Observability & Troubleshooting

### Prometheus on `http://127.0.0.1:8080/metrics` with the dedicated read-only credential

| Metric | Healthy Expectation |
| :--- | :--- |
| `lunacast_active_peers` | External connected peers (excludes internal virtual peers; drops to `0` after everyone leaves) |
| `lunacast_active_tracks` | Active published tracks (drops to `0` ~3s after room empties) |
| `lunacast_cache_bytes_used` | Compare per-worker usage with `lunacast_cache_cap_bytes`. Use `--node-cache-mib` to divide a node budget across workers |
| `lunacast_subscribe_setup_duration_ms` | One observation per confirmed downstream subscription, including upstream wait time. Cancellations and timeouts are excluded |
| `lunacast_upstream_setup_duration_ms` | Time to establish a namespace or L2/L3 cascade pull. Subscribers that share a pull produce one upstream observation |
| `lunacast_node_draining` | `0` during normal operation; `1` during graceful drain |
| `lunacast_cascade_active_pulls` | Active inter-worker / inter-node pulls |
| `lunacast_route_leases` | Last confirmed lease states for `origin` and `cascade`. Expect zero `expired` routes during normal renewals |
| `lunacast_route_write_failures_total` | Failed publications or withdrawals. Check directory connectivity and write latency if it keeps rising |
| `lunacast_sfu_tick_duration_ms` | Duration of the SFU control tick per worker, in milliseconds |
| `lunacast_sfu_tick_overruns_total` | Count of ticks longer than 100 ms. Check CPU and room subscriptions if it keeps rising |

### Common Issues

- **403 at the issuer**. Confirm the exact HTTPS origin, invitation, UID and room. Check `sudo lunacast-meeting status ROOM` for closure or revocation. Lost keys require a fresh room.
- **503 or failed readiness**. Check the private database, journal, signer preflight, directory health and permissions. Do not reset state or switch off authorization to restore service.
- **Pending kicks**. Run `sudo lunacast-meeting sync` after service recovery. Until confirmation, older tickets can remain active. Stop sharing sensitive material.
- **No camera or microphone**. Check the presenter role, browser permissions and certificate trust. On mobile, tap the audio control to resume playback if needed.
- **WebTransport fallback**. Check UDP 4433, the exact origin and the same-origin digest endpoint. WSS over HTTPS remains available when the network allows WebSocket upgrades.
- **Rejoining after network loss**. The page waits for audio and video publication confirmations. A busy track triggers a visible, bounded retry. Close any other tab publishing with the same account. The server preserves a responsive owner. If retries run out, let the old connection expire and rejoin. Check credentials and room limits for authorization or quota errors.
- **Local development**. A LAN host needs HTTPS and the development code. A duplicate active UID can produce HTTP 409. Use a different UID per device.
