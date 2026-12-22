# 在 Chrome 和本地 Kubernetes 中测量媒体恢复

[English](./media-recovery.md) | 简体中文

这套实验先定位视频长时间停顿的环节，再逐项改变策略，检查观看端的收益和代价。各组使用同一 Chrome 版本、镜像、采样时长和种子，并保留失败通话。绘制帧数减少或分辨率降低也可能让 P99 下降。

脚本在 Google Chrome 中打开两个标签页，使用合成媒体，每端发送单层摄像头视频，通过真实 WebTransport 传输 SFrame。UDP 代理对 `netem` 通话双向施加损伤，从建连开始生效。其他 WebTransport 和会议检查独立运行。下文摄像头和修复选项作用于这对测试端，脚本设置的 `LUNACAST_QUIC_MEDIA_POLICY` 则作用于隔离 Pod 内的整个 SFU 进程。

## 准备一次实验

在干净检出的仓库根目录操作。使用宿主机可直连 Pod IP 的本地 OrbStack 集群，安装 MoonBit、Docker、kubectl、Python 3、OpenSSL 和 Google Chrome。若 Chrome 位于其他路径，请设置 `CHROME_BIN`。服务端使用锁定在 `f9c8184` 的 [MoonQUIC fork](https://github.com/websprit/moonquic/commit/f9c81842af529d0b64027c311967de975190497e)（[草稿 PR #3](https://github.com/websprit/moonquic/pull/3)）。修改代码后一起重建宿主机工具、Web SDK 和验证镜像。

```sh
git submodule update --init --recursive
moon build --release --target native cmd/lunacast bench/udp_netem_proxy
./scripts/build_web_wasm.sh
NS="lc-media-$(python3 -c 'import secrets; print(secrets.token_hex(5))')"
IMG="lunacast-validation:$NS"
OUT="$(mktemp -d)"
docker --context orbstack build --target validation -t "$IMG" .
kubectl --context orbstack create namespace "$NS"
printf "%s\n" "$OUT"
```

在同一终端中运行后续命令。每次调用都在现有命名空间中创建临时 Pod 和 Secret，正常退出时清理。镜像需要预先存在于本地。各轮使用不同的简短标签，避免个人信息。即使检查失败，也要保存标准输出、错误输出和实际退出码。

```sh
media_trial() {
  local prefix="$OUT/$1" impairment="$2" trial_seed="$3" rc=0
  shift 3
  test ! -e "$prefix.log" && test ! -e "$prefix.exit" || return 2
  python3 -u scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
    --quic-engine moonquic --quic-cc bbr --profile "$impairment" \
    --netem-seed "$trial_seed" --sample-seconds 30 --require-output "$@" \
    >"$prefix.log" 2>&1 || rc=$?
  printf "%s\n" "$rc" >"$prefix.exit"
  printf "%s exit=%s\n" "$prefix" "$rc"
  return "$rc"
}
```

`--quic-cc` 选择服务端拥塞控制算法，省略时使用引擎默认值。检查 `CHROME_NETEM_PROFILE` 中实际生效的服务端引擎和算法。Chrome 自行控制客户端传输。插件镜像见 [QUIC 引擎](./quic-engines.zh-CN.md)。基准脚本仅允许 `moonquic` 使用 `off` 以外的 `--quic-media-policy` 值。实验参数传给 `scripts/bench_chrome_k8s.py`，与 `lunacast` 服务端命令行分开。

## 阶段一 · 定位延迟

先运行不追踪的基线，再用不同的新 CSV 路径复测。追踪会增加 CPU 和磁盘负担，做对照时应保持追踪配置一致。

```sh
media_trial base loss10_rtt60_reord2 20261209
media_trial trace loss10_rtt60_reord2 20261209 \
  --frame-trace "$OUT/frames.csv" --group-trace "$OUT/groups.csv" \
  --media-trace "$OUT/media.csv" --trace-quic
python3 scripts/summarize_chrome_groups.py "$OUT/groups.csv"
python3 scripts/summarize_chrome_media.py "$OUT/media.csv"
python3 scripts/summarize_chrome_media.py --directions "$OUT/media.csv" > "$OUT/directions.csv"
```

| 场景 | 各方向施加的损伤 |
| --- | --- |
| `loss1_rtt30`（默认） | 1% 随机丢包、30 ms RTT、5 ms 抖动，无额外乱序 |
| `loss5_rtt60_reord2`、`loss8_rtt60_reord2`、`loss10_rtt60_reord2`、`loss20_rtt60_reord2` | 分别为 5%、8%、10%、20% 随机丢包，60 ms RTT、8 ms 抖动、2% 乱序 |
| `burst120` | 在 `loss5_rtt60_reord2` 上叠加每 5 秒最后 120 ms 全丢包 |
| `dip384` | 在 `loss5_rtt60_reord2` 上叠加每 10 秒最后 3 秒降至 384 kbit/s，每方向排队上限 12,288 字节，溢出时丢弃新包 |

`--netem-seed` 接受无符号 64 位整数。用多个种子重复并轮换各组顺序。种子固定随机序列，时序和包顺序仍会变化。周期性场景以每个 UDP 来源的首次请求为起点，双向共用起点，队列和随机状态各自独立。带宽下降时，代理先按 UDP 载荷字节计算串行发送耗时，再注入随机丢包，带宽恢复时释放剩余积压。模型模拟独立链路，订阅端之间不争用带宽。

`--sample-seconds` 默认且最少为 5 秒。两个标签页均解码音视频后开始采样，额外保留 1 秒供窗口内发布的帧完成。`--require-output` 要求双向音频平均每秒至少入队 25 次、视频平均每秒至少绘制 10 次，实时回调数和匹配数都要达标。停顿达到 1 秒即失败，包括窗口首尾。音频入队和画布绘制不涵盖音频设备与显示器缓冲。

若建连异常，先查看 `CHROME_NETEM_HANDSHAKE`，再评估播放质量。显式指定场景后，`--handshake-batches N` 可在通话后追加 N 批建连探测，每批并发 4 个。`--handshake-mode sdk` 使用 SDK，`direct` 每次探测只尝试一次原生 WebTransport 建连，限时 8 秒。探测不发送 MOQT 数据。

### 联合阅读三份追踪

| 参数 | 定位方法 |
| --- | --- |
| `--frame-trace` | 按 LOC 显示时间戳匹配两端。结合提交前的 `queued`、`in_flight` 和准入标志 `admitted`，查看 `written_ms`、`closed_ms`、`input_ms`、`decoded_ms`、`draw_ms`。本地写入和关闭可能早于对端接收完成。保留被拒绝和未绘制的帧。 |
| `--group-trace` | 沿接收页、SFU、发布页追踪关键帧请求，直至接收页收到新 IDR。`request_ok` 仅表示本地完成，另查 SFU 的 `receive`、`enqueue` 或 `reject`。开启 QUIC 追踪后，按请求末字节识别首次发送、重发和检测到的丢包。 加密媒体预热超时时，以最后一次启动快照为零点，尽量保留浏览器和 SFU 事件供排查。该轮不产生性能样本。 |
| `--media-trace` | 用发布端、组号和对象号关联各连接的流编号及接收时间戳。分别查看 `publish → uplink_first → in_first`、`in_last → out_last`、`out_first → tx_first`、`tx_first → downlink_first`、`out_last → wire` 和 `received → draw`。修复帧查看 `publish_to_recovered`。对照 IDR 与首个差分帧。`delta` 汇总也包含首个差分帧。 |

实时摄像头开流被拒时，参考帧会优先使用备用流，没有备用流就立即再申请一次。重试仍失败则请求 IDR。逐帧记录跟踪首次开流，重试成功后仍可能看到 `error=1` 和空白的 `opened_ms`。请用 `received_ms` 和 `draw_ms` 核对交付。排查额度不足时，在同一个 Chrome QUIC 会话中对照单向流的 `STREAMS_BLOCKED` 和下一次 `MAX_STREAMS`。参见[开流诊断与实测](./benchmarks/stream-open-20261214.zh-CN.md)。

媒体 CSV 的时间以采样起点为零，单位为毫秒。`wire_ms` 表示接收端 SDK 在解密前拿到原轨完整帧，`recovered_ms` 表示修复帧通过认证，`received_ms` 表示考虑人为暂扣后最早可用的副本。关闭修复时 `wire_ms` 等于 `received_ms`，`recovered_ms` 留空。逐帧 CSV 在修复实验中追加这两列。媒体汇总将旧数据的 `out_last_to_received` 与新数据的 `out_last_to_wire` 分开统计。

`--trace-quic` 需要同时启用组追踪或媒体追踪。脚本在本地解析临时 Chrome NetLog，要求受损路径上正好有两条 WebTransport 会话。原始 NetLog 随临时目录一同删除。`uplink_repeat_bytes` 统计重复的 STREAM 字节区间，`uplink_lost_packets` 统计 Chrome 对该流宣告丢失的包。一个包可能携带多个流。MoonQUIC 在构造含 STREAM 的包时记录 `tx_bytes` 和 `tx_repeat_bytes`，不含网络头部，不能证明 UDP 已送达。`tx_last_ms` 可能晚于接收时间。

`drain_ms` 表示已经提交 FIN 且后端报告缓冲字节为零。`expire_ms` 专指阶段三过期策略主动重置流。`drop_ms` 表示其他清理，包括断连清理。这些事件都不能证明画面是否显示。缺失字段留空，组追踪包含采样前的事件。两个汇总脚本都可读取多份 CSV 或 `.gz` 文件，对含 `call` 列的合并文件可用 `--call` 过滤。

`--directions` 为每份媒体追踪输出一行。文件名应唯一，每份文件只选一场通话。分段 P99 合并两端发布的数据，通话汇总表则取两个标签页中较高的 P99。对绘制耗时超过 350 毫秒的帧，`slow_early` 表示 350 毫秒内已有副本可用，`slow_repair` 表示首个可用的副本是超过 350 毫秒才到的补帧。若 350 毫秒后原件先到，`slow_up`、`slow_sfu`、`slow_down` 分别表示 `publish → in_last`、`in_last → out_last`、`out_last → wire` 中的最长段。并列与无法判定的情况另计。分段可帮助定位延迟，其中也包含浏览器处理时间，无法单独证明卡顿原因。

查看中位数、最近秩 P99 或最大值前，先核对各阶段的匹配数。接收和转发可能重叠，各段的样本也有区别，不能把分段分位数相加。保持 Chrome 与 Pod 时钟同步。追踪失败时，检查已落盘的部分 CSV、镜像版本和 Pod 日志留存。会话缺失、编号歧义或日志截断都可能导致关联失败。原始日志和 NetLog 应仅在本地保管。

## 阶段二 · 验证摄像头自适应和发送优先级

```sh
media_trial fixed dip384 20261210 --measure-quality
media_trial adaptive dip384 20261210 --measure-quality --camera-resolution adaptive
media_trial ramp dip384 20261210 --measure-quality --camera-resolution adaptive-ramp
media_trial paced dip384 20261210 --measure-quality --camera-pacing
media_trial priority loss10_rtt60_reord2 20261209 --quic-media-policy priority
```

前四轮以 `fixed` 为对照，`priority` 与 `base` 对照。换新标签在 `burst120` 和持续丢包场景复测。需要观察多个周期的恢复时，延长采样时间。

- `--camera-resolution` 可将编码分辨率固定为 `720p`（默认）、`540p` 或 `360p`，保持采集方式和轨道标识不变。`adaptive` 从 720p 起步，`adaptive-ramp` 从 360p 和目标码率的八分之一起步。两者都在持续受压或恢复后，按关键帧边界在 720p、540p、360p 和 270p 间逐级调节。应同时查看解码尺寸、视频载荷码率和实时帧率。会议页的 Video Quality 可选 Adaptive Single Layer。WebSocket 回退时仍会慢启动，但读不到 WebTransport 写入积压。
- `--camera-pacing` 根据本地 WebTransport 待完成字节和近期写入完成速度，拉开 IDR 之后几次采集的间隔。必要时可在编码前跳过一次原始采集。本地占用率仅反映压力，网络发包节奏仍由 QUIC 控制。
- `--measure-quality` 对编码器输入抽样，按时间戳与解码帧配对，在 320×180 亮度网格上比较。两页通过内存中的 BroadcastChannel 交换参考样本。PSNR 基于合并后的均方误差，SSIM 按局部块计算。报告分数时同时给出匹配样本数和参考样本数。缺帧、停顿、原分辨率细节及主观画质需要另行评估。
- `--quic-media-policy priority` 让 SFU 对新数据和重传数据一起排序。控制流与密钥轮换保持 0 级，依次是音频（−1）、关键帧（−2）、已订阅的房间轨道 `events-lc-idr-v1` 或 `events-lc-idr-v2` 上的对象 0（−3）、请求的摄像头补帧（−4）、基础视频层（−5）、T1（−6）、更高层（−7）和其他辅助事件（−8）。每八次调度中有六次优先按级别选择，一次让新数据轮询，一次推进最早的重传，空闲队列让出机会。流控、发包节奏和探测仍然生效。该策略只改变下行调度。
- `--quic-media-policy keyframe` 让新关键帧与校验片同为 −3 级。独立关键帧流首次打包 FIN 后，下一轮媒体调度将仍有未确认字节的当前关键帧提到 −2 级。被替代后降到 −5 级，不启用过期丢弃。配合 `--media-trace` 查看 `CHROME_NETEM_IDR_PRIORITY`。`retry` 表示提权期间观察到的重复发送，含探测。首次 FIN 至下一轮调度间的重传可能仍使用初始优先级。

### 区分关闭通知延迟与真实断流

```sh
media_trial fin980 loss20_rtt60_reord2 20261220 --camera-resolution adaptive-ramp --repair-ms 100 --key-recovery adaptive --measure-quality --uplink-close-ms 980 --frame-trace "$OUT/fin980.csv"
media_trial drop250 burst250 20261217 --camera-resolution adaptive-ramp --repair-ms 100 --key-recovery adaptive --measure-quality --frame-trace "$OUT/drop250.csv"
python3 scripts/summarize_chrome_trials.py "$OUT/fin980.log" "$OUT/drop250.log" --csv "$OUT/uplink.csv"
```

仅在测试页启用 `--uplink-close-ms 660` 或 `980`。采样开始 1,750 毫秒后，每 5 秒设一个指定长度的窗口。窗口内开始关闭的媒体流，其成功通知最早在窗口末尾交给 SDK。真实写入、发起关闭及错误通知不延迟，逐帧 `closed_ms` 记录浏览器的原始完成时间。另用 `burst250`、`burst420` 在双向 20% 随机丢包、60 毫秒 RTT、8 毫秒抖动和 2% 乱序的基础上，每 6 秒全丢包 250 或 420 毫秒。分开测试两种机制。

`video_publish_gap_max_ms` 是两端调用视频发布接口的最大间隔，含采样两端边界。注入时另查 `uplink_write_gap_max_ms`，按完整视频写入本地 WebTransport 的完成时间排序。两项均须低于 320 毫秒。两端都要实际推迟关闭通知，且在通知待交付期间达到 25 个在途操作、至少获准一次暂停中的摄像头探测。汇总表对 `uplink_held` 和 `uplink_probes` 求和，对 `uplink_peak` 取最大值。获准采集、写入、对端绘制分别统计。见[上行对照实测](./benchmarks/uplink-20261213.zh-CN.md)。

## 阶段三 · 清理过期差分帧并验证加密修复

```sh
media_trial expire loss10_rtt60_reord2 20261209 --quic-media-policy expire
media_trial both loss10_rtt60_reord2 20261209 --quic-media-policy both
media_trial no_timeout loss10_rtt60_reord2 20261209 --quic-media-policy expire --video-delivery-ms 0
media_trial expire_trace loss10_rtt60_reord2 20261209 --quic-media-policy expire \
  --frame-trace "$OUT/expire-frames.csv" --group-trace "$OUT/expire-groups.csv" \
  --media-trace "$OUT/expire.csv" --trace-quic
python3 scripts/summarize_chrome_media.py "$OUT/expire.csv"
```

`expire` 使用当前视频订阅的交付时限，从对象到达中继时开始计时。`--video-delivery-ms` 范围为 0–60000 毫秒，默认 500，设为 0 关闭该时限。修改时限也会影响普通队列过期行为。先在相同时限下比较 `off`、`priority`、`expire` 和 `both`。`both` 同时开启优先级和过期清理。

额外重置仅针对已完整提交的单对象流，视频帧需明确标记为依赖帧，对象号非零，且已提交 FIN、仍有未确认字节。还要求交付时限已过，且该订阅的发送调度器已经送出更新组的关键帧。接收端可能仍在等待该关键帧。该策略不清理音频、关键帧、未标记帧或多对象共享流。对照 `expire_ms`、重复字节数、绘制覆盖率和停顿再判断收益。

SFU 还会处理另一种超时。如果已经转发当前独立基础层关键帧的首片，接收后续分片时触发订阅端的显式交付超时并重置该组，SFU 会通过已有的 `NEW_GROUP_REQUEST` 请求下一组。多个订阅端的请求按发布轨合并，每轨 500 毫秒内最多一次。较新的组已到达、发布者不支持动态分组或该帧已完整时不触发。此保护独立于 MoonQUIC 的实验策略，`off` 保留该保护。

## 阶段四 · 缺失参考帧的恢复

### 按需补取一个对象

```sh
media_trial ramp_no_fetch loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority
media_trial fetch loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority --repair-ms 100 --key-recovery off
media_trial isolated loss1_rtt30 20261218 --camera-resolution adaptive-ramp --repair-ms 100 \
  --key-recovery adaptive --repair-hold isolated --frame-trace "$OUT/isolated.csv"
media_trial cache loss1_rtt30 20261218 --camera-resolution adaptive-ramp --repair-ms 100 \
  --repair-hold subscriber --media-trace "$OUT/cache.csv"
media_trial origin loss1_rtt30 20261218 --camera-resolution adaptive-ramp --repair-ms 100 \
  --repair-hold publisher --media-trace "$OUT/origin.csv"
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
  --quic-cc bbr --quic-media-policy priority --repair-fanout
```

复现会议大厅档位时，使用 `--camera-resolution adaptive-ramp --repair-ms 100`，再设置 `--key-recovery`。`adaptive-repair` 对应 `full`，`adaptive-fetch` 对应 `adaptive`，`adaptive-sliding` 对应 `sliding`，`adaptive-idr` 对应 `idr`。两端都应使用 SFrame 和 WebTransport 并选择相同档位。普通会议默认关闭补帧。基准脚本中，省略 `--repair-ms` 可验证普通自适应恢复，加上 `--repair-ms 100 --key-recovery off` 可复现原先仅用 FETCH 的方案。固定计时需要同组两个已认证的后续帧。三个自适应计时档位等满基础间隔后，一张已认证、有调度时间且紧邻缺口的后续帧也能触发请求。前提是本地压力低、没有更新的组、同轨近期没有慢响应或低收益补帧。基础等待时间可设为 40–240 毫秒。

SFU 在常规 FETCH 鉴权后优先读取缓存。同一发布者、轨道和对象的缓存未命中请求，可在剩余期限至少 400 毫秒时合并，最多 32 个订阅端。发布端保留最多 64 个原始密文，每个不超过 16 KiB，最长 1 秒。发布端补发额度为已接纳视频密文的 10%，积累上限为 32 KiB。这个限制不包括 SFU 缓存命中、协议开销和重传。接收端最多同时保留 8 个请求，每个请求的等待上限为 500 毫秒。单轨最短间隔为 400 毫秒，依据实测响应时间与超时次数延长至最多 1,600 毫秒。SFU 每条接收连接每秒最多接纳 16 个补帧请求，同时最多保留 16 条待确认的响应流。单独停止一条响应流即可释放其排队的载荷，其他订阅端不受影响。

`CHROME_NETEM_REPAIR` 区分收到响应、认证成功、迟到和去重。对照同一时间戳的 `decoded_ms` 与 `draw_ms` 判断是否真正恢复。每个注入方向将 P5 原件延迟 843 毫秒。订阅端在看到原件后暂扣，发布端在交给 WebTransport 前暂扣。带媒体追踪时检查 `CHROME_NETEM_FETCH_PATHS`。单独运行的 `--repair-fanout` 使用直连 WebTransport，一发三收，另将回源数据流延迟 60 毫秒来验证合并。该场景不施加随机丢包。使用 `--repair-fanout adaptive` 可在相同条件下验证自适应 FETCH 时机。加上 `--repair-fanout idr --quic-media-policy keyframe` 可独立验证三名只接收音视频的订阅者均对同一张关键帧发回有效回执。

用 `--repair-hold isolated` 验证单后续帧补取。接收端扣住原始 P5 共 843 毫秒。最初 340 毫秒仅允许同组 P6 继续通过，暂存 P7 及更后的差分帧。两端都须在期限和实际放行之前，通过一次单后续帧 FETCH 补回 P5、解码 P5 并绘制 P6，且原始 P5 放行后须被识别为重复帧。`CHROME_NETEM_ISOLATED` 以原始 P5 到达为零点记录各阶段毫秒数。

可另测 `--repair-ms 100 --refresh-ms 200`，缺口持续时提前请求下一组。显式正值会覆盖自动计时。设为零或省略该参数时，仅自适应 FETCH 和滑动校验档位增加自动提前请求。对同一目标组，发布端可合并编码中或刚接纳的重复请求。在 `--key-recovery off` 或 `selective` 下，发送槽位占用达到 17/32 时，可将请求刷新时的编码目标短暂降至 70%，最低 64 kbit/s，持续 250 毫秒。编码器实际输出大小仍可能波动。

用 `python3 scripts/summarize_chrome_media.py --frames "$OUT"/frames*.csv` 分析按发布顺序记录的逐帧追踪。每个文件保存一次通话，或用 `call` 列区分。脚本统计绘制超过 350 毫秒的帧，其中在 350 毫秒内已有可用副本的帧，以及原件到达前已解码的补帧和同组已绘制的后续帧。缺少原件时间戳时不推断提前量。重叠窗口内的后续帧只计一次。

### 对比关键帧保护、自适应 FETCH 与滑动窗口 FEC

```sh
for variant in off selective budget full adaptive sliding idr
do
  media_trial "idr_$variant" loss20_rtt60_reord2 20261217 --camera-resolution adaptive-ramp \
    --repair-ms 100 --key-recovery "$variant" --measure-quality --frame-trace "$OUT/frames-$variant.csv"
done
for shards in 1 2
do
  media_trial "tail_$shards" loss1_rtt30 20261218 --camera-resolution adaptive-ramp \
    --repair-ms 100 --key-recovery full --key-hold "$shards" --frame-trace "$OUT/tail-$shards.csv"
done
media_trial tail_3 loss1_rtt30 20261243 --camera-resolution adaptive-ramp --repair-ms 100 \
  --key-recovery idr --key-hold 3 --quic-media-policy keyframe --frame-trace "$OUT/tail-3.csv"
```

`sliding` 和 `idr` 分别以 `adaptive` 为对照。所有档位均保留原始视频轨。测试时保持 SFU 策略相同，另用 `--quic-media-policy priority` 或 `both` 复测下行排序。请将 `--camera-fec-pct` 和时间分层实验分开运行。

以下 11/32 和 17/32 等阈值为负载比例。实时摄像头正在预开或持有备用流时，按 31 个可用基础名额计算比例。只有实际发送中的流计入分子。

| `--key-recovery` | 相对前一档增加的行为 |
| --- | --- |
| `off`（脚本默认） | 仅使用 `--repair-ms` 指定的原有 FETCH 机制。 |
| `selective` | 若已有新组帧在等待、本地发送槽位占用达到 17/32，或预计补帧不能赶上最早到期的后续帧，则跳过请求。同轨连续三次请求未使补帧提交解码时，可为原件额外等待 20–45 毫秒。原件通过认证或新关键帧提交解码后，取消过时请求。发布端优先发送关键帧，积压严重时不处理回源补帧。启用选择性 FETCH 时，发布端 WebTransport 依次优先发送音频、关键帧、关键帧校验、补帧响应、可选的滑动窗口校验和普通差分帧。服务端下行的优先级开关独立配置。 |
| `budget` | 编码前根据待写字节、近期写入完成速率及上一个关键帧大小，估算能否在 320 毫秒内写完。压力较小时保留 85%–100% 的目标码率。槽位占用达到 11/32 或预计积压达到 160 毫秒时，关键帧目标码率调至当前值的 75%–90%，持续 125 毫秒。达到 17/32 或 260 毫秒时调至 50%–70%，持续 250 毫秒。下限为 64 kbit/s。编码器实际输出大小仍可能波动。 |
| `full` | 编码后按关键帧实际大小与 420 毫秒内的预计剩余写入能力，最多发送两片校验。源分片至少四片时才允许发送第二片。繁忙时最多一片，严重积压时不发送。接收端只靠原始视频轨也能正常播放。 |
| `adaptive` | 将初始 FETCH 等待阈值提前或推后最多 40 毫秒，限制在 40–240 毫秒内。只统计补上当前缺口后可立即解码的连续后续帧，并考虑近期 FETCH 往返时间、绘制与参考帧期限。槽位占用达到 11/32、近期发生超时或紧随缺口的连续帧少于两帧时，可多等一会儿原件。原有退避和刷新时机仍然生效。 |
| `sliding` | 对连续四个差分帧组成的重叠窗口增加单独加密的异或校验，保留自适应 FETCH 和关键帧校验。 |
| `idr` | 保留自适应 FETCH，改用 v2 关键帧校验和加密回执，不开启差分帧窗口。 |

**v1** 关键帧校验只保护大于 720 字节且不超过 16 KiB 的摄像头关键帧密文。按每片最多 720 字节均分，在 GF(256) 上计算 P（异或）和 Q（加权异或）。每片校验和元数据单独通过 SFrame 保护，使用 `events-lc-idr-v1` 时间线的独立流。按发送端累计，含 Base64 的 JSON 记录字节数不超过已接纳摄像头密文字节数的 8%，可积累额度上限为 2,400 字节。这里不含协议开销、重传和另计的 FETCH 流量。

WebTransport 按序交付原件，接收端只能看到缺口之前的连续前缀。若已有可读的 SFrame 头且只缺最后一片，P 或 Q 任一片即可补齐。若缺最后两片则两者都需要。更早的缺口可能遮住更多数据，仍需等待原件或刷新。接收端同时保留最多 32 个候选，每个最多 600 毫秒。重建密文仍需通过视频认证和防重放检查。

**v2** 同样只保护 721–16,384 字节的密文，通过 `events-lc-idr-v2` 传送校验片。每张关键帧在 720、512、384 字节三种上限下分别均分密文，按剩余写入能力和可支配额度选择能覆盖最长帧尾的方案。校验预算仍为 8%，最多积累 3,600 字节。每个事件最多 1,200 字节。第三条校验式 R 在 GF(256) 上为第 i 片赋予 2^(2i) 的权重。三条校验式可恢复最多三片，缺少可读前缀时仍需等待原件。按 `keyNarrow`、`thirdSent` 和 `recoveredThree` 分别检查窄片选择、实际第三片发送和三片恢复。

**确认反馈** 使用单独的 `events-lc-idr-ack-v1` 加密轨。发送端核对发布者、轨道、组、密钥编号与计数器，每个订阅者只计一次。只采纳发布后 2 秒内到达的回执。确认耗时超过 450 毫秒时，根据耗时、密文大小和当前压力，下一张关键帧的目标码率最多再降低 15%（繁忙时 25%）。保持 64 kbit/s 下限，多个有效样本只取调节幅度最大的一个，用一次即清除，收到后 2.5 秒过期。WebCodecs 决定最终字节数。`ackDelayMs / ackReceived` 是含回程的平均确认耗时，单向到达和绘制耗时请查逐帧追踪。`ackBytes` 单独统计。回执拥塞或未授权时继续使用本地预算。`ackSkipped` 统计跳过的回执处理，`keyOversized` 统计超出校验大小上限的关键帧。

`CHROME_NETEM_KEY` 按整场通话累计，包含预热阶段。`keyParityZero/One/Two/Three` 是编码后允许的校验片数分布，实际发送请看 `paritySent`。`recovered` 计入已通过认证的关键帧。`CHROME_NETEM_REPAIR` 按采样区间统计，`useful` 计入已提交解码的补帧，`lowYieldSkipped` 包含推迟后仍可能发出的请求。判断是否提前绘制仍需核对同一帧的时间戳。

`--key-hold 1`、`2` 或仅限 `idr` 的 `3` 将两端各一张符合条件的关键帧尾部暂扣 843 毫秒。用 `CHROME_NETEM_KEY_HOLD` 核对同一时间戳的认证、解码和绘制是否都在尾部放行前完成，并确认原件到达后被去重。此项与 `--repair-hold` 互斥。功能注入和自然丢包分别统计，见[关键帧恢复对照测试](./benchmarks/keyframe-recovery-20261213.zh-CN.md)。

### 解读自适应 FETCH 与滑动窗口 FEC 指标

保持基础等待时间一致，对比 `adaptive` 和 `full`。若要增加等待时间较短的固定对照组，可用 `--repair-ms 80 --key-recovery full`。`CHROME_NETEM_REPAIR` 中的 `adaptiveEarly` 统计早于基础等待时间发出的请求，`adaptiveDeferred` 统计按更晚阈值发出的请求。两者都只计已接纳的请求。用 `adaptive` 配合 `--repair-hold` 单独验证 FETCH，脚本禁止将该注入与 `sliding` 合用。

`singleSuccessor` 统计仅有一张后续帧时已接纳的 FETCH。`multiRefresh` 与 `referenceRefresh` 分别统计连续缺帧和单个缺口下通过单轨限速的自动刷新请求。`earlyRefresh` 包括被限速拦下的尝试。可用 `--group-trace` 核对请求发送与到达。详见[参考帧恢复实测](./benchmarks/adaptive-reference-20261213.zh-CN.md)中的匹配率与绘制延迟。

对比 `sliding` 和 `adaptive`。每个 `events-lc-slide-v1` 校验式覆盖同一组、同一密钥下连续四个摄像头差分帧，每帧密文最多 2,900 字节，首尾时间跨度不超过 320 毫秒。候选窗口每次前进两个对象，例如 P1–P4 和 P3–P6。三个已认证的源帧和校验式可重建缺失的密文。重建帧通过视频认证后才能参与另一窗口的恢复。源帧和校验式的有效期为 600 毫秒，参考帧期限可能更早到期。

发送端积攒够两个相近大小的事件额度后才开始一对窗口。待发关键帧优先。发送槽位占用达到 11/32 时暂停开启新的一对窗口，达到 17/32 时连已开始配对的第二个事件也跳过。含 Base64 的完整 JSON 事件最多 4,096 字节，可积累额度上限为 8,192 字节。滑动窗口校验单独占用最多 8% 的已接纳摄像头密文字节数，分母包括关键帧。关键帧校验、FETCH、协议封装和重传均另计。

`CHROME_NETEM_SLIDING` 统计整场通话，包含预热。用 `paritySent`、`overlappingSent`、`pressureSkipped` 和 `budgetSkipped` 检查实际覆盖情况。将认证恢复数 `recovered` 与 `decodedBeforeWire`、`drawnBeforeWire` 对照。后两项需要完整原件的到达时间戳。还应一并比较绘制匹配率、画面间隔、P99 与画质。

### 原有四帧异或（v2）与时间分层

```sh
media_trial xor loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority --camera-fec-pct 25 --camera-fec-window 4
media_trial xor_p5 loss1_rtt30 20261218 --camera-resolution adaptive-ramp \
  --camera-fec-pct 25 --camera-fec-window 4 --camera-fec-hold p5
media_trial layers loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority --temporal-layers 3
```

`--camera-fec-window 4` 选择 `events-lc-fec-v2-w4-<pct>`。从 P2 开始，保护同组同密钥下连续四个差分帧，跨度不超过 320 毫秒。有一个缺失时用其余三个和校验式重建。额度不足时窗口滑动，成功后从下一帧重新积累。发送槽位占用达到 11/32 时将校验事件频率上限减半，达到 17/32 时暂停。用 `p5` 验证这个窗口。此项 v2 实验与 FETCH 分开运行。

`--temporal-layers 2` 或 `3` 要求两端支持对应的 H.264 WebCodecs 时间层。SFU 用 LOC 时间层号调度。只有 SFrame 内的依赖信息与已提交的解码链吻合，接收端才可在等待 175 毫秒后跳过缺失的增强帧。对照 `CHROME_NETEM_TEMPORAL`、绘制覆盖率、帧率和画质。两种实验都限于加密双人测试，普通会议不启用。

### 关键帧与首个差分帧的双人 SFrame 修复实验（v1）

```sh
media_trial fec_base loss5_rtt60_reord2 20261211 --measure-quality
media_trial fec loss5_rtt60_reord2 20261211 --measure-quality --camera-fec-pct 25
media_trial hold_key loss1_rtt30 20261211 --camera-fec-pct 25 --camera-fec-hold key \
  --frame-trace "$OUT/hold-key.csv" --media-trace "$OUT/hold-key-media.csv"
media_trial hold_delta loss1_rtt30 20261211 --camera-fec-pct 25 --camera-fec-hold delta \
  --frame-trace "$OUT/hold-delta.csv" --media-trace "$OUT/hold-delta-media.csv"
```

`--camera-fec-pct` 仅用于 `netem` 加密 WebTransport 房间中 `sender1` 与 `sender2` 的 `single720` 双人测试。默认 0（关闭），两端需设置相同的 1–25% 预算。SFU 接受本端音视频发布且对端音视频通过认证后，各端发布 `events-lc-fec-v1-<pct>`。房间目录同时列出两端匹配的修复轨后才启用修复。实验不涵盖普通会议室、音频修复、Simulcast 或 WSS。

每组最多用一条异或校验式保护关键帧和首个差分帧（对象 0 和 1），输入为两帧原始 SFrame 密文。两者须使用同一密钥标识，各不超过 16 KiB，时间戳递增且间隔不超过 320 毫秒。校验式和元数据通过独立的 SFrame 类型认证，在 MSF 事件时间线上传输。收到一个通过认证的原帧及校验式后，才能重建另一帧。两个原帧同时缺失时需继续等待。重建密文仍须通过常规视频认证和防重放检查。接收端最多缓存八组，每组可用于修复的期限为 2 秒。

发送端按获准发送的视频密文字节积累额度，扣费依据是含 Base64 的完整序列化 JSON 事件，最多积累一个 24 KiB 事件的额度。就绪后，摄像头将当前目标码率乘以 `100 / (100 + pct)`，下限为 64 kbit/s。写入繁忙、额度不足或帧过大都可能跳过保护。逐发送端检查 `100 × lifetimeParityBytes ≤ pct × lifetimeVideoBytes`。此限制不含传输封装和重传。两次快照的差值包含收尾阶段，也可能消耗采样前积累的额度。

检查两端的 `CHROME_NETEM_FEC`。每端都必须就绪，在统计区间内收到校验数据，无效修复数为零且未超预算。自然丢包实验可能收到校验数据却没有发生修复。可靠传输的校验数据可能晚于原帧到达，仍会消耗带宽。修复计数表示帧已通过认证，仍可能错过播放。与未启用修复的对照组比较覆盖率、停顿、画质和载荷码率。

`--camera-fec-hold key` 或 `delta` 要求正数预算。各端在观察到原轨帧之后、认证之前暂扣该帧，修复成功或 1,200 毫秒定时器到期后释放。注入测试要求两端的 `heldRecovered` 和 `duplicates` 均为正。修复成功后可去重完全一致的原帧，密文不同仍须走正常校验。注入仅用于功能验证，结果应与自然丢包和性能对照分开报告。

## 核对失败并恢复基线

```sh
python3 scripts/summarize_chrome_trials.py --csv "$OUT/trials.csv" "$OUT"/*.log
```

汇总器读取每个指定的 `.log` 和同名 `.exit`。需要记录缺失日志时，显式传入计划中的各个路径。输出文件须为新文件。`strict_ok` 要求端到端检查完整通过、两端首次建连成功、严格输出达标、所选实验检查通过且退出码为 0。`output_ok` 只检查播放。汇总命令成功退出后，仍需逐轮查看 `result`。保留失败行和缺测空值。混用旧日志时检查 `defaults_used`。

将 `video_drawn_before_350ms_pct` 与 P99 一起看。每个方向以采样期内全部发布的视频帧为分母，统计从发布到绘制严格小于 350 毫秒的比例，取两方向中较低值。判定使用未舍入时间，包含采样期结束后一秒排空期内绘制的样本。迟到、缺失和仅解码的帧都保留在分母中。两个方向都缺少该计数的旧报告留空，只有一个方向提供计数的报告判为无效。

每行的匹配率、实时视频帧率、载荷码率和画质取两方向较低值，延迟和最大间隔取较高值，停顿次数和修复计数按两方向求和。P99 仅覆盖成功匹配的发布帧。查看长尾时应同时展示分母和实时进度。独立的原生中继对照可参考[四引擎说明](./quic-engines.zh-CN.md)，用 `python3 scripts/summarize_quic_matrix.py RUN_DIR --csv cells.csv --summary groups.csv` 汇总。该脚本读取 `loss/`、`classic/`、`full-<engine>.json` 和 `sweep-<engine>.json`。仅汇总丢包组时加 `--suite loss`。原生验证交付和 Chrome 画布绘制采用不同的测量终点。

恢复基线时，新建通话并设置 `--quic-media-policy off --camera-resolution 720p --video-delivery-ms 500 --camera-fec-pct 0 --repair-ms 0 --key-recovery off`，省略采集节奏、暂扣、画质和各项追踪参数。若手动配置了 SFU，取消 `LUNACAST_QUIC_MEDIA_POLICY`、`LUNACAST_TRACE_MEDIA` 和 `LUNACAST_TRACE_GROUP_UPDATES` 环境变量，再重启进程。全部实验结束后，只删除上文创建的临时命名空间，保留本地输出目录用于核对。

```sh
kubectl --context orbstack delete namespace "$NS" --wait=false
```
