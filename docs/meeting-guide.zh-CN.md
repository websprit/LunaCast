# LunaCast 视频会议使用与部署手册

[English](./meeting-guide.md) | 简体中文

本手册覆盖 **LunaCast MOQT `draft-23` 浏览器多方视频会议**（`web/meeting.html`）的端到端使用、本机与局域网多设备（电脑 + 手机）联调、TLS 证书方案以及生产级部署（Docker、Kubernetes、`systemd`）。

---

## 1. 架构与核心特性

LunaCast 会议系统由纯 MoonBit 多进程 SFU 服务端（`cmd/lunacast`）与零打包浏览器客户端（`web/lunacast_wasm.wasm`，`wasm-gc`）组成：

```text
浏览器端（电脑 / 手机）                               LunaCast 服务端 / 门户
┌───────────────────────────────────────┐          ┌──────────────────────────────────────────┐
│ web/meeting.html + meeting.js         │  HTTPS   │ 开发门户 (examples/meeting_dev_server)   │
│  • WebCodecs H.264 / H.265 + Opus 48k │ ───────▶ │  • 托管 web/、/api/config、/api/token    │
│  • AudioWorklet 环形抖动缓冲           │  (8090)  │  • 同源 /ws 代理与 /certificate.sha256    │
│  • 移动端竖屏方向烘焙与横竖屏自适应    │          └────────────────────┬─────────────────────┘
│  • Wasm-GC 控制面 / JS 零拷贝数据面    │                               │ (仅回环 admin/ws)
│                                       │  QUIC/H3 (4433/udp)           ▼
│  WebTransport（优先）─────────────────┼──────────────────▶ ┌────────────────────────────────┐
│  WSS QMUX-v1（自动降级）──────────────┼── (8443/tcp TLS) ─▶│ lunacast (--role=standalone)   │
└───────────────────────────────────────┘                    │  • 多 Worker CID 单端口路由    │
                                                             │  • 原生 WSS + /cert.sha256     │
                                                             │  • 管理面 HTTP (仅 127.0.0.1)  │
                                                             └────────────────────────────────┘
```

核心能力：
- **双传输自动降级**：优先使用 **WebTransport over HTTP/3**（`moqt-23`），自动拉取 `/certificate.sha256` 完成自签名指纹校验；在不支持 WebTransport 或封禁 UDP 的环境（如 iOS Safari、企业防火墙）自动无缝降级到 **WSS `QMUX-v1`**（`/ws`）。
- **Wasm-GC 控制/数据面分离**：`lunacast_wasm.wasm` 负责 MOQT `draft-23` 会话状态机、约 20 字节 LOC 帧头、MSF 目录增量解码与 `SlewClock`；媒体载荷在 JS 侧零拷贝直传，避免 Wasm 线性内存拷贝开销。
- **会议音视频能力**：
  - 摄像头 Simulcast（`360p+720p`、`360p+1080p`、`180p+360p` 或单层），支持 H.265/HEVC 硬件探测并自动回退 H.264。
  - Opus 48 kHz 音频采用常驻 `AudioWorkletNode` 环形抖动缓冲（`web/audio_ring_worklet.js`）+ `DynamicsCompressorNode` 混音防爆音 + RFC 6464 主讲人发光环。
  - 动态 `1080p` 屏幕共享（无摄像头/麦克风时自动回退合成测试音视频源）。
  - 移动端竖屏摄像头自动方向烘焙与横竖屏动态编码切换（通话中旋转手机不拉伸、不横躺）。
  - 可选**标准 IETF `RFC 9605 (SFrame)` 媒体端到端加密（E2EE）**（`web/e2ee_crypto.js`，与纯 MoonBit `sframe/` 核心包 100% 比特级同构）：基于 WebCrypto `PBKDF2-HMAC-SHA256`（`100,000` 次迭代）派生房间主密钥，经 `HKDF` 为每条流派生独立 SFrame `base_key`（默认 `AES_128_GCM_SHA256_128`，完整支持 RFC 9605 + RFC 10079 全部 8 套密码套件），采用标准紧凑可变长 SFrame 帧头、64-bit `KID`、128 帧滑动防重放窗口及带长度前缀的 `(room, uid, kind, groupId, objectId, isKeyframe)` 上下文 `metadata` AAD；`*-sframe` 轨道在 MSF 目录中声明 `"encryptionScheme": "sframe"` 并使用独立 `altGroup` 隔离明文降级，口令永不离开浏览器，公开 `LOC (0x0B)` 属性头继续驱动 SFU 零解密主讲人提权、Dynacast 与跨轨切层。

---

## 2. 环境要求与浏览器兼容性

### 本地构建与运行依赖
- 源码和 Docker 构建前，在仓库中执行 `git submodule update --init --recursive`。工作区从 `vendor/moonquic` 加载依赖。
- **MoonBit 工具链**（`moon`）：用于编译 `cmd/lunacast`（Native）和 `wasm_sdk`（`wasm-gc`）。
- **Python 3.10+**（仅标准库）：运行开发门户 `examples/meeting_dev_server.py`。
- **OpenSSL**（macOS / Linux 自带）：自动生成局域网 IP SAN 自签名 HTTPS 证书；可选安装 **`mkcert`** 获得本机受信任证书。
- 生产部署可选：**Docker**、**Kubernetes（`kubectl`）** 或 **Linux `systemd`**。

### 浏览器支持矩阵

| 平台 / 浏览器 | 传输通道 | 音视频能力 | 说明 |
| :--- | :--- | :--- | :--- |
| 桌面 Chrome / Edge（macOS / Windows / Linux） | WebTransport (QUIC/H3) → WSS 降级 | WebCodecs H.264/H.265 + Opus + AudioWorklet | 全功能支持（含 1080p 屏幕共享） |
| Android Chrome | WebTransport (QUIC/H3) → WSS 降级 | WebCodecs H.264 + Opus + AudioWorklet | 竖屏摄像头自动扶正并按竖屏分辨率编码 |
| iOS / iPadOS Safari（16.4+） | WSS `QMUX-v1`（自动降级） | WebCodecs H.264 + Opus + AudioWorklet | 加入前需点击页面按钮以解锁 WebAudio 播放 |
| Firefox | WSS `QMUX-v1`（或 WebTransport） | WebCodecs H.264 + Opus | 自动回退至 `VideoFrame(videoEl)` 采集 |

---

## 3. 快速上手：本机与局域网多设备测试

### 3.1 一键启动

在仓库根目录执行：

```bash
./examples/04_browser_meeting_demo.sh
```

脚本会自动完成：
1. 构建 `web/lunacast_wasm.wasm` 与 Native Release 二进制 `_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe`。
2. 在内存中生成临时密钥（绝不通过 CLI 明文传参），启动 `lunacast` 监听 `0.0.0.0:4433/udp`（QUIC/WebTransport），并将 `admin-http` 严格绑定在 `127.0.0.1:8080`。
3. 启动 `examples/meeting_dev_server.py` 监听 `0.0.0.0:8090`（HTTPS），自动选用 `mkcert` 或自动生成覆盖 `127.0.0.1`、`localhost` 与所有本机局域网 IP 的 SAN 自签名证书。

如果本机 `127.0.0.1:8080` 已被其他服务占用，可通过环境变量覆盖端口：

```bash
ADMIN_PORT=18080 WEB_PORT=8090 QUIC_PORT=4433 ./examples/04_browser_meeting_demo.sh
```

### 3.2 电脑 + 手机局域网联调步骤

1. 确保电脑与手机连接在**同一个 Wi-Fi / 局域网**下。
2. 打开终端输出的局域网 HTTPS 链接（例如 `https://192.168.8.153:8090/meeting.html`）：
   - 电脑端：`https://<LAN-IP>:8090/meeting.html?room=standup&uid=pc`
   - 手机端：`https://<LAN-IP>:8090/meeting.html?room=standup&uid=phone`
3. **首次信任自签名证书**：每台设备首次打开会提示“连接不安全”，点击 **高级 → 继续前往**（iOS Safari 点击 **显示详细信息 → 访问此网站**）即可解锁 `SecureContext`（摄像头、麦克风、屏幕共享、WebCodecs 与 WebTransport 在局域网 IP 下必须运行在 HTTPS 环境中）。
4. **填写 `Server Access Code`（非回环模式必填）与可选 `E2EE Media Key`**：
   - 在启动终端日志中找到 `auto-generated Meeting Access Code: <8位十六进制码>`（或管理员配置的 `LUNACAST_MEETING_ACCESS_CODE`），填入页面的 **`Server Access Code`** 框。
   - 如需端到端媒体加密，同房间所有参会者在 **`E2EE Media Key`** 框中填入私下约定的相同口令（不需要加密则留空）。
5. 点击 **Join Meeting** 并允许摄像头与麦克风权限即可互通（注意：每个浏览器窗口/设备必须使用**不同的 `UID`**）。

### 3.3 `Server Access Code` 与 `E2EE Media Key` 的区别及使用方法

入会界面上的两个密码框职责完全独立，请勿混淆：

| 对比维度 | `Server Access Code`（门户签票访问码） | `E2EE Media Key`（端到端媒体加密密钥） |
| :--- | :--- | :--- |
| **由谁决定** | **服务端部署者统一设定**（`LUNACAST_MEETING_ACCESS_CODE` / `--access-code`；非 `127.0.0.1` 绑定未指定时启动自动生成 8 位随机码打印在终端日志）<br><sub>注：它不是参会者建房时自定义的“房间密码”，不能随意填写。</sub> | **参会者自己私下约定**（任意字符串，可随意自定义）<br><sub>注：创建会议的人可与同伴约定任意口令，同房成员填一致即可。</sub> |
| **是否必填** | 非回环（局域网 / K8s）默认**必填**（输入框自动显示）；纯本机 `--loopback-only` 默认免填隐藏 | **完全可选**（留空即关闭 E2EE，走常规 SFU 转发） |
| **是否发往服务端** | **是**（仅发往门户 `POST /api/token`，用于防陌生人刷取 JWT 入会票） | **否，绝不离开浏览器**（仅在本地通过 WebCrypto `PBKDF2-HMAC-SHA256` + `HKDF-SHA256` 派生 RFC 9605 `SFrame` 流密钥） |
| **填错或漏填的表现** | 无法入会，弹窗直接报错 `401 invalid or missing meeting access code` | 可以进入房间，但**无法解出任何远端画面与声音**（顶栏显示的 `E2EE: SFrame` 指纹不一致，明文降级轨在信令与帧层双重拦截，`e2eeAuthFailures` 递增，零明文泄露） |

> **参会者身份防冒充（`ParticipantIdentityLedger`）与远端 K8s 对接**
> `POST /api/token` 会为每个浏览器会话签发 HMAC 绑定的 `identityToken`：其他窗口试图抢注同一房间内已被占用的 `UID` 会返回 `409 Conflict`；被管理员 `/kick` 吊销后，同一会话即使尝试改名重领票也会被强制锁回原 `(uid, gen)`。管理接口 `POST /rooms/<id>/participants/<uid>/kick` 的吊销严格按 `(room_id, uid)` 房间隔离（不会误断开其他房间中的同名 `UID`），若跨节点集群目录写入失败则会显式返回 `503`（`cluster_synced: false`）。当门户对接远端独立 K8s SFU Pod 时，还可通过 `--ws-url=wss://<k8s-node>:8443/ws` 与 `--upstream-tls-ca=<tls.crt>` 直连 SFU 原生 TLS 端口。

### 3.4 页面 URL 查询参数速查（`meeting.html`）

| 参数名 | 示例值 | 作用说明 |
| :--- | :--- | :--- |
| `room` | `standup` | 房间 ID（`[A-Za-z0-9_-]{1,32}`） |
| `uid` | `alice` | 参会者 UID / 昵称（`[A-Za-z0-9_-]{1,32}`，同房间不同窗口须使用不同 UID） |
| `mode` | `auto` \| `wt` \| `ws` | 传输模式（`auto` 优先 WebTransport，失败自动降级 WSS QMUX-v1） |
| `vmode` | `720p` \| `1080p` \| `360p` \| `single720` \| `single1080` \| `adaptive-ramp` \| `adaptive-repair` \| `adaptive-fetch` \| `adaptive-sliding` \| `adaptive-idr` | 视频清晰度与 Simulcast 档位。在 Video Quality 中选择 Adaptive Single Layer，可从 360p 低码率起步，并在关键帧处按发送压力调整分辨率。WebSocket 回退后仍会逐步升档，无法根据 WebTransport 的写入积压降档。四种补帧档位见 3.6 节。 |
| `codec` | `h264` \| `h265` | 视频编码器偏好（`h265` 探测硬件支持失败时自动回退 H.264） |
| `rate` | `0`（或 `500000`） | 可选接收带宽上限（bps，`0` 表示不限） |
| `wt` | `https://host:4433/moq` | 开发调试覆盖 WebTransport 地址（禁止将同源 `/api/token` 自动签发的 JWT 发往非可信外部主机） |
| `admin` | `https://host:8443` | 开发调试覆盖 `/certificate.sha256` 与 `/ws` 基础地址（同样受非可信主机 JWT 防外泄保护） |
| `code`（或 `#code=`） | `my-portal-code` | 预填服务端设定的 `Server Access Code`（页面读取后立即通过 `history.replaceState` 从地址栏剥离） |
| `#e2ee`（仅限锚点） | `my-e2ee-passphrase` | 通过 URL `#` 锚点预填参会者约定的 `E2EE Media Key`（读取后即刻从地址栏抹除，绝不发往 HTTP 门户或 SFU） |

### 3.5 内置自检与无头 Chrome 端到端测试

```bash
# 快速非交互冒烟测试（HTTPS、跨源/重绑定安全守卫、HEAD 与主机名净化）
./examples/04_browser_meeting_demo.sh --smoke-check

# 完整双端无头 Chrome E2E（WT <-> WSS 音视频、1080p 屏幕共享、退房重进、TLS 零停机热重载）
./examples/04_browser_meeting_demo.sh --e2e
```

### 3.6 弱网下的音视频

发布端和订阅端在 **Video Quality** 中选择同一档位，也可在会议链接中设置 `vmode`。补帧需要启用 SFrame 和 WebTransport。未启用加密或回退到 WebSocket 时沿用普通自适应恢复。要停用补帧，重新入会时选择 `adaptive-ramp`。默认会议档位不变。

| Video Quality | 会议链接 | 适用场景 |
| --- | --- | --- |
| Adaptive + frame repair | `vmode=adaptive-repair` | 以 100 毫秒为初始等待时间，按需请求缺帧。 |
| Adaptive + timed FETCH | `vmode=adaptive-fetch` | 一张紧邻缺口的后续帧也能触发补帧。持续缺帧时可依据实测响应时间提前请求关键帧。实验功能。 |
| Adaptive + timed FETCH and sliding FEC | `vmode=adaptive-sliding` | 在自适应 FETCH 上叠加重叠的四帧窗口，每个窗口可重建一个缺失的摄像头差分帧。额外校验最多占已接纳摄像头密文字节数的 8%。实验功能。 |
| Adaptive + keyframe FEC and delivery feedback | `vmode=adaptive-idr` | 采用自适应 FETCH，按可用带宽选择关键帧分片宽度。接收端认证成功后回传加密回执，发送端据此调整下一张关键帧的目标码率。实验功能。 |

实时 WebTransport 通话会向浏览器请求低延迟发送。摄像头最多预开一条备用单向流。当前参考帧开流失败时，发送端只重试一次。重试失败就请求新关键帧。连续两组都失败时，下一次编码会稍等 100 毫秒。音频、屏幕共享和可丢弃的增强帧不触发这条恢复路径。

在 `adaptive-idr` 的低码率区间，如果较大差分帧伴随多次关闭延迟突增，发送端会暂时将编码目标下调 7%。这会减少每帧的数据量，也可能降低画质。参见[Chrome 上行实测](./benchmarks/stream-open-20261214.zh-CN.md)。

四档都保护关键帧。发送端根据写入积压短暂调低关键帧目标码率，有余量时为关键帧发送校验数据。接收端拿到连续前缀后，前三档最多可提前补齐最后两片，`adaptive-idr` 最多可补齐三片。若更早的缺口阻塞了后续数据，仍需等待原件或新的关键帧。接收端还会按需补取缺失的差分帧，预计赶不上解码期限时跳过请求。详见[恢复测试方法](./media-recovery.zh-CN.md)。

摄像头通常每编码 12 帧或每隔 625 毫秒请求关键帧，低码率下可延长到 48 帧或 2 秒。接收端按轨道限制乱序缓存。通过认证的迟到视频帧可以修复参考链，即使该帧没有绘制到画布。音频输出会等待上一次会议完成资源释放。

`./scripts/verify_local_k8s.sh` 使用 Google Chrome 进行双向加密通话。在 8% 和 10% 丢包下分别检查两个方向各 15 秒，每个方向平均每秒至少有 25 块 PCM 入队、10 帧视频绘制到画布，任何一次间隔均须短于一秒。音频指标测到浏览器将 PCM 交给工作线程或调度音频缓冲区为止，无法确认扬声器是否实际发声。

---

## 4. TLS 与证书部署方案

### 4.1 `lunacast` 原生 WSS TLS（生产推荐）

为 `lunacast` 同时传入 `--ws-listen`、`--tls-cert-file` 和 `--tls-key-file`，即可在独立端口原生终止 TLS：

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

**管理面物理隔离与安全默认策略**：
- **默认 Fail-Closed 与关闭调试 HTTP**：服务端默认要求提供有效 JWT 验签密钥（`--auth-jwt-secret-file` / `LUNACAST_AUTH_JWT_SECRET` / `LUNACAST_AUTH_JWT_ED25519_PUB`），未配置时拒绝启动（仅本地开发可显式传 `--allow-unauthenticated=true`）；`--enable-debug-http` 默认为 `false`（关闭 `/announced` 与 `/fetch/*`）。
- 对外 `--ws-listen`（`8443/tcp`）**仅开放** `GET /ws`（RFC 6455 `QMUX-v1`）与公开只读 `GET/HEAD/OPTIONS /certificate.sha256`（含 CORS 响应头）。
- `/metrics`、`/drain`、`/rooms/*`、`/healthz`、`/readyz`、`/livez` 在 `--ws-listen` 上统一返回 **`404`**，严格隔离在回环 `--admin-http`（`127.0.0.1:8080`）。

### 4.2 外部 Let's Encrypt 证书与热重载（开发门户）

在局域网或公网使用 Let's Encrypt 域名证书（`dns-01` 解析至局域网 IP）或短期公网 IP 证书运行 `04_browser_meeting_demo.sh`（磁盘证书更新时按 `mtime` 自动热重载，无需重启进程）：

```bash
PUBLIC_HOST=meet.lan.example.com \
TLS_CERT=/etc/letsencrypt/live/meet.lan.example.com/fullchain.pem \
TLS_KEY=/etc/letsencrypt/live/meet.lan.example.com/privkey.pem \
./examples/04_browser_meeting_demo.sh
```

---

## 5. 生产环境部署指南

### 5.1 端口矩阵

| 端口 | 协议 | 参数 | 暴露范围 | 用途 |
| :--- | :--- | :--- | :--- | :--- |
| `4433`（或 `443`） | UDP | `--listen` | 公网 / 局域网 | QUIC `moqt-23` + WebTransport HTTP/3（`h3`） |
| `8443`（或 `443`） | TCP | `--ws-listen` | 公网 / 局域网 | 原生 TLS WSS `QMUX-v1`（`/ws`）+ 只读 `/certificate.sha256` |
| `8080` | TCP | `--admin-http` | 仅回环 / 内网 | `/healthz`、`/readyz`、`/livez`、`/metrics`、`POST /drain`、`/rooms/*` |
| `4434` | UDP | `--mesh-listen` | 集群内网 | 节点间 L3 Raw QUIC mTLS 1.3 级联 |
| `7946` | UDP | `--gossip-listen` | 集群内网 | 可选鉴权 UDP Gossip（`--cluster=gossip`） |

### 5.2 Docker 多阶段构建与运行

仓库自带生产多阶段 [`Dockerfile`](../Dockerfile)（非 root `10001:10001` 运行，配合 `.dockerignore` 剔除构建产物）：

```bash
# 构建生产镜像
docker build -t lunacast:latest -f Dockerfile .

# 在宿主机准备密钥与 TLS 证书（建议权限 0440，属主 10001:10001）
mkdir -p /srv/lunacast/secrets /srv/lunacast/tls
openssl rand -hex 32 > /srv/lunacast/secrets/cluster-secret
openssl rand -hex 32 > /srv/lunacast/secrets/cert-seed
openssl rand -hex 16 > /srv/lunacast/secrets/admin-token
openssl rand -hex 24 > /srv/lunacast/secrets/auth-jwt-secret
# 将正式证书放到 /srv/lunacast/tls/tls.crt 与 tls.key

# 使用 host 网络启动（避免 Docker 用户态 NAT 带来的 UDP 转发损耗）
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

### 5.3 Kubernetes 部署

生产清单位于 [`deploy/k8s/`](../deploy/k8s/)，严格遵循 LunaCast 实时媒体部署红线：
- `hostNetwork: true` + `dnsPolicy: ClusterFirstWithHostNet`（绕过 `iptables`/`IPVS` conntrack 瓶颈；`Namespace` 配置 `pod-security.kubernetes.io/enforce: privileged` + `warn: baseline`）。
- 仅配置 `requests.cpu`，**严禁设置 `limits.cpu`**（避免 Linux CFS 配额节流引发实时媒体发包抖动）。
- 严禁命令行明文密钥（全部通过 Kubernetes `Secret` 文件挂载或环境变量注入）。
- 优雅无损排空：`preStop` + `--drain-grace-ms=30000` + `terminationGracePeriodSeconds: 90`。

部署步骤：

```bash
# 1. 部署前校验清单与服务端 CLI/环境变量契约一致性
python3 scripts/check_deploy_manifests.py

# 2. 创建命名空间、密钥与 TLS Secret（替换为真实随机密钥与证书）
kubectl apply -f deploy/k8s/namespace.yaml
kubectl -n lunacast create secret generic lunacast-secrets \
  --from-literal=cluster-secret="$(openssl rand -hex 32)" \
  --from-literal=cert-seed="$(openssl rand -hex 32)" \
  --from-literal=admin-token="$(openssl rand -hex 16)" \
  --from-literal=auth-jwt-secret="$(openssl rand -hex 24)"
kubectl -n lunacast create secret tls lunacast-tls \
  --cert=/path/to/fullchain.pem \
  --key=/path/to/privkey.pem

# 3. 按实际域名修改 deploy/k8s/configmap.yaml（LUNACAST_ALLOWED_ORIGINS、LUNACAST_PUBLIC_URI 等），
#    若使用自建镜像仓库，同步替换 daemonset.yaml（或 statefulset.yaml）中的 image 字段。
#    daemonset.yaml / statefulset.yaml 默认将 `--ws-listen=127.0.0.1:8443` 绑定到回环地址。
#    由同机 sidecar 或反向代理终止 TLS，避免公网暴露明文 WS。
#    如需在 8443 对外原生终止 WSS/HTTPS，请改为 `--ws-listen=0.0.0.0:8443`，将 `lunacast-tls` 挂载至 `/var/run/lunacast/tls`，
#    并添加 `--tls-cert-file=/var/run/lunacast/tls/tls.crt` 与 `--tls-key-file=/var/run/lunacast/tls/tls.key`。
#    因服务端默认启用 fail-closed 鉴权，请务必在 `lunacast-secrets` 中配置有效的 `auth-jwt-secret`（或 Ed25519 公钥）。
kubectl apply -k deploy/k8s/

# 4. 验证 Pod 就绪状态与（启用原生 TLS 后）WSS 管理面隔离
kubectl -n lunacast get pods -o wide
curl -sS https://<NODE-IP>:8443/certificate.sha256
# 对外 WSS 端口访问 /metrics 必须返回 404：
curl -sS -o /dev/null -w "%{http_code}\n" https://<NODE-IP>:8443/metrics
```

### 5.4 Linux 裸机 / 虚拟机（`systemd`）

模板位于 [`deploy/systemd/`](../deploy/systemd/)：

```bash
# 1. 应用内核 UDP 缓冲区调优
sudo cp deploy/systemd/99-lunacast-udp.conf /etc/sysctl.d/
sudo sysctl --system

# 2. 创建系统用户并安装二进制、环境变量文件与 systemd 服务单元
sudo useradd --system --no-create-home --shell /usr/sbin/nologin lunacast
sudo install -m 0755 _build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe /usr/local/bin/lunacast
sudo install -d -m 0750 -o root -g lunacast /etc/lunacast /etc/lunacast/secrets
sudo cp deploy/systemd/lunacast.env.example /etc/lunacast/lunacast.env
sudo chmod 0600 /etc/lunacast/lunacast.env   # 填入 LUNACAST_* 密钥路径/变量
sudo cp deploy/systemd/lunacast.service /etc/systemd/system/
# 按实际拓扑调整 /etc/systemd/system/lunacast.service 中的 ExecStart：
#   - 单机设为 --cluster=standalone，多机填写真实 https:// --cluster-endpoints（etcd）
#   - 模板已默认开启 `--auto-room-catalog=true` 与 `--enable-debug-http=false`，请按需配置 `--allowed-origins=https://meet.example.com`
#   - 请确保在 /etc/lunacast/lunacast.env 中配置有效 JWT 验签密钥（默认 fail-closed，未配置且未传 --allow-unauthenticated=true 将拒绝启动）
#   - 如需原生 WSS 降级，追加 --ws-listen=0.0.0.0:8443 --tls-cert-file=... --tls-key-file=...
sudo systemctl daemon-reload
sudo systemctl enable --now lunacast
```

### 5.5 生产前后端分离接入（替代 `meeting_dev_server.py`）

`examples/meeting_dev_server.py` 仅用于本机与局域网开发联调。上线生产时：
1. 运行 `./scripts/build_web_wasm.sh`，将构建后的完整 `web/` 目录部署到 CDN 或 Nginx/Caddy HTTPS 站点（如 `https://meet.example.com`）。保留所有 `.html`、`.js` 和 `.wasm` 文件的相对路径，包括动态导入的模块和音频工作线程脚本。将 `.wasm` 的 MIME 类型设置为 `application/wasm`。
2. 将该前端源加入 `lunacast` 的 `--allowed-origins`。
3. 在业务后端实现 `POST /api/token`，完成用户鉴权后签发作用域限定在房间内的 HS256 或 EdDSA JWT（格式与 `lunacast token --sub=<uid> --room=<room> --sources=camera,microphone,screen --ttl-sec=3600` 一致）。
4. `/api/config` 直接下发 `wtUrl: "https://media.example.com:4433/moq"` 与 `adminUrl: "https://media.example.com:8443"`（指向 `lunacast` 原生 `--ws-listen` TLS 端口）。

### 5.6 v0.2 企业级扩展能力（Helm、合规录制、OBS RTMP 推流、AI Agent 与自动 E2EE 轮换）

- **Helm 与全链路可观测**：使用标准 Chart [`deploy/helm/lunacast/`](../deploy/helm/lunacast/) 一键部署（通过 `helm lint`/`helm template` 校验，支持 `DaemonSet`/`StatefulSet`、`--server-mode=sfu|relay`、三级 `--cascade-reannounce` 及可选 `recorder`/`rtmpIngest`），导入 [`deploy/grafana/lunacast-overview.json`](../deploy/grafana/lunacast-overview.json)（覆盖 26 组 Prometheus 指标）并启用 [`deploy/k8s/monitoring/`](../deploy/k8s/monitoring/) 告警规则。
- **合规录制与 DVR 点播回放**：签发录制器票据（`lunacast token --room=<id> --sub=rec1 --hidden=true --recorder=true --can-publish=false`）并运行 `lunacast-recorder record --room <id> --format both`（输出 `0600` `.moqa` + CMAF fMP4 + 可选 S3 SigV4 分片上传）。`web/meeting.html` 所有参会者自动收到房间 MSF Catalog 标记 `com.lunacast.recording.active.v1` 并点亮 **`● REC`** 指示徽章。`cmaf_outputs` 按轨道报告片段数和解密失败次数。请求录制的媒体轨道缺少 CMAF 片段时，录制器以非零状态退出。使用 `lunacast-recorder replay` 回放并配合 `lunacast-cli fetch --from-ms <pts_ms>` 定位。混合归档会从 `.moqa` 记录重建各轨时间线。CLI 通过目录中的 `depends` 字段选择对应时间线，也可以用 `--timeline-track` 手动指定。
- 使用 **OBS 直播推流**时，运行 `lunacast-rtmp-ingest --rtmp-listen=0.0.0.0:1935 --tls-cert-file=... --tls-key-file=... --relay-addr=...`，打开 `web/watch.html` 播放 OBS 经 RTMP/RTMPS 推送的 H.264/H.265 视频和 AAC-LC（`mp4a.40.2`）或 Opus 音频，无需转码。
- **实时 AI 语音 Agent 与自动 E2EE 纪元轮换**：配置 `--agent-dispatch-webhook=<https-url>` 实现首人入会自动调度与 `RESET_STREAM(CANCELLED=0x0)` 语音打断（见 `examples/05_ai_voice_agent_demo.sh`）；签发管理员票据（`lunacast token --room=<id> --sub=mod --admin=true`）向 `e2ee-ctrl` 发布 `lunacast.e2ee.epoch.v1` 事件驱动全员自动有界轮换（`cur < next <= cur + 64`）及可插拔 KMS/MLS PCS 密钥注入，踢人 Webhook 自动携带 `"recommended_e2ee_rotation": true`。

---

## 6. 监控指标与常见问题排查

### Prometheus 关键指标（`http://127.0.0.1:8080/metrics`，需携带 `Authorization: Bearer <admin-token>`）

| 指标名 | 正常预期 |
| :--- | :--- |
| `lunacast_active_peers` | 当前外部在线连接数（已剔除内部虚拟 Peer；全员退房后归 `0`） |
| `lunacast_active_tracks` | 当前活跃媒体轨数（空房约 3 秒后自动回收归 `0`） |
| `lunacast_cache_bytes_used` | 当前缓存字节数（严格低于 `lunacast_cache_cap_bytes`，空房归 `0`） |
| `lunacast_node_draining` | 正常运行时为 `0`，优雅排空期间为 `1` |
| `lunacast_cascade_active_pulls` | 跨 Worker / 跨节点活跃级联拉流数 |
| `lunacast_route_leases` | 按 `origin` 和 `cascade` 查看最后确认的租约状态。正常续租时 `expired` 为 0 |
| `lunacast_route_write_failures_total` | 写入或撤销失败累计次数。持续增长时检查目录服务连接和写入延迟 |
| `lunacast_sfu_tick_duration_ms` | 每个 Worker 的 SFU 控制循环耗时直方图，单位为毫秒 |
| `lunacast_sfu_tick_overruns_total` | 控制循环超过 100 毫秒的累计次数。持续增长时检查 CPU 和房间订阅数 |

### 常见问题排查

- **报错 `Failed to join meeting: invalid or missing meeting access code`（`401`）**：门户启用了签票口令保护，不能留空或随意填写。请查看门户启动日志输出的 `auto-generated Meeting Access Code: <口令>`（或部署时配置的 `LUNACAST_MEETING_ACCESS_CODE` / `--access-code`），填入页面的 **`Server Access Code`** 输入框。
- **报错 `participant uid '...' is already claimed by another active session`（`409`）**：门户的 `ParticipantIdentityLedger` 已将该房间内的这个 `UID` 绑定给另一个浏览器窗口/设备以防止身份冒充；在新标签页、无痕窗口或另一台设备入会时请填写不同的 `UID`（例如 `alice`、`bob`）。
- **开启 E2EE 后已进房但看不到对方画面 / 听不到声音**：请核对同房间所有参会者填写的 **`E2EE Media Key`** 是否完全一致（对比页面顶栏显示的 `E2EE: SFrame` 密钥指纹，一致才会解密；只要有一方漏填或填错就会被 RFC 9605 SFrame AEAD 认证直接拦截丢弃）。
- **端口 `8080` 被占用**：启动时改用 `ADMIN_PORT=18080 ./examples/04_browser_meeting_demo.sh`。
- **局域网打开后无法调用摄像头 / 麦克风 / WebCodecs**：误用了明文 `http://`，请改用 `https://<LAN-IP>:8090/meeting.html` 并在浏览器中放行一次自签名证书。
- **手机打不开局域网链接**：确认电脑与手机在同一 Wi-Fi（开启 AP 隔离的访客 Wi-Fi 会拦截设备间通信），并确认宿主机防火墙已放行 `8090/tcp`、`4433/udp`（生产原生 WSS 模式需放行 `8443/tcp`）。
- **iOS Safari 加入后没有声音**：iOS 策略要求用户点击手势才能恢复 `AudioContext`，点击 **Join Meeting** 或入房后轻点一次 **Speaker** 按钮即可出声。
- **自动降级到了 WS `QMUX-v1`**：
  - **iOS / iPadOS Safari**：Safari 本身不支持 WebTransport，会自动回落到 `WSS QMUX-v1`（属正常预期；也可在链接中附加 `&mode=ws` 跳过 3.5 秒 WebTransport 探测直接秒连）。
  - **Android Chrome / 局域网其他 PC Chrome**：如果手机端或局域网设备未能连上 WebTransport 而回落到了 `WS QMUX-v1`，请依次排查：（1）macOS / Linux 宿主机防火墙是否拦截了局域网入站的 QUIC UDP 端口（默认 `4433/udp`，或自定义 `QUIC_PORT` 如 `14433/udp`）；（2）当前 Wi-Fi 路由器是否开启了 AP 隔离 / 客户端隔离；（3）确认 `/api/config` 下发的 `wtUrl`（`--wt-url`）指向宿主机真实局域网 IP，而非仅本机可见的容器/虚拟机私有网段 IP；（4）企业网络封禁 UDP 或 WebTransport 证书指纹校验未通过时，检查 `/certificate.sha256` 是否返回 `200` 及 64 位十六进制指纹。
