# 原生 QUIC 丢包交付对照 · 2026-12-13

[English](./media-quic-20261213.md) · [316 个案例](./media-quic-20261213.csv) · [44 组汇总](./media-quic-groups-20261213.csv) · [Chrome 播放](./media-recovery-20261213.zh-CN.md) · [运行手册](../media-recovery.zh-CN.md)

**MoonQUIC 在十订阅端的九轮测试中收齐 45,000 帧。** 20% 丢包时接收吞吐为 93.8 Mbps，P99 为 579 毫秒，仍有 5 帧从计划发布到接收耗时至少 1 秒。下文的百订阅端测试中长尾更明显。本次测量使用共享主机上的原生中继，未开启可选流调度策略。

## 十订阅端的 SFrame 与 BBR 测试

| 丢包 | 服务端 | 收齐轮次 | 验证通过 / 应收 | 交付率 | 接收 Mbps | P99 毫秒 | 最慢端 P99 毫秒 | ≥1 秒 | 校验拒绝 |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% | MoonQUIC | 3/3 | 15,000/15,000 | 100.00% | 97.5 | 306 | 389 | 0 | 0 |
| 5% | MsQuic | 2/3 | 14,999/15,000 | 99.99% | 92.5 | 1,941 | 2,824 | 1,813 | 1 |
| 5% | quiche | 3/3 | 15,000/15,000 | 100.00% | 96.1 | 716 | 930 | 2 | 0 |
| 5% | picoquic | 3/3 | 15,000/15,000 | 100.00% | 97.2 | 328 | 351 | 0 | 0 |
| 10% | MoonQUIC | 3/3 | 15,000/15,000 | 100.00% | 97.0 | 411 | 427 | 0 | 0 |
| 10% | MsQuic | 0/3 | 14,527/15,000 | 96.85% | 54.1 | 4,121 | 4,745 | 12,556 | 374 |
| 10% | quiche | 0/3 | 14,964/15,000 | 99.76% | 55.4 | 6,416 | 7,553 | 9,226 | 0 |
| 10% | picoquic | 3/3 | 15,000/15,000 | 100.00% | 96.5 | 466 | 760 | 0 | 0 |
| 20% | MoonQUIC | 3/3 | 15,000/15,000 | 100.00% | 93.8 | 579 | 688 | 5 | 0 |
| 20% | MsQuic | 0/3 | 12,307/15,000 | 82.05% | 45.4 | 7,805 | 8,900 | 12,199 | 437 |
| 20% | quiche | 0/3 | 4,403/15,000 | 29.35% | 16.1 | 15,238 | 16,121 | 3,336 | 0 |
| 20% | picoquic | 0/3 | 3,576/15,000 | 23.84% | 13.8 | 10,659 | 12,100 | 2,680 | 0 |

每轮按 50 fps 发送 500 帧，每帧净载荷 25,000 字节，每订阅端目标码率 10 Mbps。双向 UDP 代理从握手起施加表中随机丢包、60 毫秒 RTT、8 毫秒抖动和 2% 乱序。服务端使用各引擎的 BBR 实现，客户端统一使用 MoonQUIC BBR。种子为 20261209–20261211，按轮次和场景轮换引擎顺序。

接收吞吐为所有订阅端验证通过的净载荷除以媒体传输时间，包含最长 8 秒收尾，不含建连。P99 从实际写入计到接收。这两列均取三轮结果的中位数，包含未收齐的轮次。最慢端 P99 取全部轮次和订阅端中的最大值。≥1 秒列从计划发布时间起算，包含发布端积压。仅已收帧有延迟样本，须结合缺帧和 SFrame 校验拒绝数看长尾。

## 覆盖范围与异常

导出结果含 **288 个收齐案例、21 个部分交付案例和 7 个出现校验错误的案例**。316 个案例均有接收计数。收齐要求所有应收帧到达且校验错误为零。812 次 SFrame 校验拒绝都出现在服务端使用 MsQuic 的轮次，单凭客户端计数无法确定原因。picoquic 在 20% 丢包下有 18 条订阅端连接提前关闭。

| 套件 | 负载 | 收齐案例 | ≥1 秒帧数 |
| --- | --- | ---: | ---: |
| `loss` | 5%、10%、20% 丢包，500 帧，三个种子 | 20/36 | 41,817 |
| `classic` | 服务端默认拥塞控制或 BBR，1 或 10 端，125 帧，三个种子 | 60/72 | 4,225 |
| `full` | 1/10/100 端 × 2/10 Mbps × 0/1/5% 丢包 × SFrame 关/开，20 帧 | 144/144 | 24,144 |
| `sweep` | 0/1/3/5% 丢包 × 10/50/100/200 毫秒 RTT，10 端，2 Mbps，关闭 SFrame，20 帧 | 64/64 | 26 |

`classic` 中 12 个未收齐案例都使用服务端默认拥塞控制，场景为 5% 丢包、十订阅端。每个引擎应收 3,750 帧，MoonQUIC（NewReno）收到 20 帧，MsQuic（Cubic）1,456 帧，quiche（Cubic）1,336 帧，picoquic（NewReno）1,470 帧。同一负载下显式启用 BBR 时，四者均收齐 3,750 帧。

首次运行 MsQuic `full` 时在第 31 个案例（5% 丢包、十订阅端、10 Mbps、关闭 SFrame）提前退出，尚未导出 JSON，原因未确定。随后在独立 Pod 中使用同一镜像完整重跑，36/36 个案例收齐。CSV 仅使用这次完整导出，未在两次运行之间逐项择优。

### 百订阅端与 5% 丢包

取 `full` 中各引擎开启 BBR 与 SFrame、每端 10 Mbps 的单个案例。四者均收到 2,000/2,000 帧。按目标帧率发送 20 帧仅持续 400 毫秒，这组数据反映短时突发负载。`full` 和 `sweep` 的汇总中位数混合了不同负载，比较引擎时应使用相同条件的单个案例。

| 服务端 | 接收 Mbps | P99 毫秒 | 最慢端 P99 毫秒 | ≥1 秒 | 从计划发布起最大毫秒数 |
| --- | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 152.4 | 1,196 | 1,215 | 1,239 | 2,237 |
| MsQuic | 101.3 | 2,130 | 2,489 | 1,707 | 3,567 |
| quiche | 102.3 | 2,192 | 2,379 | 1,670 | 3,600 |
| picoquic | 97.9 | 1,670 | 1,744 | 1,372 | 3,701 |

## 环境与复现

OrbStack Kubernetes，Linux arm64，16 个逻辑 CPU 与 Chrome 测试和构建任务共享。每个案例重建端点、队列和随机数发生器，使用一个中继工作进程。Linux UDP 接收缓冲错误按网络命名空间统计，难以归因到单个进程。镜像基于 LunaCast `362eabe` 加本地改动、MoonQUIC `7a7e132`，策略为 `off`，未包含后续事件轨分类和分片超时反馈修复。

在隔离的[四引擎验证 Pod](../quic-engines.zh-CN.md) 内从 `/src` 运行。严格检查遇到缺帧会返回失败状态。下列命令收集全部套件并保留失败标记。汇总脚本会拒绝缺失的 JSON 和不完整的矩阵。若在宿主机汇总，请将两个目录和八个矩阵 JSON 文件复制到同一目录，再将该目录传给汇总脚本。

```sh
out="$(mktemp -d)"
export LUNACAST_QUIC_MEDIA_POLICY=off
failed=0
moon run scripts/compare_quic_engines.mbtx -- "$out/loss" --loss || failed=1
moon run scripts/compare_quic_engines.mbtx -- "$out/classic" || failed=1
for engine in moonquic msquic quiche picoquic
do
  for suite in full sweep
  do
    scan=0
    [ "$suite" = sweep ] && scan=1
    NETEM_ENGINE="$engine" NETEM_SERVER_CC=bbr NETEM_CC=bbr SEED=20261209 \
      SKIP_BUILD=1 REQUIRE_FULL_DELIVERY=1 SWEEP="$scan" OUT_JSON="$out/$suite-$engine.json" \
      ./scripts/bench_netem_matrix.sh || failed=1
  done
done
python3 scripts/summarize_quic_matrix.py "$out" --csv "$out/media-quic-20261213.csv" \
  --summary "$out/media-quic-groups-20261213.csv" || failed=1
printf "%s\n" "$out"
test "$failed" -eq 0
```

## 最终镜像无损扇出复核

使用包含关键帧反馈修复的镜像另跑 [6 轮 100 订阅端测试](./media-fanout-20261213.csv)，未计入 316 格。单进程与六进程分别收齐 37,500/37,500 帧。每轮以收到的净载位数除以 `elapsed_ms`，三轮接收吞吐中位数分别为 993.64 和 994.43 Mbps。计划发布至接收最大值分别为 357 和 72 毫秒。每端只发 125 帧，不能推断长期容量。

```sh
for seed in 20261209 20261210 20261211; do
  for split in 0 1; do
    NETEM_ENGINE=moonquic NETEM_SERVER_CC=bbr NETEM_CC=bbr PROFILE=clean \
      SUBS=100 MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_SPLIT_RELAY="$split" \
      NETEM_FRAMES=125 SEED="$seed" REQUIRE_FULL_DELIVERY=1 REQUIRE_SUBSECOND=1 \
      OUT_JSON="fanout-$split-$seed.json" ./scripts/bench_netem_matrix.sh
  done
done
```
