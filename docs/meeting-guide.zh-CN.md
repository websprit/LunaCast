# LunaCast 视频会议使用与部署手册

[English](./meeting-guide.md) | 简体中文

公网邀请制会议请使用[虚拟机部署手册](../deploy/meeting/README.zh-CN.md)。本地开发请从第 3 节开始。

## 1. 参加和组织保密会议

1. 从组织者处获取会议链接、指定 UID 和个人邀请码。通过另一个经过身份验证的渠道接收媒体密钥。两项秘密都不要放进链接。
2. 打开 HTTPS 链接，输入指定 UID、个人邀请码和 64 个字符的媒体密钥。传输方式选择 **Auto**，上行有限时先用 360p。发言者按提示允许摄像头和麦克风。
3. 分享前确认加密标记。旁听者入会不采集，不能发布。发言者可发布自己的摄像头、麦克风和屏幕。点击 **Leave** 断开。
4. 浏览器会在票据到期前重新验证成员资格并重连，期间会短暂中断。麦克风和摄像头开关保持原状。重连后请重新发起屏幕共享。
5. 组织者需要在首次签票前邀请齐所有人。移除成员会结束保密会议，剩余成员收到新房间的个人邀请码及独立新媒体密钥。

### 生产访问路径

| 公网路径 | 目标 | 用途 |
| --- | --- | --- |
| HTTPS `/meeting.html` 和本站 JS/Wasm | Nginx | 可信客户端代码 |
| HTTPS `/api/config`、`/api/token` | Gunicorn Unix 套接字 | 固定端点与签发短期权限票据 |
| HTTPS `/certificate.sha256`、WSS `/ws` | SFU 回环浏览器监听 | QUIC 证书摘要和媒体回退 |
| UDP 4433，WebTransport `/moq` | SFU | 浏览器媒体传输 |
| 无公网路由 | `127.0.0.1:8080` | 运维、指标和房间管理 |

组织者在本机管理成员。签票端将邀请码与媒体密钥的摘要保存于 SQLite。个人邀请码的持有者可以该身份申请票据。如需设备绑定或个人实名登录，请接入带账户认证的业务后端。

### Auto

**Auto** 优先建立 WebTransport 连接。建连失败时，会议会尝试同一台服务器的 WSS QMUX。复用站点的 ARM 节点使用 `/meeting/ws`。手动选择 WebTransport 或 WebSocket 后不会自动切换。

- **通话中**，Auto 每 500 毫秒检查一次前台已成功订阅的远端摄像头。最近 2 秒平均解码不足 3 帧/秒时显示 `Video unstable`。如果仍能收到视频或发送受阻，画面冻结 4 秒后触发切换。仅音频继续时，已出过画面则等 5 秒，入会尚未出画面则等 8 秒。间歇出画面但 6 秒平均低于 3 帧/秒且近期未恢复，也会触发切换。
- **音视频同时中断时**，如果此前已有画面，Auto 会在连续 2 秒没有媒体后，利用现有的房间目录订阅检查一次连接。请求写入成功后，再等 2 秒仍无控制应答即可准备 WSS，等满 4 秒仍无应答才切换。媒体恢复或收到控制应答即取消检查。一直没有画面的空闲会议不会触发这项检查。
- **切换前**，Auto 最多可提前 2 秒准备 WSS。原有 WebTransport 继续承载通话，同时申请新票据并验证 WebSocket 和 MOQT 握手。画面恢复、摄像头订阅变化或离会时取消备用连接。准备失败时继续通话，至少 1 分钟后才会因质量问题重试。若 WebTransport 异常断开，Auto 可复用正在准备的连接或重新发起 WSS 连接。正常关闭、服务端通知下线或主动离会后均不会自动重连。
- **切换后**，房间、身份、媒体密钥及麦克风和摄像头的开关状态保持不变。媒体轨重连时可能短暂停顿。后续续签沿用 WSS，离会后重新加入可再试 WebTransport。页面进入后台或自己共享屏幕时暂停质量检测。通话空闲和认证失败不计为视频卡顿。
- **使用 WSS 时**，SFU 通过 Ping 的应答检测反向代理之后的排队。必要时会降低画质或短暂停发视频，优先保持音频传输。积压缓解后，SFU 会请求新的关键帧。

参会者主动关闭摄像头时，会议会在该成员的房间目录下增加一条空轨道 `events-lc-camera-off`，加密会议另加 `-sframe` 后缀。Auto 会忽略这路摄像头，直到标记消失。SFU 和同一房间的成员可见此状态，轨道不传输媒体。旧版发送端如果未提供这个标记，长时间只传音频仍可能触发切换。

### 媒体能力
- **Wasm-GC 控制/数据面分离**：`lunacast_wasm.wasm` 负责 MOQT `draft-23` 会话状态机、约 20 字节 LOC 帧头、MSF 目录增量解码与 `SlewClock`；媒体载荷在 JS 侧零拷贝直传，避免 Wasm 线性内存拷贝开销。
- **会议音视频能力**：
  - 摄像头 Simulcast（`360p+720p`、`360p+1080p`、`180p+360p` 或单层），默认 H.264，可选 [H.265/HEVC](#h265)。
  - Opus 48 kHz 音频采用常驻 `AudioWorkletNode` 环形抖动缓冲（`web/audio_ring_worklet.js`）+ `DynamicsCompressorNode` 混音防爆音 + RFC 6464 主讲人发光环。
  - 动态 `1080p` 屏幕共享（无摄像头/麦克风时自动回退合成测试音视频源）。
  - 移动端竖屏摄像头自动方向烘焙与横竖屏动态编码切换（通话中旋转手机不拉伸、不横躺）。
  - 保密会议强制使用 RFC 9605 SFrame。发送方在采集设备前校验媒体密钥。SFU 检查轨道标记，媒体保密还依赖可信客户端和安全的密钥分发。

---

## 2. 环境要求与浏览器兼容性

### 本地构建与运行依赖
- 从源码或 Docker 构建前，在仓库中执行 `git submodule update --init --recursive` 和 `python3 scripts/check_package_boundaries.py`，拉取并核对固定的 `vendor/moonquic`。
- **MoonBit 工具链**（`moon`）：用于编译 `cmd/lunacast`（Native）和 `wasm_sdk`（`wasm-gc`）。
- **Python 3.10+**（仅标准库）：运行开发门户 `examples/meeting_dev_server.py`。
- **OpenSSL**（macOS / Linux 自带）：自动生成局域网 IP SAN 自签名 HTTPS 证书；可选安装 **`mkcert`** 获得本机受信任证书。
- Linux 虚拟机部署采用 systemd、Nginx 及运行 Gunicorn 的独立 Python 虚拟环境。

### 浏览器支持矩阵

| 平台 / 浏览器 | 传输通道 | 音视频能力 | 说明 |
| :--- | :--- | :--- | :--- |
| 桌面 Chrome / Edge（macOS / Windows / Linux） | WebTransport (QUIC/H3) → WSS 降级 | WebCodecs H.264、可选 H.265、Opus 和 AudioWorklet | 首次通话建议用 H.264 和 720p。带宽有限时，入会前改选 360p。 |
| Android Chrome | WebTransport (QUIC/H3) → WSS 降级 | WebCodecs H.264 + Opus + AudioWorklet | 竖屏摄像头自动扶正并按竖屏分辨率编码 |
| iOS / iPadOS Safari（16.4+） | WSS `QMUX-v1`（自动降级） | WebCodecs H.264 + Opus + AudioWorklet | 加入前需点击页面按钮以解锁 WebAudio 播放 |
| Firefox | WSS `QMUX-v1`（或 WebTransport） | WebCodecs H.264 + Opus | 自动回退至 `VideoFrame(videoEl)` 采集 |

### H.265

双向 HEVC 通话要求**两台设备都能编码和解码 H.265**。支持情况取决于浏览器、操作系统和硬件。会议页会请求 WebCodecs 优先使用硬件加速。探测通过也无法确认实际使用了哪种硬件。

- **发送端**在入会前从 **Video Codec** 选择 H.265。如果所选分辨率的编码器探测失败，日志会显示 `falling back to H.264`，发送端自动改用 H.264。
- **接收端**若看到画面标注 `Unsupported: H.265`，请发送方离会，改选 H.264 后重新加入。SFU 直接转发原始媒体，切换 WebTransport 和 WSS 无法改变编码格式。

---

## 3. 本机与局域网开发

### 3.1 本机回环

```sh
./examples/04_browser_meeting_demo.sh
```

在两个窗口打开输出的回环地址，使用相同房间和不同 UID。明文 HTTP 仅限本地测试。启动脚本通过显式的 `--development-only` 参数运行开发门户。请勿将此服务反代至公网。

### 3.2 私有局域网

```sh
export LUNACAST_MEETING_ACCESS_CODE="$(openssl rand -hex 24)"
BIND_HOST=0.0.0.0 PUBLIC_HOST=meet.lan.example.com \
TLS_CERT=/path/fullchain.pem TLS_KEY=/path/privkey.pem \
./examples/04_browser_meeting_demo.sh
```

请使用私有测试网络，配置所有设备都信任的证书，启动前设置至少 16 个字符的共享码并单独分发。将测试端口限制在局域网内，管理监听保持回环绑定。启动脚本也支持本地开发 CA。

### 3.3 邀请与媒体凭据

| 字段 | 邀请制服务 | 开发门户 |
| --- | --- | --- |
| 房间和 UID | 必须与有效邀请一致 | 由测试人员选取 |
| 访问码 | 个人专属，可撤销，绑定房间、UID 和角色 | 局域网共享码，本机回环可选 |
| 媒体密钥 | 保密会议必须使用，独立分发 | 可选相同口令测试 SFrame |
| 码率 | 由签票服务固定 | 即使请求为零也受服务端上限约束 |

### 3.4 会议链接

生产页面只接受 `room` 和 `uid` 预填。复制按钮只包含 `room`。两个标识符均由 1 至 32 个英文字母、数字、下划线或连字符组成。生产页面忽略链接中的传输和编解码配置。调试服务器地址、凭据及码率不能从 URL 导入。

开发门户还接受 `mode`（`auto`、`wt`、`ws`）、`codec`（`h264`、`h265`）及 `vmode`（摄像头档位）。请勿在片段或查询字符串中放入秘密。

### 3.5 内置自检与无头 Chrome 端到端测试

```bash
# 快速非交互冒烟测试（HTTPS、跨源/重绑定安全守卫、HEAD 与主机名净化）
./examples/04_browser_meeting_demo.sh --smoke-check

# 完整双端无头 Chrome E2E（WT <-> WSS 音视频、1080p 屏幕共享、退房重进、TLS 零停机热重载）
./examples/04_browser_meeting_demo.sh --e2e

# 首先验证双向音视频，再中断发布者的 UDP 通路并用同一身份重入。
moon build --target native --release cmd/lunacast cmd/lunacast-cli bench/udp_netem_proxy
./scripts/build_web_wasm.sh
moon run --deny-warn scripts/test_room_rejoin.mbtx
```

默认使用回环地址。`--e2e` 使用临时 HTTPS 证书及随机访问码。需要在可信局域网测试时显式指定 `--bind=0.0.0.0`。使用 `--loopback-only` 可将监听限制在本机。`CHROME_SIMULCAST_OK` 记录屏幕共享前后同一订阅从 1080p 切到 360p 再恢复的实际画面尺寸、轨道别名、首帧是否为关键帧、解码错误和最长绘制间隔。

### 3.6 弱网下的音视频

发布端和订阅端在 **Video Quality** 选择相同档位。补帧需要 SFrame 和 WebTransport。通过 WSS 或未启用媒体加密时，摄像头使用普通恢复机制。

| Video Quality | 仅开发链接可用 | 适用场景 |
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

## 4. 传输和凭据边界

虚拟机上由 Nginx 终止 HTTPS，SFU 浏览器端口绑定到 `127.0.0.1:8443`，浏览器路由仅限 `/ws` 和 `/certificate.sha256`。禁止将 `--admin-http` 用作通用上游。WebTransport 使用独立证书，摘要从同一个可信来源获取。签票服务、来源白名单、受众、Nginx 主机名和 CSP 需要匹配。直接对外监听 WSS 必须配置 TLS 和明确的 HTTPS 来源策略。

SFU 用 `--auth-issuer` 和 `--auth-audience` 固定签发者与受众。手动签票时对应 `--issuer` 和 `--audience`，默认值为 `lunacast` 和 `lunacast-moq`。同时提供 `nbf` 和 `exp`，时间窗口最长 43,200 秒。HS256 密钥至少使用 32 字节随机数据。推荐每个部署独立使用一对 Ed25519 密钥。

## 5. 生产部署

按照 [systemd 安装、安全邀请与恢复手册](../deploy/meeting/README.zh-CN.md) 操作。生产签票入口只允许同源 HTTPS JSON POST 提交 `room`、`uid` 和 `accessCode`。速率、角色、命名空间、加密策略和有效期由签票服务决定。会议链接不接收凭据。组织者通过 SSH 管理成员。

| 配置 | 模板示例 | 范围 |
| --- | --- | --- |
| JWT | 600 秒，下行媒体上限 4 Mbit/s | 单房单成员，重新验证后续签 |
| 入口 | 12 Mbit/s，可突发 1 秒 | 每连接的 QUIC 和 QMUX 应用层字节数 |
| 发布 | 每秒 120 个对象 | 每轨道 |
| 准入 | 32 房，每房 32 个连接，最多 256 个客户端 | 单 worker，包含旁听者。资源有限的虚拟机应调低。 |
| 撤销 | 预先初始化 `--revocation-file`，含校验和，上限 64 MiB | 持久存储并监控增长 |

### 其他部署与集成

- 使用 Docker 时请构建当前源码，为 UID 10001 挂载必要的凭据和私有持久状态，通过经核对的网络路径开放 UDP 4433。容器镜像提供 SFU，可信门户需单独部署。
- [可选编排模板](../deploy/README.md) 需要预先准备持久状态和密钥。应部署测试过的相同构建，旧镜像可能无法识别新的安全参数。
- 远程 Redis 使用 `rediss://`，etcd 使用 HTTPS。配置远端目录的 SFU 在放行客户端前读取目录。扫描不完整或目录故障会暂停该 worker 的新授权。集群异步传播，本机踢人成功不能证明所有远端均已断开。保密会议使用集群前必须逐节点确认。
- 不需要 Webhook 和智能体时保持关闭。启用时使用 HTTPS 及至少 32 字节独立高熵签名密钥，接收方校验签名并去重。访问控制依赖持久化的成员和撤销记录。
- 录制器、AI 智能体或 RTMP 来源需要单独授权，明确密钥分发和留存策略。由旧秘密派生的棘轮无法排除曾持有旧秘密的成员。

### 两台 SFU 接入同一场会议

在小型私有集群中，可在两个节点同时启用 `--gossip-room-catalog=true`。每台 SFU 根据本机发布和对端公告的可见轨道合成本机 MSF 目录。媒体流按订阅需求通过 mTLS QUIC 传输。一侧发布者离开时，另一侧的轨道仍会保留。

保留各节点的鉴权、来源、撤销文件和接入限额。用下列参数替换原单机目录配置。示例地址属于已加密的专用网络。第二台机器的节点 ID 设为 `2`，交换两端地址，并信任第一台机器的 Mesh CA。

```sh
--role=standalone --workers=1 --server-mode=sfu --node-id=1 \
--auto-room-catalog=true --gossip-room-catalog=true --cluster=gossip \
--gossip-listen=10.20.0.1:7946 --cluster-endpoints=10.20.0.2:7946 \
--mesh-listen=10.20.0.1:4434 --mesh-advertise=10.20.0.1:4434 \
--trusted-cert-files=/etc/lunacast/peer-mesh-ca.der
```

两端使用相同的集群密钥和各自独立的节点证书种子。仅对同伴节点开放 UDP 7946 和 4434。使用状态防火墙时，还需允许已建立连接的回包从对端 UDP 4434 返回发起端的临时端口。Gossip 对元数据做身份验证，内容仍需由加密内网保护。两个门户共用一套邀请数据库，按各自的 HTTPS 来源和受众签票。签名私钥仅保留在签票服务上，管理 HTTP 继续绑定回环地址。

此选项默认关闭，每个节点限一个 worker。每位发布者的快照最多包含 64 个可见轨道名，且不超过 5,992 字节。快照每秒刷新一次，连续五秒未刷新就过期。隐藏发布者、录制器和管理用的密钥控制轨道不参与同步。如需录制，须单独安排录制提示。

请用临时加密房间测试，两端各接入一名发言者。确认音视频双向可达。通话期间，两台机器的 `lunacast_cascade_active_pulls` 都应大于零，且 `lunacast_cascade_bytes_total` 持续增长。尚未完成连接的拉流请求也可能计入活跃数。还应确认离会者的轨道消失、关闭会议后两侧都断开。仅本机踢人成功不能证明远端已断开。

### 本地回归测试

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

最后一条命令等待两个客户端的实际续签定时器触发。短测试直接调用同一回调。两种测试都无需公网站点。

---

## 6. 监控指标与常见问题排查

### Prometheus 通过独立只读凭据访问 `http://127.0.0.1:8080/metrics`

| 指标名 | 正常预期 |
| :--- | :--- |
| `lunacast_active_peers` | 当前外部在线连接数（已剔除内部虚拟 Peer；全员退房后归 `0`） |
| `lunacast_active_tracks` | 当前活跃媒体轨数（空房约 3 秒后自动回收归 `0`） |
| `lunacast_cache_bytes_used` | 按 Worker 观察缓存用量和 `lunacast_cache_cap_bytes` 上限。`--node-cache-mib` 按 Worker 分摊节点总预算 |
| `lunacast_subscribe_setup_duration_ms` | 每个获确认的下游订阅各记录一次，包含等待上游的时间。取消、超时不计 |
| `lunacast_upstream_setup_duration_ms` | 命名空间拉流及 L2、L3 级联成功建立的时间。多个订阅共享同一上游时只记一次 |
| `lunacast_node_draining` | 正常运行时为 `0`，优雅排空期间为 `1` |
| `lunacast_cascade_active_pulls` | 跨 Worker / 跨节点活跃级联拉流数 |
| `lunacast_route_leases` | 按 `origin` 和 `cascade` 查看最后确认的租约状态。正常续租时 `expired` 为 0 |
| `lunacast_route_write_failures_total` | 写入或撤销失败累计次数。持续增长时检查目录服务连接和写入延迟 |
| `lunacast_sfu_tick_duration_ms` | 每个 Worker 的 SFU 控制循环耗时直方图，单位为毫秒 |
| `lunacast_sfu_tick_overruns_total` | 控制循环超过 100 毫秒的累计次数。持续增长时检查 CPU 和房间订阅数 |

### 常见问题排查

- **签票返回 403**。核对 HTTPS 来源、邀请码、UID 和房间。用 `sudo lunacast-meeting status ROOM` 查询关闭或撤销状态。密钥遗失时新建房间。
- **503 或就绪检查失败**。核对私有数据库、撤销日志、签名程序自检、目录健康及权限。切勿重置状态或关闭鉴权来恢复服务。
- **踢人待确认**。恢复服务后执行 `sudo lunacast-meeting sync`。确认前旧票可能仍然有效，应暂停分享敏感内容。
- **摄像头或麦克风不可用**。检查发言者角色、浏览器权限和证书信任。移动端必要时点击音频控件恢复播放。
- **WebTransport 回退**。检查 UDP 4433、精确来源和同源证书摘要接口。允许 WebSocket 升级的网络仍可通过 HTTPS 使用 WSS。
- **断网后重新入会**。页面会等待音视频轨道的发布确认。同名轨道被占用时会提示并有限重试。确认同一账号的其他页面已经退出。旧连接仍有响应时，服务端会保留原发布者。若重试用尽，关闭旧页面，等旧连接回收后再加入。授权或配额错误需要检查凭证和房间限制。
- **本地开发**。局域网需要 HTTPS 和开发访问码。重复使用已占用 UID 可能返回 409，各设备使用不同 UID。
