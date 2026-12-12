# LunaCast 性能特性与基准测试报告

[English](./performance.md) | 简体中文

本文档汇总 LunaCast 在微基准测试、单核加密 UDP 传输、多进程 Kubernetes 集群以及真实浏览器多方视频会议压测下的实测性能数据，并说明关键性能优化架构与生产调优建议。

---

<a id="quic-engines"></a>

## Chrome 绘制与百订阅端长尾（2026-12-12）

**20% 丢包的 30 秒通话中，两组共 30 轮的绘制 P99 中位数从 531.7 降到 468.1 毫秒，匹配率从 95.61% 降到 92.69%。** 最终版本为 [MoonQUIC `56f97a5`](https://github.com/websprit/moonquic/pull/1)。实时帧率从 21.06 降至 20.28。28/30 轮达标，两轮画面间隔超过 3 秒。直连成功 511/512。单进程百端在高并发负载下仍有秒级长尾。

[实测、失败样本与复测方式](./benchmarks/quic-tail-20261212.zh-CN.md)

## Chrome 20% 丢包下的握手与绘制（2026-12-12）

[实测与复测方法](./benchmarks/quic-stable-20261212.zh-CN.md) · [逐方向 CSV](./benchmarks/quic-stable-chrome-20261212.csv) · [握手 CSV](./benchmarks/quic-stable-handshakes-20261212.csv)

MoonQUIC `219a78b` 配合浏览器调整，720p 双向绘制匹配率中位数从 79.52% 提升到 95.61%，绘制 P99 从 488.4 增至 531.7 毫秒。15 轮 30 秒通话均满足输出要求，14 轮通过严格检查，1 轮在重试后入会。独立 SDK 建连 256/256 成功。

## Chrome 高丢包持续播放 (2026-12-12)

[逐轮结果和复测方法](./benchmarks/quic-continuity-20261212.zh-CN.md) · [Chrome CSV](./benchmarks/quic-continuity-chrome-20261212.csv)

MoonQUIC `fa5c895` 在 20% 丢包下尝试 15 次 30 秒通话，13 次通过完整检查，14 次进入采样且音视频间隔均小于一秒。5% 丢包时 720p 视频绘制匹配率回升到 98.33%。下方保留较早构建的对照。

## 单 worker 百端吞吐、握手与播放恢复（2026-12-12）

[最新对照及限制](./benchmarks/quic-fanout-20261212.zh-CN.md) · [原生实测](./benchmarks/quic-fanout-20261212.csv) · [Chrome 双向实测](./benchmarks/quic-fanout-chrome-20261212.csv)

单 worker、100 个订阅端的无损 SFrame 吞吐已超过 950 Mbps。该结果使用 [Linux 1-RTT 加速](./quic-engines.zh-CN.md)，受 1 Gbps 发布负载上限约束。非分片测试分别报告取得握手密钥前的 Initial 重建次数 `initial_restarts` 与订阅前完整重连次数 `setup_retries`。Chrome 在发送压力升高时主动降低相机码率，20% 丢包仍有超过一秒的画面空窗。下方同日较早的报告保留作基线。

## 四引擎丢包对比与完整性能测试（2026-12-12）

[四引擎完整报告](./benchmarks/quic-loss-20261212.zh-CN.md) · [原生逐轮 CSV](./benchmarks/quic-loss-20261212.csv) · [Chrome 双向 CSV](./benchmarks/quic-loss-chrome-20261212.csv)

10% 丢包、10 个订阅端时，MoonQUIC 和 picoquic 各收齐 15,000 帧，P99 中位数分别为 377 和 742 毫秒。20% 丢包时，四个引擎各测三轮，均未通过 Chrome 输出检查。无损百端测试中 MsQuic 达到 994 Mbps。完整报告将启动失败与媒体成绩分开统计，并列出各引擎的 36 格完整矩阵与 16 格扫描。下方保留的早期对照使用了不同的测试时长或构建版本。

## 公网 QUIC 的 BBR 丢包恢复（2026-12-12）

[逐轮原生数据](./benchmarks/quic-recovery-20261212.csv) · [Chrome 双向输出](./benchmarks/quic-recovery-chrome-20261212.csv) · [拥塞控制与构建说明](./quic-engines.zh-CN.md)

弱网以 **MoonQUIC** 为基准，高并发以 **MsQuic** 为基准。在 ARM64 本地 OrbStack Kubernetes 中重新对比 `0ba80b6` 与优化后的适配器。服务端使用一个 worker，客户端使用 MoonQUIC BBR，通过可靠流传输 SFrame，每帧 25,000 字节，每秒 50 帧（10 Mbps）。新旧服务端均显式选择 BBR，其中 picoquic 更换为 BBR1L。

### 弱网下的 10 个订阅端

双向代理注入 5% 丢包、60 ms RTT、8 ms 抖动和 2% 重排。短测每轮发布 125 帧，交付量汇总三个种子（20261209–20261211）。P99 取三轮从实际写入到接收的 P99 中位数，只统计已收到的帧。最慢端取三轮中单个订阅端 P99 的最大值。

| 引擎 | 收到帧数，优化前 → 后 | P99，优化前 → 后（ms） | 最慢端 P99，优化前 → 后（ms） |
| --- | ---: | ---: | ---: |
| MoonQUIC | 3,750 → 3,750 | 336 → 322 | 397 → 370 |
| quiche | 3,750 → 3,750 | 1,950 → 600 | 2,673 → 825 |
| picoquic | 2,045 → 3,750 | 2,590 → 327 | 2,762 → 359 |

picoquic 发送队列丢弃事件从 23,496 次降至 0 次。计数按队列事件累加，可以超过帧数。优化后的短测有一个订阅端重试了一次握手。在相同的单进程接收模式下把每轮帧数增至 500，优化后的 quiche 和 picoquic 各收齐 15,000 帧，P99 中位数分别为 760 和 326 ms。

### 逐帧检查 1 秒门限

两个接收进程分担 10 个订阅端。更严格的逐帧计时从计划发布时间开始，包含发布端积压。优化后每轮都收齐 5,000 帧。5% 丢包使用相同的三个种子，8% 丢包只测了种子 20261209。最后两列分别列出全部样本的最大延迟和达到或超过 1 秒的帧数。

| 丢包 | 引擎 | 写入至接收 P99（ms） | 最慢端 P99（ms） | 计划发布至接收最大值（ms） | ≥1 秒 / 总帧数 |
| --- | --- | ---: | ---: | ---: | ---: |
| 5% | MoonQUIC | 299 | 344 | 614 | 0 / 15,000 |
| 5% | quiche | 718 | 1,029 | 1,068 | 13 / 15,000 |
| 5% | picoquic | 332 | 505 | 681 | 0 / 15,000 |
| 8% | MoonQUIC | 345 | 357 | 581 | 0 / 5,000 |
| 8% | quiche | 1,297 | 1,601 | 1,801 | 126 / 5,000 |
| 8% | picoquic | 474 | 666 | 825 | 0 / 5,000 |

5% 丢包下，13 个秒级样本全部出现在第 200 帧之后。8% 丢包下，126 个秒级样本中有 113 个集中在第 101–300 帧。仅测试启动阶段可能漏掉最大延迟。

优化后的 quiche 在 5% 丢包的三轮中有两轮未通过 1 秒门限，8% 丢包的一轮也未通过。旧版 quiche 在这四轮均等待接收进程超时，交付量和延迟未知。可在带全部插件的验证 Pod 中执行以下命令，按需替换引擎、种子或网络条件。

```sh
NETEM_ENGINE=quiche NETEM_SERVER_CC=bbr NETEM_CC=bbr PROFILE=loss5_rtt60_reord2 \
  SUBS=10 NETEM_SHARDS=2 MBPS=10 SFRAME=1 NETEM_FRAMES=500 SEED=20261209 \
  REQUIRE_FULL_DELIVERY=1 REQUIRE_SUBSECOND=1 OUT_JSON=/tmp/tail.json ./scripts/bench_netem_matrix.sh
```

### 无注入损伤的 100 个订阅端

五个接收进程共用一个中继。优化后三个引擎在每轮 125 帧的三轮测试中均收到 37,500/37,500 帧，从计划发布到接收均未达到 1 秒。聚合接收有效吞吐不含建立订阅的时间。目标负载为 1 Gbps，接近该上限的结果无法确定峰值容量。

| 引擎 | 完整轮次，优化前 → 后 | 吞吐中位数，优化前 → 后（Mbps） | P99，优化前 → 后（ms） | 优化后 UDP 接收缓冲区错误 |
| --- | ---: | ---: | ---: | ---: |
| MsQuic | 3/3 → 3/3 | 996.4 → 996.4 | 42 → 46 | 0 |
| quiche | 3/3 → 3/3 | 998.4 → 996.8 | 35 → 33 | 164 |
| picoquic | 2/3 → 3/3 | 805.0 → 990.9 | 135 → 42 | 0 |

旧版 picoquic 有一轮超时，其优化前中位数仅统计完成的两轮。UDP 错误计数覆盖整个 Pod 网络命名空间，无法归因到某个套接字。

### Google Chrome 159 与 WebTransport

11 轮均通过 WebTransport、MOQT、Wasm-GC、WSS 会议和 SFrame 输出检查。每个版本、引擎和网络条件组合在开始解码后采样一次，持续 10 秒，另留 1 秒收尾。下表每项指标取双向中较慢的一侧，单位为毫秒。音频计时到入队，视频计时到画布绘制。未观察到达到 1 秒的输出间隔。P99 只统计匹配到的帧，优化后最低视频匹配率为 85.77%，这些样本无法证明完整交付或排除罕见卡顿。

| 丢包 | 引擎 | 音频 P99 | 视频 P99 | 优化后最大音频 / 视频间隔 |
| --- | --- | ---: | ---: | ---: |
| 5% | MoonQUIC | 165.5 → 162.5 | 333.0 → 333.0 | 121.1 / 426.3 |
| 5% | MsQuic | 154.7 → 165.2 | 327.8 → 370.3 | 139.4 / 444.4 |
| 5% | quiche | 155.9 → 159.7 | 426.3 → 322.4 | 127.7 / 340.6 |
| 5% | picoquic | 168.8 → 172.3 | 365.0 → 378.7 | 140.5 / 329.5 |
| 8% | MoonQUIC | 174.4 | 343.0 | 138.3 / 356.8 |
| 8% | quiche | 172.0 | 426.2 | 180.6 / 463.1 |
| 8% | picoquic | 174.9 | 439.3 | 164.6 / 475.0 |

箭头连接优化前后的结果。Chrome 的 8% 丢包只测了优化后的版本。两个基准引擎的变化体现了轮次间波动。picoquic 的原生性能提升在这次 Chrome 采样中没有带来更低的视频 P99。

## 丢包恢复优化前的公网 QUIC 初始对比（2026-12-12）

[逐轮原生数据 CSV](./benchmarks/quic-engines-20261212.csv) · [Chrome 双向数据 CSV](./benchmarks/quic-chrome-20261212.csv)

**选型建议**　对本次 10 路高丢包负载，优先使用 MoonQUIC 和显式 BBR。5% 丢包下三轮共收到 3,750/3,750 帧，端到端 P99 中位数 318 ms，三轮最慢订阅端 P99 最高 364 ms。MsQuic BBR 也全部收齐，P99 为 1,492 ms。无注入损伤、单 Worker 服务 100 端时，quiche 和 MsQuic 的实际合计接收吞吐接近 1 Gbps。需要跨 Worker CID 分发或 eBPF 时仍选 MoonQUIC。详见[构建和配置](./quic-engines.zh-CN.md)。

**测试条件**　本地 OrbStack Kubernetes 的 Linux ARM64 Pod，16 个可见逻辑 CPU，无 CFS 配额。每轮重启一个 release 版 Relay，固定 MoonQUIC BBR 发布端和订阅端。每个发布源为 10 Mbps、50 fps、125 帧、每帧 25,000 字节，启用 SFrame。弱网由双向 UDP 代理注入。种子为 20261209、20261210、20261211，轮换引擎顺序。各库 BBR 实现、流控窗口、发包策略、TLS 和线程模型均有差异，结果反映整个适配器。短测与共享主机的调度波动会影响结果。

**读表方法**　交付率按三轮去重、认证成功的帧数合计计算。其他指标取每轮统计值的中位数，最慢端列取三轮中最高的单个订阅端 P99。时间均为毫秒。首帧为从开始发布到收到首帧的 P50。端到端从实际写入计时，计划 P99 从标称 50 fps 的计划时间计时，包含发布排队。未送达的帧不参与延迟分位数。接收 Mbps 为有效载荷合计除以整轮耗时，包含订阅建立及最多 8 秒收尾等待。CPU 为服务进程所有线程的累计 CPU 时间，RSS 为测量结束时的快照。

**完整性**　运行 `moon run scripts/compare_quic_engines.mbtx -- /tmp/new-results`。72 组中 53 组完整交付，19 组未达标，因此严格校验返回非零。合计收到 63,042/76,500 帧，认证错误、提前断开的订阅和 UDP 接收缓冲区溢出增量均为零。5% 丢包的 BBR 组里，MsQuic 有 5 次握手重试，quiche 有一轮只收到 1,212/1,250 帧，picoquic 三轮分别收到 671、659、650 帧。默认控制器在该负载下均未全量交付，单看低分位延迟容易误判。

### BBR，10 个订阅端，5% 丢包，60 ms RTT，8 ms 抖动，2% 重排

| 引擎 | 控制器 | 收齐轮数 | 交付率 | 发布 Mbps | 接收 Mbps | 首帧 | P50 / P95 / P99 | 最慢端 | 计划 P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.99 | 47.6 | 236 | 180 / 287 / 318 | 364 | 468 | 740 | 11.1 |
| MsQuic | bbr | 3/3 | 100.00% | 10.00 | 28.2 | 267 | 603 / 1132 / 1492 | 1627 | 1522 | 370 | 34.3 |
| quiche | bbr | 2/3 | 98.99% | 9.99 | 37.5 | 267 | 520 / 2154 / 2577 | 9252 | 2581 | 460 | 22.2 |
| picoquic | bbr | 0/3 | 52.80% | 10.00 | 11.8 | 265 | 1612 / 2651 / 2915 | 3070 | 2919 | 730 | 21.7 |

### BBR，10 个订阅端，1% 丢包，30 ms RTT，5 ms 抖动

| 引擎 | 控制器 | 收齐轮数 | 交付率 | 发布 Mbps | 接收 Mbps | 首帧 | P50 / P95 / P99 | 最慢端 | 计划 P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.99 | 70.8 | 104 | 89 / 117 / 135 | 160 | 157 | 710 | 10.1 |
| MsQuic | bbr | 3/3 | 100.00% | 9.99 | 67.5 | 149 | 85 / 153 / 231 | 305 | 261 | 210 | 27.6 |
| quiche | bbr | 3/3 | 100.00% | 10.00 | 72.7 | 120 | 111 / 265 / 336 | 857 | 339 | 250 | 15.3 |
| picoquic | bbr | 0/3 | 75.95% | 9.99 | 17.0 | 153 | 917 / 1127 / 1210 | 1292 | 1211 | 540 | 21.1 |

### BBR，10 个订阅端，无注入损伤

| 引擎 | 控制器 | 收齐轮数 | 交付率 | 发布 Mbps | 接收 Mbps | 首帧 | P50 / P95 / P99 | 最慢端 | 计划 P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.99 | 97.5 | 22 | 25 / 32 / 35 | 36 | 38 | 570 | 9.1 |
| MsQuic | bbr | 3/3 | 100.00% | 9.99 | 97.6 | 22 | 22 / 34 / 38 | 39 | 42 | 160 | 21.6 |
| quiche | bbr | 3/3 | 100.00% | 9.99 | 97.2 | 22 | 23 / 30 / 33 | 157 | 36 | 170 | 12.9 |
| picoquic | bbr | 3/3 | 100.00% | 9.19 | 86.5 | 34 | 42 / 54 / 60 | 81 | 452 | 210 | 14.3 |

### BBR，1 个订阅端，无注入损伤

| 引擎 | 控制器 | 收齐轮数 | 交付率 | 发布 Mbps | 接收 Mbps | 首帧 | P50 / P95 / P99 | 最慢端 | 计划 P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 10.00 | 9.9 | 21 | 25 / 30 / 33 | 137 | 37 | 350 | 8.4 |
| MsQuic | bbr | 3/3 | 100.00% | 10.00 | 9.9 | 27 | 20 / 27 / 31 | 33 | 34 | 150 | 19.5 |
| quiche | bbr | 3/3 | 100.00% | 9.99 | 9.9 | 26 | 24 / 33 / 35 | 44 | 37 | 120 | 11.9 |
| picoquic | bbr | 3/3 | 100.00% | 9.99 | 9.8 | 27 | 32 / 45 / 50 | 155 | 356 | 150 | 13.2 |

### 各引擎默认控制器，10 个订阅端，5% 丢包，60 ms RTT，8 ms 抖动，2% 重排

| 引擎 | 控制器 | 收齐轮数 | 交付率 | 发布 Mbps | 接收 Mbps | 首帧 | P50 / P95 / P99 | 最慢端 | 计划 P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | newreno | 0/3 | 0.75% | 10.00 | 0.1 | 433 | 433 / 4395 / 4395 | 9927 | 4396 | 1670 | 15.1 |
| MsQuic | cubic | 0/3 | 40.67% | 10.00 | 6.4 | 286 | 4629 / 8405 / 9571 | 9930 | 9752 | 1650 | 53.4 |
| quiche | cubic | 0/3 | 36.11% | 10.00 | 7.7 | 338 | 4674 / 9185 / 9534 | 9701 | 9534 | 1550 | 41.6 |
| picoquic | newreno | 0/3 | 35.87% | 9.99 | 7.5 | 294 | 3765 / 6672 / 7106 | 7715 | 7110 | 930 | 21.7 |

### 各引擎默认控制器，10 个订阅端，无注入损伤

| 引擎 | 控制器 | 收齐轮数 | 交付率 | 发布 Mbps | 接收 Mbps | 首帧 | P50 / P95 / P99 | 最慢端 | 计划 P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | newreno | 3/3 | 100.00% | 9.99 | 97.2 | 20 | 25 / 31 / 34 | 35 | 36 | 570 | 9.2 |
| MsQuic | cubic | 3/3 | 100.00% | 9.99 | 97.6 | 20 | 23 / 34 / 37 | 38 | 42 | 160 | 21.6 |
| quiche | cubic | 3/3 | 100.00% | 9.99 | 97.2 | 22 | 21 / 28 / 31 | 34 | 34 | 150 | 12.9 |
| picoquic | newreno | 3/3 | 100.00% | 9.99 | 92.0 | 41 | 78 / 145 / 161 | 196 | 162 | 220 | 15.1 |

### BBR，100 个订阅端，无注入损伤

保持单个服务端 Worker，指定 `NETEM_SHARDS=5 SUBS=100 MBPS=10 NETEM_FRAMES=125 SFRAME=1 NETEM_CC=bbr NETEM_SERVER_CC=bbr PROFILE=clean`，为每种 `NETEM_ENGINE` 重跑三个种子。该组由五个接收进程分担客户端负载，毫秒时间戳从开始发布到最后收齐，接收吞吐口径与上表不同。1 Gbps 是目标负载，尚未测得引擎极限。

| 引擎 | 控制器 | 收齐轮数 | 交付率 | 发布 Mbps | 接收 Mbps | 首帧 | P50 / P95 / P99 | 最慢端 | 计划 P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.21 | 443.9 | 101 | 3233 / 3622 / 3650 | 4053 | 3679 | 5670 | 28.8 |
| MsQuic | bbr | 3/3 | 100.00% | 10.00 | 996.4 | 25 | 23 / 37 / 44 | 49 | 46 | 850 | 35.7 |
| quiche | bbr | 3/3 | 100.00% | 10.00 | 996.4 | 24 | 22 / 30 / 35 | 59 | 37 | 840 | 20.9 |
| picoquic | bbr | 2/3 | 超时 1 轮 | 10.00 | 705.5 | 66 | 107 / 533 / 770 | 1187 | 773 | 1270 | 60.6 |

MoonQUIC 三轮完整交付，但有 34,134/37,500 个样本从计划时刻到收到至少 1 秒。MsQuic 和 quiche 均为零。picoquic 有一轮接收进程超时，缺失的交付量无法推断，其延迟及速率仅汇总其余两轮。Pod 网络命名空间的 UDP 接收缓冲区错误累计增量为 MoonQUIC 1,828、quiche 166、MsQuic 和 picoquic 0，无法定位到具体套接字。

### Chrome 双向 WebTransport 和 SFrame

Google Chrome 159.0.8154.58，四组分别运行一次，服务端 BBR，5% 丢包、60 ms RTT、8 ms 抖动、2% 重排，种子 20261209，解码建立后采样 10 秒，另留 1 秒收尾。双值依次对应两个发送方向。P99 仅统计匹配的帧，间隔取两个方向中较大的最大值。音频测到入队，视频测到画布绘制。四组均通过原生 MOQT、Wasm-GC、WebTransport 与 WSS 互通、共享屏幕、六人会议及严格输出检查。

| 引擎 | 音频入队 P99 ms | 视频绘制 P99 ms | 最长音频间隔 ms | 最长绘制间隔 ms | 视频匹配率 % | ≥1 s 间隔次数 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 162.1 / 155.8 | 314.2 / 283.2 | 130.7 | 266.7 | 93.7 / 97.1 | 0 |
| MsQuic | 157.7 / 152.3 | 359.4 / 299.4 | 117.4 | 404.2 | 95.8 / 95.8 | 0 |
| quiche | 158.7 / 153.4 | 331.5 / 307.6 | 137.3 | 336.3 | 97.9 / 96.6 | 0 |
| picoquic | 156.6 / 168.4 | 354.2 / 318.6 | 135.6 | 287.1 | 99.6 / 90.3 | 0 |

每种引擎在这次浏览器采样中都没有出现秒级输出停顿。单轮短测不能排除罕见长尾。原生 72 组完成后补充了桥接层超限隔离与 picoquic 数据报上限，百端和 Chrome 组使用补充后的构建。原生矩阵使用可靠流传输媒体。

**修复 FETCH 跨流时序后的独立复验**　MoonQUIC、quiche 和 picoquic 首次通过。MsQuic 有一端在 20 秒启动期限内解码了 932 帧音频，未收到视频，认证失败次数为零。相同条件下连续三次重试通过，原因尚未确定。启动超时发生在采样前，未计入上表。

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

默认情况下，`scripts/bench_netem_matrix.sh` 为每组测试启动独立的单 Worker Relay，弱网组额外启动 UDP 代理。客户端最多并行建立 8 个订阅，收到全部发布与订阅确认后开始计时。每 20 毫秒发送一个独立关键帧，2 Mbps 和 10 Mbps 分别对应 5,000 和 25,000 字节净载荷，不含协议与 SFrame 开销。默认发送 20 帧，最后一帧后最多再收 8 秒。此前采用更小固定载荷的结果无法直接比较。

SFrame 压测中，发布端从口令派生密钥，订阅端复用公开测试房间预先计算的初始密钥。每个订阅端独立验证每帧并维护防重放窗口。此优化减少发流前的准备时间，不改变生产 SDK 的密钥派生。

设置 `NETEM_FRAMES`（1 至 5,000）可延长测试。`NETEM_CC=newreno|bbr` 同时指定中继和原生收发端的控制器，默认 NewReno。压测核对所有已连接客户端的实际控制器，并将发布端的值写入 `quic_cc`。真实 Chrome 测试的 `--quic-cc` 仅配置服务端。

设置 `NETEM_SHARDS=5` 后，独立发布进程和五个接收进程在同一主机上共享毫秒级时钟。100 个订阅端按每进程 20 个分配。启用 `NETEM_SPLIT_RELAY=1` 后，一个入口 Worker 和五个订阅 Worker 通过 L2 转发，各自使用独立的弱网代理，种子为 `SEED + slot`。相近的基础种子会复用部分代理种子。每次冷启动均在所有订阅确认后开始计时，计入第一帧和后续恢复过程，`elapsed_ms` 不含握手。

分片模式要求全量送达且禁用超时丢帧。接收端在完成认证和载荷校验后记录时间。JSON 包含最慢订阅端 P99、每 100 帧的统计和计划发送至接收耗时达到 1,000 ms 的样本数。设置 `REQUIRE_SUBSECOND=1` 可让任一超限样本导致失败，`FANOUT_REQUIRE_SUBSECOND=1` 在本地 K8s 验证脚本中启用同一检查。用 `NETEM_REPORT_DIR` 留存逐帧 CSV 和中继指标，复测时请选择新的目录。

默认 `NETEM_WINDOW=auto` 为 NewReno 选择 `span`，为 BBR 选择 `bytes`。可显式指定 `span` 按未确认流序号跨度自适应限流，或用 `bytes` 在写入前检查活跃流、未确认字节和待首次发送字节。1 至 24 指定固定跨度。`NETEM_DELIVERY_MS=0` 不请求额外投递时限，1 至 60,000 让中继丢弃超时对象。该时限仅约束中继排队，不保证端到端时延。

`publish_ms` 含节奏控制和等待，`blocked_ms` 仅计开流等待，`offered_mbps` 是发布端净荷写入速率。以接收端收到对象为终点，`e2e_p99_ms` 从实际交给客户端写入时起算，`scheduled_p99_ms` 从 50 fps 的计划发帧时刻起算，后者包含发布端积压。两者都只统计送达的对象，需同时检查送达率。每次允许写入时，`transport` 采样一次窗口、在途字节、发送节奏和 RTT。`pto_events` 统计探测超时次数，无法由此推断重传包数。

发布端对照 [MsQuic 的发送缓冲设计](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/send_buffer.c) 分开统计写前积压。`pending_before_write_max` 是包含已确认空洞的最大流序号跨度，`active_before_write_max` 只统计有未确认数据的流。`pending_bytes_before_write_max` 包含已发送和待发送的未确认流字节，`queued_bytes_before_write_max` 只统计其中等待首次发送的字节，二者都包含 MOQT 头。`byte_limit_mean` 和 `queue_limit_mean` 为写前水位的平均值，不能直接与峰值比较。实际发送仍受 MoonQUIC 的拥塞控制和节奏约束。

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
- Chrome 双向 SFrame 测试覆盖默认配置（1% 丢包、30 毫秒 RTT、±5 毫秒抖动）和服务端 BBR（5% 丢包、60 毫秒 RTT、±8 毫秒抖动、2% 乱序）。用 `scripts/bench_chrome_k8s.py --namespace "$ns" --image "$image" --quic-cc bbr --profile loss5_rtt60_reord2` 单独复测后者。预热后采样约 5 秒，每端至少解码 50 帧视频和 125 帧音频，两类回调各覆盖至少 3 秒。从调用 `publishLocFrame` 到接收或解码输出的时延仅统计成功解码的帧。音画偏差取时间最接近的视频和音频解码回调所对应的源时间戳之差，未计入显示器和声卡缓冲。
- 每个订阅端在发出 SUBSCRIBE 前最多重试一次握手。JSON 分别记录 `setup_retries`、`closed_early`、`auth_errors` 和 `delivery_pct`。测试组执行失败、零送达或鉴权错误会导致脚本失败。压测正常结束时仍可能有部分对象未送达。AI 示例报告实测打断耗时，20 毫秒目标受调度与网络延迟影响。

优化前，单台 OrbStack arm64 节点上，36 组矩阵中 20 组完整送达，16 组扫描中 12 组完整送达。各组均完成建连，鉴权错误为零，矩阵中有两个订阅提前断开。100 个订阅、10 Mbps 时，单独复测未注入弱网的 SFrame 组，送达率为 86.55%。丢包 5%、RTT 60 毫秒、乱序 2% 时，未加密组的送达率为 8.2%。AI 打断往返耗时在 Pod 内为 21.64 毫秒，在 macOS 上为 19.60 毫秒。短时采样期间开发机还有其他负载，无法据此确定容量上限。

在调整了分片调度的 `94e51d1` 上，同一开发机的本地 K8s 复测中，36 组矩阵和 16 组扫描均完整送达。100 个订阅、目标 10 Mbps、丢包 5%、RTT 60 毫秒、乱序 2% 的明文组收到 2,000/2,000 个对象，端到端 P99 为 6.70 秒。在相同弱网条件下，单订阅连续发送 500 帧时，明文组收到 500 帧，SFrame 组在接收窗口内收到 474 帧，实际写入速率分别为 0.70 和 0.71 Mbps。六组长测中五组完整送达。SFrame 组按同一参数复测收到 500/500 帧，实际写入速率为 0.70 Mbps，端到端 P99 为 10.10 秒。

#### 自适应发布窗口复测

同一台 OrbStack arm64 节点、MoonQUIC 0.4.1 默认 NewReno、种子 `20261209`。默认模式下 36 组矩阵、16 组扫描和 6 组长测均完整送达。下表对比同一镜像的两种窗口，单订阅、明文、目标 10 Mbps、50 fps，每组均收到 500/500 帧。

| 丢包 / RTT / 抖动 / 乱序 | 窗口 | 实际写入（Mbps） | 写入至接收 P99（毫秒） | 计划发帧至接收 P99（毫秒） |
| --- | --- | ---: | ---: | ---: |
| 1% / 30 ms / ±5 ms / 0% | 24 | 1.88 | 3,542 | 45,405 |
| 1% / 30 ms / ±5 ms / 0% | auto | 1.87 | 1,595 | 43,911 |
| 5% / 60 ms / ±8 ms / 2% | 24 | 0.68 | 12,226 | 140,313 |
| 5% / 60 ms / ±8 ms / 2% | auto | 0.68 | 5,982 | 137,677 |

自适应模式下，两组弱网明文长测的窗口均为 2。按写入时刻计算的 P99 约减半，发布端仍需等待，无法维持目标码率。无弱网时明文组实际写入 10.00 Mbps，写入至接收 P99 为 28 毫秒。另一次 100 帧测试显式请求 500 毫秒投递时限，5% 丢包时仅 69 帧按接收窗口送达。实时模式和完整交付应分开评估。

#### MoonQUIC 控制器与发布窗口对照

同一台 OrbStack arm64 Kubernetes 节点，MoonQUIC 0.4.2 fork `f14050a`。独立 Pod 并行运行，每轮一个订阅端、明文、500 帧、10 Mbps 目标、50 fps，最后留 8 秒接收。1% 丢包组抖动为 ±5 ms，5% 丢包组抖动为 ±8 ms 并有 2% 乱序。表中每项取三个种子 `20261209`、`20261210`、`20261211` 的中位数。完整交付要求收到 500 帧，存在不完整轮次时不比较时延。

| 丢包 / RTT | 控制器 | 窗口 | 完整交付轮次 | 发布 Mbps | 写入至接收 P99 (ms) | 计划发帧至接收 P99 (ms) |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| 1% / 30 ms | NewReno | span | 3/3 | 1.84 | 1,057 | 44,512 |
| 1% / 30 ms | NewReno | bytes | 3/3 | 1.86 | 1,680 | 44,109 |
| 1% / 30 ms | BBR | span | 3/3 | 3.88 | 293 | 15,723 |
| 1% / 30 ms | BBR | bytes | 3/3 | 4.76 | 161 | 10,973 |
| 5% / 60 ms | NewReno | span | 3/3 | 0.69 | 8,982 | 134,728 |
| 5% / 60 ms | NewReno | bytes | 2/3 | 0.71 | — | — |
| 5% / 60 ms | BBR | span | 3/3 | 2.00 | 449 | 39,891 |
| 5% / 60 ms | BBR | bytes | 3/3 | 2.89 | 821 | 24,633 |

BBR 使用字节窗口后，两组的发布速率提高，计划发帧至接收 P99 缩短。5% 丢包下写入至接收 P99 的中位数从 449 ms 升至 821 ms，最慢一轮为 3,755 ms。NewReno 字节窗口在 5% 丢包、种子 `20261210` 下有一轮订阅端提前断开，只收到 249 帧，原种子单独复跑收到 500 帧，复跑未计入中位数。NewReno 保留跨度窗口。两种控制器都未跟上 10 Mbps 输入。

#### BBR 在丢包和乱序下的复测

[MoonQUIC `b3b5390`](https://github.com/websprit/moonquic/commit/b3b5390d7035b3fbb842139071cfd45d82cfecdc) 参考了 MsQuic 的 [BBR 启动与探测](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/bbr.c#L838-L884) 以及[误判丢包后的确认处理](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/loss_detection.c#L1335-L1378)。本地实现仅在原包的迟到 ACK 证实误判后临时放宽 BBR 的判丢阈值。包序阈值上限为 16。时间阈值取原阈值和 `SRTT + min(4 × RTTVAR, SRTT / 4)` 中的较大者。有效期为 16 个平滑 RTT。NewReno 继续使用原判丢阈值。

同一台 OrbStack arm64 K8s 节点，沿用上表的单订阅端、明文、每次 500 帧、10 Mbps、50 fps、BBR 字节准入和抖动配置。修改前后分别运行种子 `20261209` 至 `20261214`，每批三个 Pod 并发。每项取六次测量的中位数。接收有效吞吐按收到的有效载荷位数除以 `elapsed_ms` 换算，计入订阅端建连和尾部等待。两个 P99 分别从提交写入和计划发送时刻算到订阅端收到对象。

| 丢包 / RTT | 版本 | 收到 / 预期 | 发布 Mbps | 接收有效 Mbps | 提交后 P99 (ms) | 计划发送后 P99 (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1% / 30 ms | `f14050a` | 3000 / 3000 | 5.05 | 4.83 | 187 | 9857 |
| 1% / 30 ms | `b3b5390` | 3000 / 3000 | 10.00 | 9.21 | 129 | 139 |
| 5% / 60 ms | `f14050a` | 3000 / 3000 | 2.73 | 2.65 | 523 | 26441 |
| 5% / 60 ms | `b3b5390` | 3000 / 3000 | 10.00 | 9.03 | 311 | 429 |

5% 丢包时，最终版本在种子 `20261211` 下仅发布了 6.85 Mbps，计划发送后 P99 为 4827 ms。其余五次发布速率约为 10 Mbps。随机序列固定，调度和重传仍会改变实际丢包位置。这些数字仅代表本地短时测试。

另用种子 `20261209` 至 `20261211` 将 5% 丢包组延长到每次 1,000 帧。三次全部收齐，提交后 P99 依次为 408、295、1580 毫秒，计划发送后 P99 为 686、403、5339 毫秒。随机丢包下仍可能出现秒级排队。

Mac 上的真实 Google Chrome 159.0.8154.58 通过双向代理连接同一 K8s 节点的 SFU。仅服务端选择 BBR。5% 丢包档两次独立的双向 SFrame 通话均通过，四个接收样本在约 5 秒内各解码 85 至 107 帧视频和 199 至 214 帧音频。各样本从发布到解码输出的 P99 范围为视频 243 至 377 毫秒、音频 92 至 102 毫秒。长流压测、Chrome 通话和 100 订阅端矩阵分批运行。

#### 5% 丢包下的恢复与扇出

在同一台 OrbStack 节点上对比 [MoonQUIC `e345521`](https://github.com/websprit/moonquic/commit/e345521f26f9e629d97d75afd85889a5c5c99207) 和 `b3b5390`，目标为 10 Mbps、50 fps。每个版本使用种子 `20261209` 至 `20261214` 各跑一次 1,000 帧单订阅端明文长流。两版均收齐 6,000/6,000 帧。除最后一列为各轮 P99 的最大值外，其余均为六轮对应指标的中位数。两项 P99 分别从提交 QUIC 写入、计划发送时刻算到接收。

| 版本 | 有效吞吐 Mbps | 每轮累计阻塞 (ms) | 写入后 P99 (ms) | 计划发送后 P99 (ms) | 最慢一轮计划发送后 P99 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `b3b5390` | 9.46 | 6361 | 368 | 500 | 3241 |
| `e345521` | 9.46 | 2516 | 326 | 423 | 500 |

`transport.publish_lag_p99_ms` 直接测量每次写入前偏离计划的时间，新版本各轮为 124 至 248 毫秒。种子 `20261211` 复现了持续丢包后启动过慢的问题。该组计划发送后 P99 从 3,241 降到 434 毫秒，独立复测为 397 毫秒。重启带宽测量时会排除四包窗口恢复探测期间的流量及随后的空闲时间。

100 订阅端测试使用种子 `20261209`，每次 20 帧。两个版本各组均收齐 2,000/2,000 个对象。明文写入后 P99 从 2,151 降到 663 毫秒，SFrame 从 2,523 降到 774 毫秒。新版本最慢订阅端的 P99（`transport.worst_subscriber_p99_ms`）分别为 689 和 859 毫秒。计入发布排队后，明文 P99 为 860 毫秒，SFrame 为 1,248 毫秒。

这组 20 帧基准测试的发布端和所有接收端共用一个进程。对 400 毫秒的输入，仅解密 2,000 帧就耗时 520 至 532 毫秒。另用一个发布进程和四个接收进程做独立诊断，每个接收进程承载 25 个订阅端。两轮加密测试均全收，计划发送后 P99 分别为 982 和 918 毫秒。这些短时测试在共享节点上模拟网络损伤，无法据此保证持续负载下的延迟上限。

同一 K8s 弱网配置下，服务端启用 BBR，Chrome 159 的两轮通话均通过。四个接收样本从发布到解码输出的 P99 为视频 246 至 294 毫秒、音频 89 至 104 毫秒，仅统计成功解码的帧。

### 6.4 百订阅端 SFrame 持续长流

[MoonQUIC `c4e934b`](https://github.com/websprit/moonquic/commit/c4e934bcfb544ec9bb8a836149626044ed469175) 参考 [MsQuic](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/bbr.c#L809-L869) 的轮次判断，避免将同一批延迟 ACK 计为多个带宽停滞轮次。单节点 OrbStack K8s 上，入口和五个订阅 Worker 使用 BBR，五个接收进程各自处理 20 个客户端。每个客户端独立解密并校验 10 Mbps、50 fps 视频。双向代理模拟 5% 丢包、60 ms RTT、±8 ms 抖动和 2% 乱序。表内延迟单位为毫秒，最慢端取各端计划延迟 P99 的最大值。

| 种子 | 时长（秒） | 送达 | 源速率 Mbps | 写入后 P99 | 计划 P99 | 最慢端 P99 | 最大值 | ≥1 秒 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20261210 | 60 | 300,000/300,000 | 10.00 | 387 | 440 | 507 | 802 | 0 |
| 20261211 | 60 | 300,000/300,000 | 10.00 | 385 | 452 | 542 | 880 | 0 |
| 20261213 | 60 | 300,000/300,000 | 10.00 | 392 | 450 | 557 | 824 | 0 |
| 20261230 | 100 | 500,000/500,000 | 9.99 | 396 | 444 | 522 | 930 | 0 |

共 1,400,000 帧，认证失败和中继丢弃均为零。没有样本达到 1 秒。最大延迟出现在 100 秒测试的第 4,967 帧，写入前耗时 187 毫秒，写入后到校验完成耗时 743 毫秒，合计 930 毫秒。该结果仅覆盖以上配置、时长和种子。最后一轮使用独立的代理种子范围。

K8s 中运行 `moon bench --release --target native sframe`，每 100 帧包含一次接收密钥环初始化、逐帧认证、解密和防重放检查。复用密钥调度和元数据前缀后，80 B 帧从 375.59 降到 204.71 µs，1,200 B 帧从 1.53 降到 1.36 ms。25,000 B 帧从 26.29 到 26.04 ms，差异很小。

同一弱网配置下，两轮 Google Chrome 159 双向通话通过。四个方向样本中，已解码视频发布至解码 P99 为 256.3–351 ms，音频为 93.5–103.1 ms。每方向约 5 秒内输出 63–102 个视频帧。Opus 输出时间戳与输入媒体时间戳的偏差最高达 1,180 ms，脚本按顺序关联输入包后用发布和解码回调的时刻测量耗时。浏览器使用自己的 QUIC 控制器，服务端启用 BBR。

### 6.5 高丢包下的 SFrame 交付与浏览器输出

在 OrbStack K8s 运行相同的 100 × 25,000 B 认证接收基准，原 AES 路径两次耗时为 26.65 和 26.96 毫秒，四块并行适配器为 22.24 和 20.86 毫秒，均值降低 19.6%。两版都使用 MoonCrypt 0.5.3 完成 GCM 认证。

[MoonQUIC `46d343e`](https://github.com/websprit/moonquic/commit/46d343e83c1b5f9659f82d9754e6f4e23ad88f40) 按 1-RTT 方向预建内置 AES 密码器，依据反馈调整丢包恢复节奏和乱序容忍度。在 10% 丢包、种子 20261230、10 个接收进程、6 个中继进程的 20 秒对照中，发布等待 P99 从 2,715 降至 140 毫秒，计划发送到接收 P99 从 3,005 降至 463 毫秒。两版均完整交付 100,000 个对象，实际发布速率从 8.81 升至 10.00 Mbps。两轮的 UDP 接收缓冲区溢出次数也有差异，对照包含所有改动和宿主机调度影响。另用原来的 5 个接收进程和同一随机种子复核，计划发送到接收 P99 从 1,911 降至 452 毫秒。两版均交付 100,000 个对象，达到一秒的样本从 47,441 次降至零。

下表每轮持续 60 秒，100 个订阅端、10 Mbps，RTT 为 60 毫秒，抖动 ±8 毫秒，乱序 2%。5% 丢包使用 5 个接收进程，较高丢包使用 10 个，每两个共用一个下游中继进程，发布端单独使用第六个中继进程。时间单位为毫秒，从计划发布时间算到完成认证。等待列只统计提交前的等待。

| 丢包 | 种子 | 交付 | 发布 Mbps | 等待 P99 | 计划发送到接收 P99 | 最慢端 P99 | 最大值 | ≥1 秒 |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 5% | 20261230 | 300,000/300,000 | 10.00 | 85 | 349 | 381 | 674 | 0 |
| 8% | 20261210 | 300,000/300,000 | 10.00 | 84 | 420 | 819 | 980 | 0 |
| 8% | 20261230 | 300,000/300,000 | 10.00 | 60 | 386 | 411 | 772 | 0 |
| 10% | 20261210 | 300,000/300,000 | 10.00 | 75 | 416 | 455 | 773 | 0 |
| 10% | 20261230 | 300,000/300,000 | 10.00 | 83 | 427 | 481 | 956 | 0 |

Google Chrome 159 使用 WebTransport、720p 摄像头视频、Opus 和双向 SFrame，服务端使用 BBR。每轮测量 15 秒，另留 1 秒匹配尾部。百分比表示两个方向在采样窗口内所发布帧的匹配比例范围。最大输出间隔包含窗口首尾。

| 丢包 | 视频解码 % | 绘制 % | 最大绘制间隔（毫秒） | 音频解码 % | PCM 入队 % | 最大入队间隔（毫秒） |
|---|---:|---:|---:|---:|---:|---:|
| 5% | 98.6–99.7 | 91.3–98.0 | 294.6 | 94.4–94.7 | 94.4–94.7 | 124.8 |
| 8% | 81.2–98.6 | 64.7–88.0 | 586.3 | 87.9–92.7 | 87.9–92.7 | 147.8 |
| 10% | 78.7–86.3 | 61.9–72.0 | 679.8 | 86.7–88.1 | 86.7–88.1 | 142.0 |

另在 10% 丢包下通话 30 秒，最大绘制间隔为 572.3 毫秒，最大 PCM 入队间隔为 142.0 毫秒。隐藏参考帧可以修复解码而不绘制。音频上下文挂起时，解码回调也能触发，原版在 8% 丢包的对照中两个方向均无 PCM 入队。输出门槛检查真实入队和画布绘制，无法验证扬声器是否发声。这些样本不能保证其他网络或更长通话的延迟上限。

---

<a id="reproduce-benchmarks"></a>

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

# 8. 需本机安装 redis-server。可加 LUNACAST_REDIS_SOAK=30m、1h、6h 或 24h
LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
```
