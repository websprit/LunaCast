# LunaCast 性能与基准测试

[English](./performance.md) | 简体中文

按订阅端交付情况查原生矩阵，实际播放查 Chrome 通话。两套测试的客户端、载荷及通过条件不同。CI 单独测量进程内转发和内存。

<a id="quic-engines"></a>

## Kubernetes 与 Chrome 实测

| 场景 | 实测结果 | 依据 |
| --- | --- | --- |
| Chrome 摄像头上行，20% 丢包 | 12/12 场均通过播放检查，双向绘制 P99 均低于 350 毫秒。绘制 P99 中位数为 357.45 → 345.15 毫秒，PSNR 为 49.78 → 49.37 dB。 | [开流恢复](./benchmarks/stream-open-20261214.zh-CN.md) |
| Chrome 自适应关键帧，20% 丢包 | 三对五分钟复测全部通过播放检查。提前恢复从 18.4% 升至 25.3%，绘制 P99 中位数从 357.6 升至 359.9 毫秒。另有五对十分钟长测出现同步发布停顿，两组各仅 1 场通过。 | [关键帧校验、重传与回执](./benchmarks/adaptive-idr-20261213.zh-CN.md) |
| Chrome 参考帧恢复，20% 丢包，五对十分钟通话 | 五对最长绘制间隔均缩短，最坏值从 824.2 降至 721.0 毫秒。绘制 P99 中位数从 357.3 升至 358.4 毫秒，关键帧数量增加 4.0%。 | [自适应参考帧恢复](./benchmarks/adaptive-reference-20261213.zh-CN.md) |
| Chrome 上行，20% 丢包，十组配对通话，每轮十分钟 | 最长发布间隔从 800.6 降至 141.6 毫秒，至少 320 毫秒的发布停顿从 6 次减至 0 次。绘制 P99 中位数从 359.0 变为 359.5 毫秒。 | [上行发送停顿](./benchmarks/uplink-20261213.zh-CN.md) |
| Chrome，20% 丢包，十组配对通话，每轮十分钟 | 按需滑动校验配合低码率长 GOP，匹配率中位数从 97.36% 提升至 97.72%，绘制 P99 中位数从 356.85 升至 357.55 毫秒。候选组没有一轮两个方向都低于 350 毫秒。 | [P0 和 P1 试验](./benchmarks/p99-recovery-20261213.zh-CN.md) |
| Chrome，20% 丢包，四种模式各三次十分钟通话 | 12 轮全部通过。从固定时机的选择性 FETCH 切换到自适应 FETCH、滑动 FEC 和新版 BBR 后，绘制 P99 中位数从 359.4 变为 360.7 毫秒。最坏间隔从 997.6 降至 772.5 毫秒，三个种子中有两个的间隔变长。 | [滑动窗口恢复](./benchmarks/sliding-recovery-20261213.zh-CN.md) |
| MoonQUIC `f9c8184`，10 和 100 个订阅端 | 最终版本收齐 140,000 个对象。20% 丢包、10 个订阅端时，计划 P99 中位数从 616 降至 606 毫秒，最慢订阅端的 P99 中位数从 645.5 增至 675.5 毫秒。 | [原生对照](./benchmarks/sliding-recovery-20261213.zh-CN.md) |
| 四引擎，BBR、SFrame、10 个订阅端 | 丢包 5%、10%、20% 时，MoonQUIC 每档收齐 15,000 帧，写入至接收 P99 的中位数分别为 306、411、579 毫秒。 | [原生矩阵](./benchmarks/media-quic-20261213.zh-CN.md) |
| 完整矩阵和 RTT 扫描 | 完整矩阵 144/144 格、RTT 扫描 64/64 格全部收齐。完整矩阵仍有 24,144 帧在计划发布至少一秒后才收到。 | [原生矩阵](./benchmarks/media-quic-20261213.zh-CN.md) |
| MoonQUIC `7a7e132`，20% 丢包、10 个订阅端 | 接收吞吐中位数为 93.78 Mbps，15,000 帧中有 5 帧在计划发布至少一秒后才收到。 | [原生矩阵](./benchmarks/media-quic-20261213.zh-CN.md) |
| Chrome，20% 丢包，5 组十分钟配对通话 | 原有 FETCH 和完整优化均通过 5/5 轮。绘制 P99 中位数从 359.7 降至 357.1 毫秒，最长画面间隔从 736.1 降至 610.4 毫秒。完整优化的 PSNR 中位数下降 1.50 dB。 | [关键帧恢复](./benchmarks/keyframe-recovery-20261213.zh-CN.md) |
| 早期 Chrome 对照，20% 丢包，每组 10 轮十分钟通话 | 普通自适应通过 10/10 轮，按需补帧通过 9/10 轮。绘制 P99 中位数分别为 359.6、359.3 毫秒，绘制匹配率中位数为 96.87%、97.21%，最长画面间隔为 797.5、1054.3 毫秒。 | [参考帧恢复](./benchmarks/reference-recovery-20261213.zh-CN.md) |
| Chrome，20% 丢包，四帧异或实验 | 另一次配对测试中，异或组 10/10 轮通过，P99 中位数为 347.25 毫秒，最长间隔 943.4 毫秒。与配对的按需补帧组相比，PSNR 中位数降低 3.95 dB。 | [参考帧恢复](./benchmarks/reference-recovery-20261213.zh-CN.md) |
| 2026-12-12 · 无损路径，100 个订阅端，宿主机同时运行 Chrome 和编译任务 | 所有帧均送达。单进程有 7/10 轮在一秒内交付全部帧，六进程有 10/10 轮达标。 | [并发扇出专项](./benchmarks/quic-tail-20261212.zh-CN.md) |

2026-12-13 的对照运行在本地 OrbStack Kubernetes（Linux arm64）。原生四引擎和早期浏览器测试与其他任务共用主机，关键帧和滑动恢复 Chrome 长测与原生压力测试分开运行。随机丢包从握手开始双向注入，RTT 60 毫秒、抖动 8 毫秒、乱序 2%。实验参数、失败判据与时序数据见[媒体恢复手册](./media-recovery.zh-CN.md)。独立的并发扇出专项测于 2026-12-12。

## 转发和内存验证（2026-12-13）

[CI 运行 49037961413](https://github.com/websprit/LunaCast/actions/runs/49037961413) 验证了 LunaCast `0d64133`。Phase 4 在进程内运行一轮，将 3,000 个 4 KiB 对象扇出给 100 个订阅端。纯中继和 Sans-I/O 内存测试分别使用 1,000 个连接。Phase 5 测量 100 个在线 QUIC 订阅。

| 运行环境 | 扇出 P50 / P99（µs） | 纯中继 KiB/端 | Sans-I/O KiB/连接 | 空闲 / 活跃 RSS（KiB） | 在线 QUIC KiB/连接 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ubuntu | 99.804 / 340.420 | 6.02 | 16.89 | 13,500 / 19,480 | 59.80 |
| macOS 15 | 68.208 / 210.666 | 5.97 | 16.26 | 5,280 / 11,136 | 58.56 |

Phase 5 用服务端活跃与空闲 RSS 的差值除以订阅端数。Linux 端点在启动时探测 EVP，加载加密库的一次性开销计入空闲 RSS。两组均通过 64 KiB 门限。独立的故障测试使用一个监督进程和四个 Worker。强制终止一个 Worker 后，仍有 6/8 个订阅端保持连接。两组均收到 198 个对象并完成 18 次端口迁移。

本地 OrbStack Kubernetes 使用同一修复运行 4 轮 Phase 5，每连接增量依次为 50.88、50.24、50.24 和 50.72 KiB。另一次 20% 丢包下的 Chrome 双向 SFrame 通话（MoonQUIC BBR，种子 `20261210`）在 10 秒采样中通过输出检查。画布绘制和音频入队的最大间隔分别为 559.2 ms 和 198.9 ms。该短测单独统计，未并入 30 秒专项。

## 持续负载与组件基准（2026-12-12）

[原生逐轮数据](./benchmarks/moonquic-reference-20261212.csv) 包含本地 Linux arm64 集群上的 8 轮 L2 长测（`long`）和 75 组 MoonQUIC 测试（`reference`），与四引擎 BBR 矩阵分开统计。

### MoonQUIC 多 worker 持续负载

按仓库 L2 长测配置，1 个发布 worker、5 个下游 worker、100 个订阅端、10 Mbps，开启 SFrame。5% 丢包使用 5 个接收进程，8% 和 10% 使用 10 个接收进程。逐轮检查是否全部收到并在计划发布时间后 1 秒内到达。此拓扑与单 worker 和浏览器通话不同。

| 丢包 | 种子 | 实收 / 应收 | 接收 Mbps | P99 毫秒 | 计划至接收最大毫秒 | ≥1 秒帧数 | UDP 错误 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% | 20261210 | 300,000 / 300,000 | 994.7 | 320 | 592 | 0 | 170 |
| 5% | 20261211 | 300,000 / 300,000 | 993.0 | 321 | 690 | 0 | 1,566 |
| 5% | 20261213 | 300,000 / 300,000 | 994.0 | 319 | 637 | 0 | 273 |
| 5% | 20261230 | 500,000 / 500,000 | 996.6 | 321 | 667 | 0 | 780 |
| 8% | 20261210 | 300,000 / 300,000 | 993.0 | 395 | 982 | 0 | 169 |
| 8% | 20261230 | 300,000 / 300,000 | 992.8 | 366 | 773 | 0 | 152 |
| 10% | 20261210 | 300,000 / 300,000 | 993.8 | 393 | 710 | 0 | 0 |
| 10% | 20261230 | 300,000 / 300,000 | 990.9 | 395 | 732 | 0 | 0 |

8 轮全部达标。60 秒轮次每端发送 3,000 帧，100 秒轮次每端发送 5,000 帧，合计收齐 2,600,000 帧。P99 自实际写入起算，最大值包含发布端积压。UDP 错误覆盖整个 Pod 网络命名空间。

### 节点缓存预算

每个 Worker 的 `RelayEngine` 默认有 64 MiB 的组缓存。四个 Worker 共计 256 MiB，另需为网络缓冲、队列、索引及运行时预留内存。使用 `--workers=4 --node-cache-mib=64` 可把总预算固定为 64 MiB，每个 Worker 得到 16 MiB。环境变量为 `LUNACAST_NODE_CACHE_MIB`，范围为 0 到 1048576。0 表示沿用每个 Worker 的默认值。预算按字节分摊，余数按 Worker 编号由小到大各补一字节。

在一个节点的管理端点上按 `worker_slot` 检查 `lunacast_cache_bytes_used` 和 `lunacast_cache_cap_bytes`。待所有 Worker 的样本齐全后，每个槽位只求和一次。54,000 帧的合成负载用于检查缓存回收，持续时间以单独的墙钟压力测试为准。

### 每个在线订阅端的内存

使用默认的 100 个订阅端运行 `./scripts/bench_phase5_cluster.sh`。脚本在服务就绪后读取空闲 RSS，等一个发布端向全部订阅端交付一个对象后，再读取活跃 RSS。两者之差包含发布端和共享开销，除以 100 后得到每个订阅端的平均增量。CI 要求全部交付成功，且平均增量低于 64 KiB。测量值会随负载和操作系统而变化。

从出现 `RSS_CLIENTS_READY` 到活跃采样完成，负载进程都必须存活。缺少就绪标记、提前退出、负增量或部分送达都会导致检查失败。故障测试单独判定，等组号 10 到达，核对目标进程的角色及槽位，验证 SIGKILL 发送成功并确认进程退出后才恢复发送。8 个订阅端中至少保留 6 个，至少交付 180 个对象并完成 18 次端口迁移。

只订阅的连接在首次接受低编号发布别名前无需分配接收别名表。协议会话收到首条有效入站媒体流时才分配流表，首次丢弃流时才分配丢弃记录，首次遇到请求编号不连续时才分配位图。双向会议可能用到全部四个结构。

### 其他项目基准

MoonQUIC 参考组共 75 格，包括默认快速矩阵 12 格、完整矩阵 36 格、扫描 16 格和单项 11 格。三套矩阵均收齐。5% 丢包单订阅端 BBR 六轮共收到 3,000/3,000 帧，计划至接收延迟均小于 1 秒。设置对象交付超时 500 ms 的场景收到 59/100 帧，该超时不能约束端到端延迟上限。

| 项目 | 实测 |
| --- | --- |
| 加密 UDP 回环 | 32 MiB × 3，吞吐中位数 411.40 Mbps，范围 342.56–492.88 Mbps |
| 进程内中继 | 4 KiB 净载荷，3,000 轮 × 3，100 / 500 / 1,000 端 P99 中位数分别为 205 / 1,720 / 3,998 微秒 |
| 缓存压力 | 合成 54,000 帧，峰值 66,947,136 字节，低于 64 MiB。独立 3 秒连接更替测试结束后缓存占用归零 |
| 每次 SFU 调度 | 6 / 16 / 32 / 64 人，平均耗时依次为 28.57 / 206.00 / 900.37 / 3,850 微秒 |
| SFrame | Release 模式每 100 帧，80 / 1,200 / 25,000 字节分别耗时 0.205 / 1.12 / 20.46 毫秒 |
| 进程扩展 | 跨 Pod 测试使用 1、2、4（eBPF）、8 个进程，各配置及多进程替换后均收齐 320/320 帧。 |
| 限速 | 5,120 字节不限速时耗时 0.052 秒，4,000 bps 且允许 4 KiB 突发时耗时 1.343 秒。延迟检查通过，限速组实测输出顺序有变化 |
| Wasm-GC SDK | 282,402 字节 |

## 如何解读弱网指标

默认情况下，`scripts/bench_netem_matrix.sh` 为每组测试启动独立的单 Worker Relay，弱网组额外启动 UDP 代理。客户端最多并行建立 8 个订阅，收到全部发布与订阅确认后开始计时。每 20 毫秒发送一个独立关键帧，2 Mbps 和 10 Mbps 分别对应 5,000 和 25,000 字节净载荷，不含协议与 SFrame 开销。默认发送 20 帧，最后一帧后最多再收 8 秒。

SFrame 压测中，发布端从口令派生密钥，订阅端复用公开测试房间预先计算的初始密钥。每个订阅端独立验证每帧并维护防重放窗口。此优化减少发流前的准备时间，不改变生产 SDK 的密钥派生。

设置 `NETEM_FRAMES`（1–5,000）可延长测试。`NETEM_CC` 选择原生客户端控制器，默认 NewReno。显式设置该变量时，服务端继承其值，可用 `NETEM_SERVER_CC` 单独覆盖。两个变量都未设置时，服务端使用引擎默认值。JSON 中的 `quic_cc` 记录发布端实际控制器。Chrome 脚本的 `--quic-cc` 仅配置服务端。

设置 `NETEM_SHARDS=5` 后，独立发布进程和五个接收进程在同一主机上共享毫秒级时钟。100 个订阅端按每进程 20 个分配。启用 `NETEM_SPLIT_RELAY=1` 后，一个入口 Worker 和五个订阅 Worker 通过 L2 转发，各自使用独立的弱网代理，种子为 `SEED + slot`。相近的基础种子会复用部分代理种子。每次冷启动均在所有订阅确认后开始计时，计入第一帧和后续恢复过程，`elapsed_ms` 不含握手。

分片模式要求全量送达且禁用超时丢帧。接收端在完成认证和载荷校验后记录时间。JSON 包含最慢订阅端 P99、每 100 帧的统计和计划发送至接收耗时达到 1,000 ms 的样本数。设置 `REQUIRE_SUBSECOND=1` 可让任一超限样本导致失败，`FANOUT_REQUIRE_SUBSECOND=1` 在本地 K8s 验证脚本中启用同一检查。用 `NETEM_REPORT_DIR` 留存逐帧 CSV 和中继指标，复测时请选择新的目录。

默认 `NETEM_WINDOW=auto` 为 NewReno 选择 `span`，为 BBR 选择 `bytes`。可显式指定 `span` 按未确认流序号跨度自适应限流，或用 `bytes` 在写入前检查活跃流、未确认字节和待首次发送字节。1 至 24 指定固定跨度。`NETEM_DELIVERY_MS=0` 不请求额外投递时限，1 至 60,000 让中继丢弃超时对象。该时限仅约束中继排队，不保证端到端时延。

`publish_ms` 含节奏控制和等待，`blocked_ms` 仅计开流等待，`offered_mbps` 是发布端净荷写入速率。以接收端收到对象为终点，`e2e_p99_ms` 从实际交给客户端写入时起算，`scheduled_p99_ms` 从 50 fps 的计划发帧时刻起算，后者包含发布端积压。两者都只统计送达的对象，需同时检查送达率。每次允许写入时，`transport` 采样一次窗口、在途字节、发送节奏和 RTT。`pto_events` 统计探测超时次数，无法由此推断重传包数。

发布端对照 [MsQuic 的发送缓冲设计](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/send_buffer.c) 分开统计写前积压。`pending_before_write_max` 是包含已确认空洞的最大流序号跨度，`active_before_write_max` 只统计有未确认数据的流。`pending_bytes_before_write_max` 包含已发送和待发送的未确认流字节，`queued_bytes_before_write_max` 只统计其中等待首次发送的字节，二者都包含 MOQT 头。`byte_limit_mean` 和 `queue_limit_mean` 为写前水位的平均值，不能直接与峰值比较。实际发送仍受 MoonQUIC 的拥塞控制和节奏约束。

每组结束时采集一次 `/metrics`。`objects_in` 和 `objects_fanned_out` 记录入站和首片进入调度器的次数，接收端确认的完整对象才计入送达率。`pacer_drops_by_reason` 分列 `budget`、`ttl` 和 `stale_group`，同一帧可能贡献多个分片计数。`metrics_status` 区分 `ok`、`partial` 和 `unavailable`，缺失值用 `null` 表示。设置 `REQUIRE_FULL_DELIVERY=1` 后，任一组未完整送达都会返回非零退出码，并保留指定的 JSON 报告。

## 调优与容量评估

- **中继进程。** 在预期并发负载下对比单进程与 L2 级联，同时统计所有进程的 CPU 和 RSS。[架构指南](./architecture.zh-CN.md)介绍 CID 路由、用户态与 eBPF 分发和队列上限。
- **宿主机调度。** 结合最慢订阅端统计检查 CPU 限流、UDP 接收错误和发送队列丢弃。在目标机器上验证 CPU 请求与配额、宿主机网络和 [UDP 缓冲区设置](../deploy/systemd/99-lunacast-udp.conf)。
- **SFU。** 调度基准使用每人一路摄像头、全员互订的房间，计入需求收集、分配和切层决策。用 `lunacast_sfu_tick_duration_ms` 和 `lunacast_sfu_tick_overruns_total` 检查 100 ms 调度预算。
- **浏览器输出。** 同时检查绘制匹配率、画面最大间隔和 P99。参考帧可用于恢复解码而无需绘制。音频计时截止于 PCM 进入播放队列，未覆盖扬声器播放延迟。

<a id="local-k8s"></a>

## 本地 Kubernetes 验证

安装 OrbStack Kubernetes、Docker、kubectl、Helm、Prometheus Operator CRD、MoonBit、Python 3、OpenSSL 和 Google Chrome 后运行 `./scripts/verify_local_k8s.sh`。设置 `IMQUIC_EXAMPLES_DIR` 指向编译好的 imquic 示例目录，可加入独立客户端。脚本将 Docker 与 Kubernetes 上下文固定为 `orbstack`，构建 `validation` 镜像，将日志和 JSON 保存到 `RESULTS_DIR`（默认临时目录），退出时删除测试命名空间。

- Linux Pod 内覆盖双目标编译与测试、SDK、CLI、录制、RTMP、故障模拟和基准。多个独立 Pod 验证 Redis、etcd、Gossip、mTLS 转发及 Worker 重启。重启后通过重新订阅验证恢复。eBPF 测试用 UID 0 并授予 `BPF` 和 `NET_ADMIN` 能力，关闭自动回退。
- 两种 Helm 工作负载均通过 Kubernetes API 做服务端试运行。实际启动测试时移除宿主网络和宿主端口，改由容器内探针访问回环地址。Promtool 检查两套告警规则，并用合成时序验证触发行为。
- Mac 上的无头 Chrome 连接 Pod，六个页面分别使用合成音视频源。验证范围包括音视频解码、Simulcast 发布、屏幕共享、SFrame、密钥轮换、原生 WSS、WebTransport、TLS 热加载和排空。
- 复现短时 Chrome 测试时，将 `NS` 设置为现有的测试命名空间、`IMG` 设置为本地验证镜像标签，然后在宿主机执行以下命令。

```sh
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
  --quic-engine moonquic --quic-cc bbr --profile loss20_rtt60_reord2 \
  --netem-seed 20261210 --sample-seconds 10 --require-output
```

将 `--sample-seconds` 设为 `600` 可连续测试十分钟。另加 `--frame-trace frames.csv` 可按视频时间戳关联两个标签页，输出文件必须尚不存在。时间以采样起点为零，单位为毫秒，保留 1 秒收尾。每次发布调用占一行，缺失阶段留空。`queued` 和 `in_flight` 取自提交前，`admitted` 表示 SDK 接收了该帧。`written_ms` 和 `closed_ms` 记录本地 WebTransport 操作完成时间，不能据此推断对端收包时间。两端完成采样后，即使播放检查失败也会保留 CSV。

加上 `--group-trace groups.csv`，可追踪接收标签页、本地 SFU Pod 和发布标签页之间的关键帧反馈。若同时追踪逐帧数据，请分别指定两个新文件。用 `python3 scripts/summarize_chrome_groups.py groups.csv` 汇总各阶段耗时。记录包含采样前后事件，负值表示采样开始前的时间。跨机器测量需要时钟同步。`request_ok` 只表示浏览器本地处理完成。

在 `--group-trace` 之外加上 `--trace-quic`，可区分 Chrome 首次发送、重复发送和传输层检测到的丢包。脚本在本地解析 Chrome 临时 NetLog，随测试目录删除原始日志。组事件 CSV 只含相对时间、固定发送方标签、事件类型和数值。每条 QUIC 事件跟踪请求的末字节。时钟精度和匹配规则见[控制流专项](./benchmarks/chrome-control-20261213.zh-CN.md)。

<a id="reproduce-benchmarks"></a>

## 单项复测

从仓库根目录执行，并使用新的输出路径。完整 BBR 对照见[四引擎复测命令](./benchmarks/media-quic-20261213.zh-CN.md)。下面的命令还覆盖默认控制器和 L2 测试。浏览器示例在宿主机执行。

```bash
# 1. 单核加密 UDP 回环吞吐基准
./scripts/bench_phase2_udp.sh

# 2. Relay 1 推 100 扇出延迟、缓存压力与内存基准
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
NETEM_CC=bbr NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr.json ./scripts/bench_netem_matrix.sh
for seed in 20261209 20261210 20261211 20261212 20261213 20261214; do
  SEED="$seed" NETEM_CC=bbr NETEM_FRAMES=500 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON="bbr-$seed.json" ./scripts/bench_netem_matrix.sh
done
NETEM_CC=bbr NETEM_FRAMES=1000 SEED=20261211 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr-long.json ./scripts/bench_netem_matrix.sh
NETEM_CC=bbr NETEM_FRAMES=20 SEED=20261209 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr-fanout.json ./scripts/bench_netem_matrix.sh
for seed in 20261210 20261211 20261213; do
  SEED="$seed" NETEM_CC=bbr NETEM_FRAMES=3000 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=1 \
    NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 REQUIRE_SUBSECOND=1 NETEM_REPORT_DIR="long-$seed" \
    OUT_JSON="long-$seed.json" ./scripts/bench_netem_matrix.sh
done
NETEM_CC=bbr NETEM_FRAMES=5000 SEED=20261230 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 REQUIRE_SUBSECOND=1 NETEM_REPORT_DIR=long-20261230 OUT_JSON=long-20261230.json ./scripts/bench_netem_matrix.sh
for loss in 8 10; do
  for seed in 20261210 20261230; do
    label="bbr-sframe-loss$loss-$seed"
    SEED="$seed" NETEM_CC=bbr PROFILE="loss${loss}_rtt60_reord2" NETEM_FRAMES=3000 SUBS=100 MBPS=10 SFRAME=1 \
      NETEM_SHARDS=10 NETEM_SPLIT_RELAY=1 NETEM_RECEIVERS_PER_RELAY=2 REQUIRE_SUBSECOND=1 \
      NETEM_REPORT_DIR="$label" OUT_JSON="$label.json" ./scripts/bench_netem_matrix.sh
  done
done
NETEM_WINDOW=24 NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=fixed.json ./scripts/bench_netem_matrix.sh
NETEM_DELIVERY_MS=500 NETEM_FRAMES=100 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=live.json ./scripts/bench_netem_matrix.sh

# 7. 进程内扇出、SFU 调度和多进程连通性
moon build --release --target native bench/phase4_relay_bench
for trial in 1 2 3; do
  for n in 100 500 1000; do
    _build/native/release/build/websprit/lunacast/bench/phase4_relay_bench/phase4_relay_bench.exe latency "$n"
  done
done
moon bench --target native server/sfu_schedule_wbtest.mbt
./scripts/bench_worker_scale.sh
moon bench --release --target native sframe

# 8. 需本机安装 redis-server。可加 LUNACAST_REDIS_SOAK=30m、1h、6h 或 24h
LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
```
