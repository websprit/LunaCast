# 在 Chrome 和本地 Kubernetes 中测量媒体恢复

[English](./media-recovery.md) | 简体中文

这套实验先定位视频长时间停顿的环节，再逐项改变策略，检查观看端的收益和代价。各组使用同一 Chrome 版本、镜像、采样时长和种子，并保留失败通话。绘制帧数减少或分辨率降低也可能让 P99 下降。

脚本在 Google Chrome 中打开两个标签页，使用合成媒体，每端发送单层摄像头视频，通过真实 WebTransport 传输 SFrame。UDP 代理对 `netem` 通话双向施加损伤，从建连开始生效。其他 WebTransport 和会议检查独立运行。下文摄像头和修复选项作用于这对测试端，脚本设置的 `LUNACAST_QUIC_MEDIA_POLICY` 则作用于隔离 Pod 内的整个 SFU 进程。

## 准备一次实验

在干净检出的仓库根目录操作。使用宿主机可直连 Pod IP 的本地 OrbStack 集群，安装 MoonBit、Docker、kubectl、Python 3、OpenSSL 和 Google Chrome。若 Chrome 位于其他路径，请设置 `CHROME_BIN`。服务端使用锁定在 `7a7e132` 的 [MoonQUIC fork](https://github.com/websprit/moonquic/commit/7a7e132117b86b7466d4612437c4722e1eaa9266)（[草稿 PR #3](https://github.com/websprit/moonquic/pull/3)）。修改代码后一起重建宿主机工具、Web SDK 和验证镜像。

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
```

| 场景 | 各方向施加的损伤 |
| --- | --- |
| `loss1_rtt30`（默认） | 1% 随机丢包、30 ms RTT、5 ms 抖动，无额外乱序 |
| `loss5_rtt60_reord2`、`loss8_rtt60_reord2`、`loss10_rtt60_reord2`、`loss20_rtt60_reord2` | 分别为 5%、8%、10%、20% 随机丢包，60 ms RTT、8 ms 抖动、2% 乱序 |
| `burst120` | 在 `loss5_rtt60_reord2` 上叠加每 5 秒最后 120 ms 全丢包 |
| `dip384` | 在 `loss5_rtt60_reord2` 上叠加每 10 秒最后 3 秒降至 384 kbit/s，每方向排队上限 12,288 字节，溢出时丢弃新包 |

`--netem-seed` 接受无符号 64 位整数。用多个种子重复并轮换各组顺序。种子固定随机序列，时序和包顺序仍会变化。周期性场景以每个 UDP 来源的首次请求为起点，双向共用起点，队列和随机状态各自独立。带宽下降时，代理先按 UDP 载荷字节计算串行发送耗时，再注入随机丢包，带宽恢复时释放剩余积压。模型模拟独立链路，订阅端之间不争用带宽。

`--sample-seconds` 默认且最少为 5 秒。两个标签页均解码音视频后开始采样，额外保留 1 秒供窗口内发布的帧完成。`--require-output` 要求双向音频平均每秒至少入队 25 次、视频平均每秒至少绘制 10 次，实时回调数和匹配数都要达标。停顿达到 1 秒即失败，包括窗口首尾。音频入队和画布绘制不涵盖音频设备与显示器缓冲。

若建连异常，先查看 `CHROME_NETEM_HANDSHAKE`，再评估播放。显式指定场景后，`--handshake-batches N` 可在通话后追加 N 批建连探测，每批并发 4 个。`--handshake-mode sdk` 使用 SDK，`direct` 每次探测只尝试一次原生 WebTransport 建连，限时 8 秒。探测不发送 MOQT 数据。

### 联合阅读三份追踪

| 参数 | 定位方法 |
| --- | --- |
| `--frame-trace` | 按 LOC 显示时间戳匹配两端。结合提交前的 `queued`、`in_flight` 和准入标志 `admitted`，查看 `written_ms`、`closed_ms`、`input_ms`、`decoded_ms`、`draw_ms`。本地写入和关闭可能早于对端接收完成。保留被拒绝和未绘制的帧。 |
| `--group-trace` | 沿接收页、SFU、发布页追踪关键帧请求，直至接收页收到新 IDR。`request_ok` 仅表示本地完成，另查 SFU 的 `receive`、`enqueue` 或 `reject`。开启 QUIC 追踪后，按请求末字节识别首次发送、重发和检测到的丢包。 |
| `--media-trace` | 用发布端、组号和对象号关联各连接的流编号及接收时间戳。分别查看 `publish → uplink_first → in_first`、`in_last → out_last`、`out_first → tx_first`、`tx_first → downlink_first`、`out_last → wire` 和 `received → draw`。修复帧查看 `publish_to_recovered`。对照 IDR 与首个差分帧。`delta` 汇总也包含首个差分帧。 |

媒体 CSV 的时间以采样起点为零，单位为毫秒。`wire_ms` 表示接收端 SDK 在解密前拿到原轨完整帧，`recovered_ms` 表示修复帧通过认证，`received_ms` 表示考虑人为暂扣后最早可用的副本。关闭修复时 `wire_ms` 等于 `received_ms`，`recovered_ms` 留空。逐帧 CSV 在修复实验中追加这两列。媒体汇总将旧数据的 `out_last_to_received` 与新数据的 `out_last_to_wire` 分开统计。

`--trace-quic` 需要同时启用组追踪或媒体追踪。脚本在本地解析临时 Chrome NetLog，要求受损路径上正好有两条 WebTransport 会话。原始 NetLog 随临时目录一同删除。`uplink_repeat_bytes` 统计重复的 STREAM 字节区间，`uplink_lost_packets` 统计 Chrome 对该流宣告丢失的包。一个包可能携带多个流。MoonQUIC 在构造含 STREAM 的包时记录 `tx_bytes` 和 `tx_repeat_bytes`，不含网络头部，不能证明 UDP 已送达。`tx_last_ms` 可能晚于接收时间。

`drain_ms` 表示已经提交 FIN 且后端报告缓冲字节为零。`expire_ms` 专指阶段三过期策略主动重置流。`drop_ms` 表示其他清理，包括断连清理。这些事件都不能证明画面是否显示。缺失字段留空，组追踪包含采样前的事件。两个汇总脚本都可读取多份 CSV 或 `.gz` 文件，对含 `call` 列的合并文件可用 `--call` 过滤。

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
- `--quic-media-policy priority` 让 SFU 对新数据和重传数据一起排序。控制流与密钥轮换保持 0 级，依次是音频（−1）、视频关键帧（−2）、其他视频（−3）和辅助事件（−4）。每八次调度中有六次优先按级别选择，一次让新数据轮询，一次推进最早的重传，空闲队列让出机会。流控、发包节奏和探测仍然生效。该策略只改变下行调度。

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

### 双人 SFrame 修复实验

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

每行的匹配率、实时视频帧率、载荷码率和画质取两方向较低值，延迟和最大间隔取较高值，停顿次数和修复计数按两方向求和。P99 仅覆盖成功匹配的发布帧。查看长尾时应同时展示分母和实时进度。独立的原生中继对照可参考[四引擎说明](./quic-engines.zh-CN.md)，用 `python3 scripts/summarize_quic_matrix.py RUN_DIR --csv cells.csv --summary groups.csv` 汇总。该脚本读取 `loss/`、`classic/`、`full-<engine>.json` 和 `sweep-<engine>.json`。仅汇总丢包组时加 `--suite loss`。原生验证交付和 Chrome 画布绘制采用不同的测量终点。

恢复基线时，新建通话并设置 `--quic-media-policy off --camera-resolution 720p --video-delivery-ms 500 --camera-fec-pct 0`，省略采集节奏、暂扣、画质和各项追踪参数。若手动配置了 SFU，取消 `LUNACAST_QUIC_MEDIA_POLICY`、`LUNACAST_TRACE_MEDIA` 和 `LUNACAST_TRACE_GROUP_UPDATES` 环境变量，再重启进程。全部实验结束后，只删除上文创建的临时命名空间，保留本地输出目录用于核对。

```sh
kubectl --context orbstack delete namespace "$NS" --wait=false
```
