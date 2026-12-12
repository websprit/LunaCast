# LunaCast 性能特性与基准测试报告

[English](./performance.md) | 简体中文

本文档汇总 LunaCast 在微基准测试、单核加密 UDP 传输、多进程 Kubernetes 集群以及真实浏览器多方视频会议压测下的实测性能数据，并说明关键性能优化架构与生产调优建议。

---

## 1. 核心性能指标总览（Apple M4 Pro，`--release`）

| 性能指标 | 实测结果 | 架构门禁 | 数据来源 |
| :--- | :--- | :--- | :--- |
| 1 推 100（4 KiB LOC）扇出延迟<br><sub>LOC 为 MOQT 媒体封装格式；55.8 Gbps 指 100 路只读内存切片的等效逻辑扇出吞吐，非物理网卡带宽</sub> | **P50 `52.3 us` / P99 `116.6 us`**（`55.8 Gbps` 逻辑切片扇出） | `< 1 ms` | `bench/phase4_relay_bench` |
| 稳态 Subgroup 转发堆分配<br><sub>Subgroup 为 MOQT 单向媒体流单元；转发过程不触发堆内存分配，避免 GC 停顿与延迟毛刺</sub> | **`0` 次 `moonbit_malloc`** | `0` | `bench/phase4_relay_bench` |
| 单连接常驻内存<br><sub>三档分别为：纯 Relay 路由层（L4）/ 含 MOQT+H3 协议状态机（Sans-I/O）/ 含完整 QUIC+TLS 真实网络栈</sub> | **`5.87 KiB`**（L4）/ **`16.32 KiB`**（Sans-I/O）/ **`59.84 KiB`**（真实 UDP QUIC） | `< 64 KiB` | `bench/phase4_relay_bench` |
| 单核加密 UDP 回环吞吐<br><sub>358.2 Mbps 为单核完整 UDP+QUIC+WebTransport 加密回环实测；1.12 Gbps 为纯 ChaCha20 加密算法微基准</sub> | **中位数 `358.2 Mbps` / 峰值 `392.0 Mbps`**（`ChaCha20-Poly1305` `1.12 Gbps`） | `>= 350 Mbps` | `bench/phase2_udp_bench` |
| 零宿主导入 `wasm-gc` SDK 体积<br><sub>不依赖任何外部 JS 运行时或打包器，浏览器通过原生 WebAssembly API 即可直接实例化</sub> | **`282,811 B`（约 276 KiB）**（`web/lunacast_wasm.wasm`） | 零宿主导入 | `scripts/build_web_wasm.sh` |
| 4-Worker K8s Pod 总内存（空载 / 6 人满载 + 1080p 屏）<br><sub>1 个 Supervisor + 4 个 Worker 共 5 个进程的操作系统常驻内存（RSS）总和</sub> | **空载 `33.0 MiB` / 满载 `42.1 MiB`**（Supervisor + 4 Workers 共 5 进程） | 有界收敛 | K8s 实测 |
| 浏览器主线程开销（6 人满载 + 1080p 屏）<br><sub>常驻单个 AudioWorklet 环形缓冲播音（非无音频），不再每帧新建临时节点；长任务按 W3C >50 ms 卡顿标准统计</sub> | **临时音频节点创建 `0/s`**、**主线程长任务（>50 ms）`0` 次**、**堆增长 `2.0–2.9 MB`** | 60 Hz 流畅 UI | Headless Chrome Profiler |
| 开发门户 `/api/token` HS256 签发延迟<br><sub>在 Python 进程内直接用 HMAC-SHA256 签名，替代每次请求 fork 外部 CLI 子进程</sub> | **`~1.0 ms/req`**（进程内签发，较 fork 子进程 `~8.0 ms/req` 提速 ~8×） | `< 2 ms/req` | `examples/meeting_dev_server.py` |

---

## 2. 微基准与传输层表现

### 2.1 传输与加密吞吐
- **TLS 1.3 加密套件优先策略**：默认优先协商 `ChaCha20-Poly1305`（`bench/phase1_probe` 双工 `1.12 Gbps`、全栈 QUIC/TLS `671 Mbps`），在缺乏硬件 AES-NI 指令集的 ARM/虚拟化节点上同样保持高吞吐与稳定延迟。
- **单核加密 UDP 下行**：运行 `scripts/bench_phase2_udp.sh` 实测单 Worker 核端到端加密 UDP 回环**中位数 `358.2 Mbps`、峰值 `392.0 Mbps`**。

### 2.2 Relay 扇出与确定性内存封顶
- **零堆分配转发热路径与发送端单份 `Bytes` 共享**：Subgroup 转发全程采用 `#valtype` 栈值描述符（`FastObjectRef`）、`SlotMap` $O(1)$ 密集数组直访与只读 `BytesView` 切片透传（`RelayEngine` 内部稳态转发 **`0` 次 `moonbit_malloc`**，进程内 1 推 100 扇出延迟 **P50 `52.3 us` / P99 `116.6 us`**）。在真实 QUIC/WS 发送路径上，`RelayEngine`、`TrackCache` 与全部 $N$ 个订阅端 `moonquic` 流发送队列**共享同一份不可变 `Bytes` 载荷引用**（消除 $1 \to N$ 重复大载荷拷贝与每连接 4 KiB 拼接缓冲），并在 JWT 限速停泵期间主动丢弃超龄非参考视频帧与落后 GOP。
- **三层内存硬上限**：
  - 单连接 `PeerPacer` 发送队列硬上限：**`128 KiB`**（拥塞时按优先级丢弃非关键帧，音频轨独立保活不参与视频丢弃）。
  - 单连接 WS `QMUX-v1` 在途写水位硬上限：**`64 KiB`**，配备独立有界 TX 写协程与真实写完成背压反馈。
  - 单 Worker `TrackCache` 硬上限：**`64 MiB`**，$O(1)$ LRU + TTL 淘汰；音频轨自动使用 `CachePolicy::Disabled`，零缓存占用。

---

## 3. 多进程 K8s + 6 实例真实 Chrome 视频会议满载压测

测试环境：Linux Kubernetes 部署的 **4-Worker Pod**（`--role=standalone --workers=4 --dispatch=pure --high-throughput --ws-listen=0.0.0.0:18443` 开启原生 TLS），同时拉起 **6 个真实 Headless Chrome 实例**（4 路 WebTransport + 2 路 WSS `QMUX-v1`）并发发布摄像头 Simulcast + Opus 48 kHz 音频 + `1080p` 屏幕共享，并叠加高频退房重进（churn）与 Worker 强杀自愈测试：

| 压测场景 / 观测项 | 实测结果 |
| :--- | :--- |
| 6 人串行依次加入 4-Worker 房间总耗时（含跨核 L2 级联） | **总计 `1,464 – 1,561 ms`**（**单人均值 `~245 – 260 ms`**，含 Wasm 冷启动 + 签票 + 握手 + 推流就绪） |
| 6 人音视频 + 1080p 屏幕共享满载持续 6 秒 | **6/6 全部存活（100%）**、`0` 断连、`0` 协议错误 |
| 高频退房重进（`u3` WT + `u6` WS 连续 2 轮 churn）<br><sub>模拟真实会议中用户频繁断网重连或进退房（WT = WebTransport，WS = WebSocket 降级通道）</sub> | **`100%` 稳定存活**，全部 5 个远端参会者无丢失 |
| K8s Pod 空载 RSS（Supervisor + 4 Workers） | Supervisor `6.1 MB`、Worker-0 `7.0 MB`、Worker 1–3 各 `6.6 MB`（**合计 ~33 MB**） |
| K8s Pod 6 人满载 + 1080p 屏 RSS | Supervisor `6.1 MB`、Worker-0 `12.5 MB`、Worker 1–3 各 `7.7–7.9 MB`（**合计 ~42 MB**） |
| 全员退房 4.2 秒后资源回收<br><sub>活跃连接、媒体轨、跨 Worker 级联拉流与轨道缓存均归零，验证无内存与句柄泄漏</sub> | `active_peers = 0`、`active_tracks = 0`、`cascade_active_pulls = 0`、`cache_bytes_used = 0` |
| 浏览器音频节点创建率（`u1` WT / `u5` WS）<br><sub>音频通过常驻 AudioWorkletNode 持续播放，不再每 20 ms 音频帧新建/销毁临时节点（优化前约 28.5 个/秒）</sub> | **`0` 个 `AudioBufferSourceNode`/s**（常驻 `AudioWorkletNode` 环形缓冲） |
| 浏览器主线程长任务（> 50 ms）<br><sub>W3C Long Tasks 指标：单次阻塞主线程超 50 ms 会导致页面掉帧卡顿，0 次代表交互全程跟手</sub> | **`0` 次**（`longTaskMaxMs = 0`） |
| 浏览器 JS 堆内存增量（满载 7.5 秒） | **`+2.02 MB` 至 `+2.94 MB`** |
| Worker 进程崩溃自愈（`kill -9 worker-2`）<br><sub>强杀单个媒体 Worker 后由监管进程自动重启补位，其余 Worker 上的在线会议流不受影响</sub> | Supervisor **`< 1.5s`** 自动拉起新 Worker，存活 WT/WS 会话不中断 |

---

## 4. 核心性能优化架构

### 4.1 服务端与 SFU 热路径
1. **无共享多进程 CID 单端口分流（`--dispatch=ebpf` vs `--dispatch=pure`）**：UDP 报文依据 8 字节 `SplitMix64` 两级 Connection ID 直接路由至归属 Worker：
   - **`--dispatch=ebpf`（Linux `CAP_BPF` 内核零跳模式）**：通过 `bpf()` 系统调用内联加载 414 条无环 DAG `BPF_PROG_TYPE_SK_REUSEPORT` 程序（零 `-lbpf` 动态库依赖），经认证抽象 Unix 套接字（`SCM_RIGHTS`）注册各 Worker 的 `SO_REUSEPORT` 套接字，彻底消除用户态路由器跳数与 HMAC 信封开销，出入站吞吐随多核线性扩展。
   - **`--dispatch=pure`（跨平台非特权默认模式）**：经用户态 `PureCidRouter` 转发（内置 4,096 槽 8 路组相联 15 秒单调 TTL 握手亲和表、活跃槽零覆盖保护与 C 层零分配 IPv4/IPv6 `sockaddr` 哈希）；`pure` 模式下整机 UDP 入站总吞吐受限于单核路由器线程上限。
2. **跨核级联与 WS 扇出即时唤醒**：L2 Loopback TCP（`32 B` 帧头）、L3 Raw QUIC mTLS 级联与 WS `QMUX-v1` 写入扇出后立即触发 `kick_quic_tx`，消除依赖 10 ms 定时轮询带来的 0–10 ms 转发抖动。
3. **SFU $O(1)$ 索引优化**：
   - 音频热路径通过 `audio_speaker_tid_cache` $O(1)$ 定位发言人，避免每包线性遍历房间成员。
   - 命名空间轨查询采用 `ns_tracks` $O(1)$ 索引替代全量轨表扫描。
   - 主讲人提权通过 `linked_videos` 覆盖多路 Simulcast 档位。
4. **WebSocket `QMUX-v1` 背压解耦**：每条 WS 连接独立运行 `64 KiB` 有界 TX 协程并采用单次分配组帧（`encode_qmux_stream_parts`），仅在底层真实写完后回调 `on_peer_stream_acked` 并基于 EWMA 估算带宽输入 SFU BWE。
5. **QUIC 流延迟释放保护**：双向/单向流关闭后延迟 2 秒（且等待发送缓冲排空，上限 64 条 FIFO 兜底）再执行 `sess.release(sid)`，避免高频进退房期间网络在途的迟到 `MAX_STREAM_DATA`/`STOP_SENDING` 帧触发 `STREAM_STATE_ERROR`。

### 4.2 浏览器与 Wasm-GC 客户端
1. **控制面与数据面分离（零拷贝 Wasm 路径）**：
   - **发送端（TX）**：仅约 20 字节的 MOQT Subgroup / LOC 头由 `lunacast_wasm.wasm` 编码；H.264/H.265/Opus 媒体载荷直接从 JS `Uint8Array` 写入 WebTransport / WS，并按 `sendOrder` 赋予优先级（音频 > 关键帧 > 普通帧）。
   - **接收端（RX）**：已确认媒体轨的 Subgroup 流在 JS 侧通过 `.subarray()` 零拷贝剥离载荷，仅将约 16 字节 LOC 属性头传入 Wasm 驱动 `SlewClock`。
2. **常驻 `AudioWorkletNode` 环形抖动缓冲**：以单实例 `AudioWorklet`（`web/audio_ring_worklet.js`）替代每帧新建 `AudioBufferSourceNode`（优化前约 `28.5/s`），消除 GC 抖动与音频卡顿。
3. **UI 与采集开销控制**：
   - 统计面板 DOM 刷新节流至 `250 ms`。
   - 桌面端摄像头（`rotation === 0 && !flip`）保持 `VideoFrame` 零拷贝直送 `VideoEncoder`；仅在移动端竖屏旋转帧时复用单个 `OffscreenCanvas` 烘焙正向像素。

---

## 5. 生产调优与容量规划建议

1. **Kubernetes 严禁配置 `limits.cpu`**：只设置 `requests.cpu`。Linux CFS 配额节流会造成周期性毫秒级停顿，直接放大 QUIC 发包抖动与丢包。
2. **Linux / Kubernetes 启用 `hostNetwork: true`**：绕过 `iptables` / `IPVS` conntrack 连接跟踪瓶颈与 NAT 转发损耗。
3. **内核 UDP 缓冲区调优**：高并发部署前应用 [`deploy/systemd/99-lunacast-udp.conf`](../deploy/systemd/99-lunacast-udp.conf)（将 `rmem_max` / `wmem_max` 调至 16 MiB）。
4. **Worker 数量与分流模式配置**：将 `--workers` 设为独占物理 CPU 核数（如 `4` 或 `8`）并开启 `--high-throughput`。在具备 `CAP_BPF` / `CAP_NET_ADMIN` 的 Linux 生产主机上推荐使用 `--dispatch=ebpf --ebpf-fallback=true`，启用内核 `SO_ATTACH_REUSEPORT_EBPF` 零转发直通各 Worker 套接字，并在非特权或非 Linux 环境自动平滑回退 `--dispatch=pure`。
5. **管理面与对外 WSS 物理隔离**：将 `--admin-http` 严格绑定 `127.0.0.1:8080`，对外浏览器降级流量走 `--ws-listen=0.0.0.0:8443` 配合 `--tls-cert-file` / `--tls-key-file`。

---

## 6. 弱网与规模测试

### 6.1 送达率与延迟

`scripts/bench_netem_matrix.sh` 为每组测试启动独立的单 Worker Relay，弱网组额外启动 UDP 代理。客户端最多并行建立 8 个订阅，收到全部发布与订阅确认后开始计时。每 20 毫秒发送一个独立关键帧，2 Mbps 和 10 Mbps 分别对应 5,000 和 25,000 字节净载荷，不含协议与 SFrame 开销。默认发送 20 帧，最后一帧后最多再收 8 秒。此前采用更小固定载荷的结果无法直接比较。

SFrame 压测中，发布端从口令派生密钥，订阅端复用公开测试房间预先计算的初始密钥。每个订阅端独立验证每帧并维护防重放窗口。此优化减少发流前的准备时间，不改变生产 SDK 的密钥派生。

设置 `NETEM_FRAMES`（1 至 1,000）可延长测试。压测发布端限制未确认单向流的序号跨度，达到 24 时继续处理 QUIC 收发，等最早的流得到确认后再开流。默认 20 帧不会触发该限制。`publish_ms` 包含发流节奏控制及等待时间，`blocked_ms` 只记录等待开流的时间，`offered_mbps` 为向客户端写入的净荷比特数除以发流耗时。目标码率、实际写入速率与接收端吞吐量应分开解读。端到端计时从单帧交给发布客户端时开始。

每组结束时采集一次 `/metrics`。`objects_in` 和 `objects_fanned_out` 记录入站和首片进入调度器的次数，接收端确认的完整对象才计入送达率。`pacer_drops_by_reason` 分列 `budget`、`ttl` 和 `stale_group`，同一帧可能贡献多个分片计数。`metrics_status` 区分 `ok`、`partial` 和 `unavailable`，缺失值用 `null` 表示。设置 `REQUIRE_FULL_DELIVERY=1` 后，任一组未完整送达都会返回非零退出码，并保留指定的 JSON 报告。

下表为 macOS arm64 上 `SWEEP=1` 的一次回环采样（种子 `20261209`）。每组一推十订，2 Mbps，关闭 SFrame，不增加抖动或乱序。表格中每格为 **送达率 / 已送达对象的端到端 P99**，每组预期 200 次交付。RTT 是代理对每条客户端连接施加的往返延迟。

| 双向独立丢包率 | RTT 10 ms | RTT 50 ms | RTT 100 ms | RTT 200 ms |
| --- | ---: | ---: | ---: | ---: |
| 0% | 100% / 26 ms | 100% / 71 ms | 100% / 211 ms | 100% / 802 ms |
| 1% | 100% / 56 ms | 100% / 284 ms | 100% / 1011 ms | 100% / 1998 ms |
| 3% | 100% / 54 ms | 100% / 268 ms | 100% / 1406 ms | 35% / 1201 ms |
| 5% | 100% / 78 ms | 100% / 817 ms | 100% / 1887 ms | 26% / 1293 ms |

只统计每位订阅者收到的唯一对象，开启 SFrame 时还需通过认证。Pacer 计数包括分块丢弃，同一对象可能贡献多次。低送达率会使延迟分位数偏向幸存样本。种子固定了随机数序列，系统调度和 QUIC 重传仍会改变结果。这些短时样本不能当作持续吞吐上限。

### 6.2 规模与恢复

- Relay 进程内测试在 100、500 和 1,000 个订阅者下各跑 3 次，每次发送 3,000 个 4 KiB 对象。三次 P99 的中位数分别为 **0.130、0.824、2.935 毫秒**，共 1,440 万次交付。该测量不含网络与加密。
- SFU 微基准按 6、16、32、64 人全互订，每人一个摄像头。每次测量包含需求收集、分配和切层调度，排除连接、网络、主讲人计算及等待关键帧的时间。线上可用 `lunacast_sfu_tick_duration_ms` 和 `lunacast_sfu_tick_overruns_total` 检查 100 毫秒调度预算。
- 1、2、4、8 个 Worker 各跑一次本机 QUIC 测试，一推十六订，开启 SFrame，四组均完成 320/320 次交付。真实 Redis 测试在同一进程内通过独立的 Worker 和回环 QUIC/mTLS 依次验证 2、3、5 节点、257 条路由、跨租期晚加入与空库重启后的新旧订阅。这些测试验证功能，跨机容量仍需单独测量。

### 6.3 本地 Kubernetes 验证

安装 OrbStack Kubernetes、Docker、kubectl、Helm、Prometheus Operator CRD、MoonBit、Python 3、OpenSSL 和 Google Chrome 后运行 `./scripts/verify_local_k8s.sh`。设置 `IMQUIC_EXAMPLES_DIR` 指向编译好的 imquic 示例目录，可加入独立客户端。脚本将 Docker 与 Kubernetes 上下文固定为 `orbstack`，构建 `validation` 镜像，将日志和 JSON 保存到 `RESULTS_DIR`（默认临时目录），退出时删除测试命名空间。

- Linux Pod 内覆盖双目标编译与测试、SDK、CLI、录制、RTMP、故障模拟和基准。多个独立 Pod 验证 Redis、etcd、Gossip、mTLS 转发及 Worker 重启。重启后通过重新订阅验证恢复。eBPF 测试用 UID 0 并授予 `BPF` 和 `NET_ADMIN` 能力，关闭自动回退。
- 两种 Helm 工作负载均通过 Kubernetes API 做服务端试运行。实际启动测试时移除宿主网络和宿主端口，改由容器内探针访问回环地址。Promtool 检查两套告警规则，并用合成时序验证触发行为。
- Mac 上的无头 Chrome 连接 Pod，六个页面分别使用合成音视频源。验证范围包括音视频解码、Simulcast 发布、屏幕共享、SFrame、密钥轮换、原生 WSS、WebTransport、TLS 热加载和排空。
- 每个订阅端在发出 SUBSCRIBE 前最多重试一次握手。JSON 分别记录 `setup_retries`、`closed_early`、`auth_errors` 和 `delivery_pct`。测试组执行失败、零送达或鉴权错误会导致脚本失败。压测正常结束时仍可能有部分对象未送达。AI 示例报告实测打断耗时，20 毫秒目标受调度与网络延迟影响。

优化前，单台 OrbStack arm64 节点上，36 组矩阵中 20 组完整送达，16 组扫描中 12 组完整送达。各组均完成建连，鉴权错误为零，矩阵中有两个订阅提前断开。100 个订阅、10 Mbps 时，单独复测未注入弱网的 SFrame 组，送达率为 86.55%。丢包 5%、RTT 60 毫秒、乱序 2% 时，未加密组的送达率为 8.2%。AI 打断往返耗时在 Pod 内为 21.64 毫秒，在 macOS 上为 19.60 毫秒。短时采样期间开发机还有其他负载，无法据此确定容量上限。

调整分片调度后，同一开发机的本地 K8s 复测中，36 组矩阵和 16 组扫描均完整送达。100 个订阅、目标 10 Mbps、丢包 5%、RTT 60 毫秒、乱序 2% 的明文组收到 2,000/2,000 个对象，端到端 P99 为 6.70 秒。在相同弱网条件下，单订阅连续发送 500 帧时，明文组收到 500 帧，SFrame 组在接收窗口内收到 474 帧，实际写入速率分别为 0.70 和 0.71 Mbps。六组长测中五组完整送达。SFrame 组按同一参数复测收到 500/500 帧，实际写入速率为 0.70 Mbps，端到端 P99 为 10.10 秒。

---

## 7. 复现全部基准测试

```bash
# 1. 单核加密 UDP 回环吞吐基准
./scripts/bench_phase2_udp.sh

# 2. Relay 1 推 100 扇出延迟、0 堆分配校验与单连接内存基准
./scripts/bench_phase4_relay.sh

# 3. 多进程集群级联与端口迁移基准
./scripts/bench_phase5_cluster.sh

# 4. 无头 Chrome WebTransport + WSS 会议 E2E 验证
./examples/04_browser_meeting_demo.sh --e2e

# 5. 构建并查看 Wasm-GC SDK 体积
./scripts/build_web_wasm.sh

# 6. 快速冒烟、36 组完整矩阵、16 组独立丢包和延迟扫描
QUICK=1 ./scripts/bench_netem_matrix.sh
OUT_JSON=netem.json ./scripts/bench_netem_matrix.sh
SWEEP=1 OUT_JSON=sweep.json ./scripts/bench_netem_matrix.sh
PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=cell.json ./scripts/bench_netem_matrix.sh
NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=long.json ./scripts/bench_netem_matrix.sh

# 7. 进程内扇出、SFU 调度和多进程连通性
moon build --release --target native bench/phase4_relay_bench
for trial in 1 2 3; do
  for n in 100 500 1000; do
    _build/native/release/build/bench/phase4_relay_bench/phase4_relay_bench.exe latency "$n"
  done
done
moon bench --target native server/sfu_schedule_wbtest.mbt
./scripts/bench_worker_scale.sh

# 8. 需本机安装 redis-server。可加 LUNACAST_REDIS_SOAK=30m、1h、6h 或 24h
LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
```
