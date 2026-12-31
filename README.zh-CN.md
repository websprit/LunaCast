# LunaCast

[![CI](https://github.com/websprit/LunaCast/actions/workflows/ci.yml/badge.svg)](https://github.com/websprit/LunaCast/actions/workflows/ci.yml)
[![Mooncakes](https://img.shields.io/badge/mooncakes.io-websprit%2Flunacast-0ea5e9)](https://mooncakes.io/docs/websprit/lunacast)
[![Live Playground](https://img.shields.io/badge/Wasm--GC-Live_Playground-22c55e)](https://websprit.github.io/LunaCast/)
[![License](https://img.shields.io/badge/license-Apache--2.0-blue)](https://github.com/websprit/LunaCast/blob/main/LICENSE)

[English](./README.md) | 简体中文

**LunaCast** 是用 [MoonBit](https://www.moonbitlang.com/) 编写的 Media over QUIC 中继和选择性转发单元（SFU）。Sans-I/O 协议核心可在 Native 和 Wasm-GC 上运行。服务端按名称分发音频、视频和数据轨道，适用于多人会议、直播和实时应用。

> **LunaCast 源码 `v0.2.15`** · [在线体验](https://websprit.github.io/LunaCast/) · [本机 CLI 验证](#在本机发布和接收一条轨道) · [MoonBit 库示例](#在项目中使用-lunacast) · [OCI 会议（需邀请）](#实机示例--oci-双节点级联会议) · [下载](https://github.com/websprit/LunaCast/releases/latest)
>
> **在线体验无需邀请。** 用支持 WebCodecs 的浏览器打开体验页，观察“视频 发送 / 接收”计数。勾选“模拟中继拥塞”，中继只转发视频关键帧，接收计数会增长得更慢。取消勾选即可恢复流畅播放。两个 MoonBit Wasm-GC 客户端都在浏览器内收发合成画面。

**[0.2.15 发布时的 Linux CI](https://github.com/websprit/LunaCast/actions/runs/52539961074)** 通过了 1,722 项 Native 测试和 456 项 Wasm-GC 测试。30 个自有包的 Native 整体行覆盖率为 **96.76%**。

下游工具 [moqa-inspect 0.1.1](https://mooncakes.io/docs/websprit/moqa_inspect@0.1.1) 使用 LunaCast 0.2.15 检查 `.moqa` 录制文件。它的[集成测试](https://github.com/websprit/moqa-inspect/actions/runs/52549102863)读取真实录制文件、拒绝被截断的副本，并定位文件中超过 4 GiB 处损坏的长度字段。

## 在本机发布和接收一条轨道

在 Linux 或 macOS 上准备 [MoonBit](https://www.moonbitlang.com/download/)（`moonc` 1.0.0-rc3 或更新版本）、C 编译器、Git、Bash、Python 3 和 `shasum`。

**构建需要仓库指定版本的 MoonQUIC 子模块。** 如果克隆时没有加 `--recurse-submodules`，或 MoonBit 提示找不到 `vendor/moonquic`，请在仓库根目录执行 `git submodule update --init --recursive`，再从 `moon update` 继续。GitHub 源码 ZIP 不包含该子模块，请用下面的克隆命令获取完整源码。

```sh
git clone --recurse-submodules https://github.com/websprit/LunaCast.git
cd LunaCast
moon update
moon run --deny-warn scripts/check_toolchain.mbtx
./scripts/test_cli_e2e.sh
```

脚本会构建中继和 CLI，发布 3 个对象，按 SHA-256 核对订阅端收到的文件，再测试加密视频和缓存取回。全部通过时，最后一行显示 `ALL_CLI_E2E_PASSED`。

<a id="live-meeting"></a>

## 实机示例 · OCI 双节点级联会议

**入会需邀请** · [Server A · AMD64](https://138.2.113.196/meeting.html) · [Server B · ARM64](https://138.2.117.197/meeting/)

1. 入会前，请组织者在同一房间邀请两名发言者，为每人分配独立的 UID 和个人邀请码。房间共用的媒体密钥通过另一个经过身份验证的渠道分发。邀请码和密钥都不要放进链接。
2. 两人用不同设备在 Chrome 中分别打开入口 A 和 B，输入相同的房间号和媒体密钥，再填写各自的 UID 和邀请码。首次测试建议选 **Auto**、**H.264** 和 **720p**，允许使用麦克风和摄像头。入会后确认双方都能看到并听到对方。
3. 查看传输状态。视频卡顿时，[Auto](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.zh-CN.md#auto) 可在同一台服务器上从 WebTransport 切到 WSS，切换时可能短暂停顿。若网络仍不稳定，改选 **360p** 重新入会。试用 H.265 前请先确认[收发两端的编解码能力](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.zh-CN.md#h265)。

![Server A（AMD64）与 Server B（ARM64）的 SFU 对等，通过 WireGuard 相互拉取媒体。邀请数据库和签票服务只在 A 上。](https://raw.githubusercontent.com/websprit/LunaCast/main/docs/meeting-cascade.zh-CN.svg)

- **媒体转发不分主副。** 两台 SFU 都接入参会者，通过 Gossip 同步可见轨道目录，按订阅需求通过双向 TLS 认证的 QUIC 连接拉取媒体。双向通话时，[两台节点](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.zh-CN.md#两台-sfu-接入同一场会议)的 `lunacast_cascade_bytes_total` 都应持续增长。
- **仅 Server A 签票。** Server B 将[邀请验证](https://github.com/websprit/LunaCast/blob/main/deploy/meeting/README.zh-CN.md)请求转发给 A。若 A 离线，两端都无法接受新成员入会或为现有成员续签，当前没有自动主备切换。

## 构建选项与持续集成

- 默认 Native 驱动使用 5 个 C 文件提供加速和平台支持。执行 `moon run --deny-warn scripts/build_pure.mbtx` 可在构建时排除这 5 个文件。两种构建都需要 Native 运行时和 C 编译器。`--dispatch=pure` 用于运行时选择用户态分流。
- `--workers=4` 共启动 5 个进程。Worker 0 协调目录，独立的监督进程负责重启故障 Worker。详见[进程模型](https://github.com/websprit/LunaCast/blob/main/docs/architecture.zh-CN.md)。

推送到 `main` 或向该分支提交拉取请求时，CI 在 Linux 和 Windows 上运行。[macOS 检查](https://github.com/websprit/LunaCast/actions/workflows/macos.yml)可手动触发。[发布工作流](https://github.com/websprit/LunaCast/actions/workflows/release.yml)仅在勾选 `include_macos` 时构建 macOS arm64 压缩包。若所选版本没有 macOS 附件，可按上面的步骤从源码构建。

---

## 为什么做 LunaCast？

- **原生面向 MoQ，摆脱传统 WebRTC 历史包袱**：传统 WebRTC SFU 背负 `SDP + ICE + DTLS + SRTP + SCTP` 五层历史复杂度；LunaCast 基于 IETF **MOQT `draft-23` + LOC `draft-05` + MSF `draft-02`**，直接将实时媒体发布/订阅统一在 **QUIC**、**WebTransport over HTTP/3**（`draft-ietf-webtrans-http3-17`）与 **WebSocket `QMUX-v1`** 多路复用降级通道之上。
- **一码多端（Native + Wasm-GC 同核）**：线格式编解码、会话状态机、LOC 快捷元数据扫描、MSF 目录聚合与 SFU 调度器均为 100% Sans-I/O 纯 MoonBit 代码，既可编译为**单二进制多进程服务端**，也可编译为**零宿主导入的 `wasm-gc` 浏览器 SDK**（`web/lunacast_wasm.wasm`）。
- **媒体转发**使用 `#valtype` 描述符、`SlotMap` 索引和只读 `BytesView` 切片，让多个订阅端共享同一份载荷。基准测试分别测量中继延迟与在线 QUIC 连接内存。
- **加密会议**使用 SFrame 保护媒体。发布端在 LOC 属性中公开音量或视频帧标记时，SFU 能在不读取媒体内容的情况下调整主讲人优先级和切换视频层。会议要求端到端加密时，浏览器会隐藏音量，服务端无法用隐藏的音量判断主讲人。

---

## 适用场景

| 适用场景 | 核心匹配点与工程优势 |
| --- | --- |
| **多人互动视频会议与协作** | 会议示例支持 `altGroup` Simulcast 跨轨切层、基于 LOC 的主讲人提权、Dynacast、`1080p` 屏幕共享和端到端加密媒体转发。 |
| **直播与连麦** | 在公开课、电商直播和互动直播中，中继让多个订阅者共享同一份载荷，通过 `TrackCache` 为中途加入的观众提供缓存的关键帧，并通过 L3 mTLS 级联连接不同区域。 |
| **云游戏与远程桌面** | 拥塞时中继可用 `RESET_STREAM` 跳至较新的关键帧，浏览器通过 WebTransport 和 WebCodecs 播放。 |
| **机器人遥操作、无人机图传与车路协同** | 客户端 UDP 端口改变后，8 字节 CID 仍将数据包路由到同一 Worker。[示例 02](https://github.com/websprit/LunaCast/blob/main/examples/02_cluster_4workers_cascade.sh) 可在本机验证端口迁移。蜂窝网络与 Wi-Fi 切换期间的传输连续性取决于网络条件。 |
| **实时多模态 AI 语音/视频代理（AI Agents）** | 端侧与云端多模态大模型间的低延迟双工 Opus 音频、视频帧与结构化事件流；支持随时打断时通过 `RESET_STREAM` 秒级截断旧 TTS 播报流，音频绝对优先。 |
| **边缘安防监控与物联网视频回传** | 边缘网关通过 Dynacast 暂停无人订阅的上行流，通过 `FETCH` 支持短时回溯。 |
| **高频实时数据分发与状态同步** | MOQT 命名空间树（`NamespaceTrie`）与二进制数据轨可传递实时行情、设备遥测数据和多人白板的更新。 |

---

## 快速上手（Quick Start）

<a id="relay-example"></a>

### 在项目中使用 LunaCast

这个示例在内存中向 `room/demo` 的 `events` 轨道发布一个对象，检查两个订阅端能否分别收到第 2 组的 `hello`。无需启动服务端。在 LunaCast 仓库外运行以下命令，[Mooncakes](https://mooncakes.io/docs/websprit/lunacast) 会自动安装依赖 [MoonQUIC](https://mooncakes.io/docs/websprit/moonquic)。

```sh
moon new relay_demo --user local --name relay_demo
cd relay_demo
moon add websprit/lunacast@0.2.15
mkdir demo
cd demo
```

将以下内容保存到刚创建的 `demo` 目录中的 `moon.pkg`。

```moonbit
import {
  "websprit/lunacast/moqt/wire",
  "websprit/lunacast/relay",
} for "test"

supported_targets = "all"
```

在同一目录将以下测试保存为 `readme_test.mbt`。

```moonbit
///|
test "one publication reaches two subscribers" {
  let engine = @relay.RelayEngine::new()
  let source = engine.add_peer().unwrap()
  let track : @wire.FullTrackName = {
    track_ns: { parts: [b"room", b"demo"], },
    name: b"events",
  }
  assert_true(engine.register_publisher(source, track, 1UL) is Some(_))
  let viewers = [engine.add_peer().unwrap(), engine.add_peer().unwrap()]
  for viewer in viewers {
    assert_true(engine.subscribe(viewer, 0UL, track) is Ok(..))
  }
  // MOQT datagram with track alias 1, group 2 and payload "hello".
  let input = @wire.parse_object_datagram(b"\x0c\x01\x02hello"[:]).unwrap()
  assert_eq(engine.on_object_chunk(source, input, 10UL), 2)
  for viewer in viewers {
    guard engine.poll_peer_next(viewer, 11UL) is SendDatagram(raw) else {
      fail("expected a forwarded datagram")
    }
    let output = @wire.parse_object_datagram(raw).unwrap()
    assert_eq(output.data, b"hello"[:])
    assert_eq(output.group_id, 2UL)
  }
}
```

在 `demo` 目录中执行以下命令。两个目标都应显示 `Total tests: 1, passed: 1, failed: 0.`。传输驱动和服务端需要 Native 目标。

```sh
moon test --target native --deny-warn
moon test --target wasm-gc --deny-warn
```

### 下载预编译程序

以[发布页](https://github.com/websprit/LunaCast/releases/latest)列出的版本和附件为准。Linux x86-64 和 macOS arm64 包在 `bin/` 提供默认工具，在 `pure/` 提供纯 MoonBit 版服务端和 CLI，在 `web/` 提供浏览器文件。macOS arm64 包按需提供，当前构建目标为 macOS 15 或更高版本。Windows x86-64 包在 `bin/` 提供原生 `.exe`，在 `web/` 提供浏览器文件，在 `deploy/windows/` 提供部署模板。Windows 服务需要额外的服务包装程序，详见 [Windows 部署说明](https://github.com/websprit/LunaCast/blob/main/deploy/windows/README.md)。下载全部附件后，可在同一目录运行 `shasum -a 256 -c SHA256SUMS.txt` 校验。其他平台见[源码构建说明](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.zh-CN.md)。

### 从源码构建

源码构建使用固定提交的 [MoonQUIC](https://github.com/websprit/moonquic/commit/a1ef57162af207bde2e471d69190561d4e5f86c8)，其中 `Pacer` 的声明适配了 rc3 编译器。外部项目安装 [`websprit/moonquic@0.4.2`](https://mooncakes.io/docs/websprit/moonquic)，两者使用相同的传输算法。首次克隆使用 `git clone --recurse-submodules https://github.com/websprit/LunaCast.git`。拉取更新后，请在构建前更新并核对子模块。

```sh
git submodule update --init --recursive
moon update
python3 scripts/check_package_boundaries.py
```

在仓库根目录执行 MoonBit 命令。该分支包含 PTO 和 BBR 修复，默认拥塞控制仍为 NewReno。工作区包含 LunaCast、MoonQUIC 和一个[外部项目示例](https://github.com/websprit/LunaCast/tree/main/examples/consumer)。发布前请暂存待发布的文件，准备好 Git 和 `unzip`，运行 `moon run scripts/check_mooncakes.mbtx`。该命令会对照暂存区检查 ZIP 内容，用解压后的库测试示例，并核对已安装传输库的模块清单。版本发布后，在对应的源码标签运行 `moon run --deny-warn scripts/check_mooncakes.mbtx -- --published`。命令从注册表安装两个模块，在仓库外验证 README 示例和双目标测试。

### 选择服务端构建方式

默认 Native 版使用 LunaCast 的 C 接口处理套接字、UDP 批量收发、可选的包保护加速、eBPF 和外部 QUIC 引擎。纯 MoonBit 版在独立目录中只放入服务端、CLI 和内置 MoonQUIC 传输所需的 MoonBit 源码。两种构建均使用 MoonBit Native 运行时、C 编译器和 `moonbitlang/async` 提供的平台 I/O。

```sh
moon run --deny-warn scripts/check_toolchain.mbtx
moon build --target native --release cmd/lunacast cmd/lunacast-cli
moon run --deny-warn scripts/build_pure.mbtx
_build/pure/bin/lunacast --version
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure --cluster
```

纯 MoonBit 构建需要 `nm`，结果写入 `_build/pure/bin/`，与默认构建互不影响。请使用 `--quic-engine=moonquic --dispatch=pure`。两版都可通过该分流参数选择用户态路由。配置四个 Worker 时，同一可执行文件启动一个监督进程和四个 Worker，Worker 0 负责目录协调。设计取舍见[架构说明](https://github.com/websprit/LunaCast/blob/main/docs/architecture.zh-CN.md)，服务端、录制器和 RTMP 网关的镜像构建见[本地构建指南](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.zh-CN.md)。

### 在本机发布和订阅数据

准备好 Bash、Python 3 和 `shasum` 后，在仓库根目录运行 [`./scripts/test_cli_e2e.sh`](https://github.com/websprit/LunaCast/blob/main/scripts/test_cli_e2e.sh)。脚本会启动本地中继，在 `cli/plain/test` 命名空间的 `data` 轨道上发送 3 个对象，并比较订阅端输出与原始输入的 SHA-256。脚本还会检查加密传输和缓存回取。全部通过时，最后一行显示 `ALL_CLI_E2E_PASSED`。

要将指定数量的对象写入文件，请使用 `lunacast-cli subscribe --output <path> --max-objects <N>`，其中 N 为正整数。该请求从起点按升序订阅。CLI 按组 ID 和对象 ID 对不同 QUIC 流收到的对象排序，最多缓冲 32 个对象，载荷与属性合计不超过 8 MiB。收到 `PUBLISH_DONE` 后，CLI 会在空闲超时期限内等待迟到的流。`--timeout-ms 0` 关闭实时接收的空闲超时，初次订阅和结束后等待迟到流的期限仍为 5 秒。 用 `--rendezvous-ms` 单独控制等待发布者的时长，范围 0 到 30000 毫秒。设为 0 后仍有网络应答超时，缺轨时立即返回错误 16。正数等待到期则返回错误 2。默认跟随初始订阅超时时长。

接收数量不足、订阅中断、检测到子组重置或迟到对象应排在已写入数据之前时，命令返回非零状态并保留部分文件。标准输出和未指定数量的订阅仍会立即输出每批数据。

短数据文件可以先启动订阅端，再用 `--media-kind data --input <文件路径>` 直接发布。发布端默认声明 5 秒回放窗口，可用 `--data-replay-ms 0` 禁用缓存。对于 CLI 按 line、raw 或 len32 分帧的数据，定量文件接收要求从第 1 组第 0 个对象开始且组号连续。后续组不能悄悄顶替首组。

回放受有效期、共享缓存预算、单轨容量（默认 1 MiB）和跨 Worker 快照（256 个分片）限制。传输较长文件时，保持 `publish --input -` 的输入打开，等每个订阅端分别创建事先不存在的独立输出文件，再写入首字节。跨主机时应显式回传就绪信号并设置等待上限。结束后核对退出码和文件内容。

使用 `publish --framing len32` 时，每帧以大端长度开头，载荷最多为 16 MiB。帧头或载荷截断、长度超限都会结束发布，命令返回非零状态并在标准错误中报告字节偏移。此前的完整帧可能已经交付。

同名轨道已有发布者时，`publish` 默认立即返回 MOQT 错误 10。可用 `--publish-wait-ms 35000` 等待旧连接释放轨道，最长为 120000 毫秒。只有发布获确认后才会读取输入，授权错误立即返回。正常退出时 CLI 会尝试发送连接关闭通知。

使用 `publish --media-kind audio`，或在 Python SDK 中调用 `await client.publish_track("room/demo/alice", "speech", 1, media_kind="audio")`。自定义音频轨道只供实时订阅，`FETCH` 返回 `NOT_SUPPORTED`。后续对象沿用建轨时声明的类型，进程桥接会拒绝类型冲突。未声明时由第一个对象确定类型，默认是音频。请同时更新 Python SDK、CLI 与中继。新版 SDK 会拒绝通过不支持声明轨道类型的旧 CLI 发布。

### 选择 QUIC 引擎

公网监听器支持 `--quic-engine=moonquic|msquic|quiche|picoquic`，默认内置 MoonQUIC。其余三种引擎需使用 [Linux 插件镜像](https://github.com/websprit/LunaCast/blob/main/docs/quic-engines.zh-CN.md)，设置 `--workers=1` 和 `--dispatch=pure`。重启后在就绪日志中核对 `quic_engine` 和 `quic_cc`。详见 [Kubernetes 和 Chrome 对比实测](https://github.com/websprit/LunaCast/blob/main/docs/performance.zh-CN.md#quic-engines)。

MoonQUIC 和 picoquic 默认使用 NewReno，MsQuic 和 quiche 默认使用 Cubic。可为 `lunacast`、`lunacast-cli`、`lunacast-recorder` 或 `lunacast-rtmp-ingest` 分别指定 `--quic-cc=bbr`。服务端选项作用于公网监听器。原生客户端和内部 mTLS Mesh 使用 MoonQUIC，浏览器自行选择上行拥塞控制。`lunacast-cli probe --json` 中的 `quic_cc` 表示客户端配置。

### 运行示例

以下命令均可非交互运行。想在浏览器里体验会议时，单独运行示例 03 或 04，去掉 `--smoke-check`，结束时按 Ctrl+C。示例 06 自带 RTMP 推流程序，无需安装 OBS。

```sh
# 1) 单核鉴权 SFU + 内置 'lunacast token' 签发房间 JWT + MSF 目录拉取 + 单向闭麦/踢人验证
./examples/01_single_node_jwt_room.sh

# 2) 一个监督进程和四个 Worker 共用一个端口（--dispatch=pure），验证 L2 级联和 NAT 端口迁移
./examples/02_cluster_4workers_cascade.sh

# 3) 检查 Simulcast 会议服务与 Wasm-GC SDK 是否就绪
./examples/03_browser_simulcast_demo.sh --smoke-check

# 4) 检查本机 HTTPS 会议访问权限
./examples/04_browser_meeting_demo.sh --smoke-check

# 5) 实时多模态 AI 语音 Agent (HMAC agent.dispatch、MSF eventtimeline、RESET_STREAM 语音打断)
./examples/05_ai_voice_agent_demo.sh --smoke-check

# 6) RTMP 至 MOQT 转发、.moqa 与 CMAF 录制、VOD 回放和 DVR 定位
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
```

### 通过 MediaMTX 播放收到的 H.264 视频

[示例 07](https://github.com/websprit/LunaCast/blob/main/examples/07_mediamtx_rtsp.mbtx) 把 LunaCast 收到的 H.264 交给 FFmpeg，由 FFmpeg 封装成 RTSP 流，供现有播放器通过 MediaMTX 读取。准备支持 `libx264` 的 FFmpeg 和 [MediaMTX v1.23.0](https://github.com/bluenviron/mediamtx/releases/tag/v1.23.0)，将两个程序加入 `PATH`，在仓库根目录运行。

```sh
moon run --target native --deny-warn examples/07_mediamtx_rtsp.mbtx
```

脚本先比对 10 个 MOQT 对象重组后的 H.264 字节，再让另一个 FFmpeg 进程通过 RTSP/TCP 读取并逐帧比对解码后的像素。出现 `MEDIAMTX_RTSP_PASSED` 即通过。整个过程只使用本机回环和合成视频，无需摄像头。

### 与另一个 MoonBit 实现交换媒体对象

[示例 08](https://github.com/websprit/LunaCast/blob/main/examples/consumer/core/moq_mbt_test.mbt) 用 [OJII3/moq-mbt 0.9.0](https://mooncakes.io/docs/OJII3/moq-mbt@0.9.0) 编码 8 个数据报。LunaCast 分别转发给两个订阅端，再由对方的解码器读回全部 16 份输出，核对分配的轨道别名、属性和载荷。

```sh
moon test --target native --deny-warn examples/consumer/core/moq_mbt_test.mbt
moon test --target wasm-gc --deny-warn examples/consumer/core/moq_mbt_test.mbt
moon test --target js --deny-warn examples/consumer/core/moq_mbt_test.mbt
```

前两条命令使用 MoonBit 工具链，第三条还需要 Node.js。各后端都应输出 `RELAY_INTEROP 16`。测试还双向比对了 216 组数据报编码和 1,296 组子组头。两套实现共用这些媒体格式，会话握手则分别采用草案第 22 版和第 23 版，因此示例在内存中运行。只有示例的测试导入 `moq-mbt`。

> 本机调试见[会议指南](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.zh-CN.md)，邀请制会议见[虚拟机部署手册](https://github.com/websprit/LunaCast/blob/main/deploy/meeting/README.zh-CN.md)。请勿公开开发签票服务。

<a id="room-setup"></a>

### 手动签发房间令牌并启动服务

本节和[视频示例](#native-媒体与-ai-管道-clilunacast-cli)在同一个 Bash 终端执行。使用源码时，从仓库根目录运行前三行来编译并选择两个程序。使用解压后的发布包时，跳过前三行，设置 `LUNACAST=./bin/lunacast` 和 `CLI=./bin/lunacast-cli`，也可将两者都换成 `./pure/` 下的程序。同一节点的所有 Worker 应使用相同版本。

使用 OpenSSL 生成临时签名种子。Alice 可在 `room/demo/alice` 下发布，Bob 对该房间只有读取权限。两张票据均在十分钟后过期。请勿将票据和签名种子写入命令行参数、日志或源码。

```sh
moon build --target native --release cmd/lunacast cmd/lunacast-cli
LUNACAST=./_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe
CLI=./_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe

ADDR=127.0.0.1:4433
export LUNACAST_AUTH_ED25519_SEED_HEX="$(openssl rand -hex 32)"
VERIFY_KEY="$("$LUNACAST" token --print-ed25519-pub)"
ALICE_JWT="$("$LUNACAST" token --alg=EdDSA --sub=alice --room=demo --sources=camera,microphone --ttl-sec=600)"
BOB_JWT="$("$LUNACAST" token --alg=EdDSA --sub=bob --room=demo --can-publish=false --ttl-sec=600)"
unset LUNACAST_AUTH_ED25519_SEED_HEX

LUNACAST_AUTH_JWT_ED25519_PUB="$VERIFY_KEY" \
LUNACAST_CLUSTER_SECRET="$(openssl rand -hex 32)" \
LUNACAST_CERT_SEED="$(openssl rand -hex 32)" \
LUNACAST_ADMIN_TOKEN="$(openssl rand -hex 32)" \
LUNACAST_AUTH_REQUIRED_ROOT=room \
"$LUNACAST" --role=standalone --dispatch=pure --workers=4 \
  --listen="$ADDR" --admin-http=127.0.0.1:0 --auto-room-catalog=true &
SERVER_PID=$!
```

看到 `LUNACAST_READY` 后再继续。服务端根据 `LUNACAST_CERT_SEED` 生成开发证书，`--insecure-dev-cert` 仅适用于本机回环测试。连接使用受信任证书的服务端时，请改用实际域名，并通过 `--ca-cert /path/to/ca.pem` 指定 CA 证书包，通过 `--sni` 指定与证书匹配的域名。

> **安全默认策略（Fail-Closed）**：
> - 升级时请重签令牌，携带匹配的 `iss`、`aud`（默认 `lunacast`、`lunacast-moq`）和 `nbf`、`exp`。有效期最多 12 小时，生产签票服务发放 10 分钟的 Ed25519 票据。HS256 至少使用 32 字节随机密钥。
> - 示例绑定回环地址。公网浏览器会议需要鉴权、明确的 HTTPS 来源、持久化撤销日志和可信 TLS 前端。管理与指标接口仅监听回环地址，远程 etcd、Redis 与 Webhook 使用 TLS。

---

## 架构总览

完整 `v0.2.15` 工程架构蓝图见 [docs/architecture.zh-CN.md](https://github.com/websprit/LunaCast/blob/main/docs/architecture.zh-CN.md)。

![LunaCast v0.2 全景架构图](https://raw.githubusercontent.com/websprit/LunaCast/main/docs/architecture-overview.svg)

```text
+-----------------------------------------------------------------------+
| L5: SFU 会议业务层（活跃发言人 / Dynacast / 水注带宽分配 / 跨轨切层）   |
+-----------------------------------------------------------------------+
| L4: MoQ Relay 核心引擎（Sans-I/O：SlotMap / TrackCache / PeerPacer）  |
+-----------------------------------------------------------------------+
| L3: MOQT draft-23 + LOC-05 + MSF-02（Sans-I/O：Native 与 Wasm-GC 共享）|
+-----------------------+-----------------------+-----------------------+
| L2a: Raw QUIC + mTLS  | L2b: WebTransport/H3  | L2c: WebSocket QMUX-v1|
+-----------------------+-----------------------+-----------------------+
| L1: QUIC 与 TLS 1.3（moonquic + moontls，ChaCha20 置顶，8B 路由 CID）  |
+-----------------------------------------------------------------------+
| L0: 读写解耦 UDP 驱动、32B Loopback L2 同机级联与多进程 Worker 监管池   |
+-----------------------------------------------------------------------+
```

### 性能实测

| 测试场景 | 实测结果 | 数据来源 |
| --- | --- | --- |
| 100 个在线 QUIC 订阅端 | 每连接 RSS 增量为 Ubuntu 59.80 KiB、macOS 58.56 KiB | [CI，2026-12-13](https://github.com/websprit/LunaCast/actions/runs/49037961413) |
| 四引擎，BBR、SFrame、10 个订阅端 | 丢包 5%、10%、20% 时，MoonQUIC 每档收齐 15,000 帧，写入至接收 P99 的中位数分别为 306、411、579 毫秒。 | [原生矩阵](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/media-quic-20261213.zh-CN.md) |
| MoonQUIC `7a7e132`，无损路径，100 个订阅端 | 单进程和六进程各 3 轮收齐 37,500 帧，接收吞吐中位数分别为 993.64 和 994.43 Mbps。 | [本地扇出测试](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/media-quic-20261213.zh-CN.md) |
| Chrome，20% 丢包，每组 10 轮十分钟通话 | 普通自适应通过 10/10 轮，原先仅用 FETCH 的方案通过 9/10 轮。绘制 P99 中位数分别为 359.6、359.3 毫秒，绘制匹配率中位数为 96.87%、97.21%，最长画面间隔为 797.5、1054.3 毫秒。 | [参考帧恢复](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/reference-recovery-20261213.zh-CN.md) |
| Chrome，20% 丢包，四帧异或（v2 双端实验） | 另一次配对测试中，异或组 10/10 轮通过，P99 中位数为 347.25 毫秒，最长间隔 943.4 毫秒。与配对的按需补帧组相比，PSNR 中位数降低 3.95 dB。 | [参考帧恢复](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/reference-recovery-20261213.zh-CN.md) |

默认会议档位不变。实时 WebTransport 通话会向浏览器请求低延迟发送，并在摄像头参考帧开流失败时重试一次。在启用 SFrame 的 WebTransport 通话中，双方选择 `adaptive-repair` 可按发送积压调整关键帧码率、为关键帧尾部添加校验，并减少来不及用于解码的补帧请求。参见[关键帧恢复对照测试](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/keyframe-recovery-20261213.zh-CN.md)。

另有两个基于 `adaptive-repair` 的[实验性会议档位](https://github.com/websprit/LunaCast/blob/main/docs/meeting-guide.zh-CN.md)。`adaptive-fetch` 根据等待解码的帧数调整补取时机。`adaptive-sliding` 在此基础上为摄像头差分帧增加重叠窗口校验。[十分钟对照](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/sliding-recovery-20261213.zh-CN.md)中，完整实验组的最坏停顿缩短，但绘制 P99 没有稳定改善。

在加密 WebTransport 会议中，两端选择 `adaptive-idr` 可试用按帧调整的分片、最多三片关键帧校验和接收回执。MoonQUIC 的下行重传调度由 SFU 单独设置 `LUNACAST_QUIC_MEDIA_POLICY=keyframe`。两项默认关闭。参见[测试方法](https://github.com/websprit/LunaCast/blob/main/docs/media-recovery.zh-CN.md)和[实测结果](https://github.com/websprit/LunaCast/blob/main/docs/benchmarks/stream-open-20261214.zh-CN.md)。

测试条件、逐轮数据、适用范围和复测命令见[性能指南](https://github.com/websprit/LunaCast/blob/main/docs/performance.zh-CN.md)。


---

## 仓库包与目录布局

包依赖遵循四层有向无环图，由 [`scripts/check_package_boundaries.py`](https://github.com/websprit/LunaCast/blob/main/scripts/check_package_boundaries.py) 机器校验（工程规范见 [`AGENTS.md`](https://github.com/websprit/LunaCast/blob/main/AGENTS.md)）：

| 路径 | 职责说明 | 目标后端 |
| --- | --- | --- |
| `.`、`cid/`、`webtransport_h3/` | 根元信息、8B 两级加密路由 CID（`SplitMix64`）、HTTP/3 WebTransport（`draft-17` + Chrome 兼容） | Native、Wasm-GC |
| `moqt/{wire,session}/`、`loc/`、`msf/`、`sframe/` | MOQT `draft-23` 编解码、会话与 §8.8 Token Alias 状态机、LOC `0x0B` 元数据、MSF `draft-02` 目录与 GZIP、IETF `RFC 9605`/`10079` SFrame E2EE | Native、Wasm-GC |
| `relay/` | 零拷贝 `RelayEngine`、TTL + $O(1)$ LRU `TrackCache`、两级 `PeerPacer`、原子 `altGroup` 跨轨重绑定 | Native、Wasm-GC |
| `sfu/` | `ActiveSpeakerObserver`、`DynacastController`、横向水注 `PeerBandwidthAllocator`、`SimulcastSwitcher`、`RoomManager` | Native、Wasm-GC |
| `wasm_sdk/` 与 `web/` | 标量 ABI `foreign_library` SDK（`LunaClient`、`EventTimeline`、`SubgroupAborted`、500 ppm `SlewClock`）及零打包 `playground.html` / `meeting.html` / `watch.html`（H.264、可选 H.265、AAC-LC/Opus） | Wasm-GC / Browser |
| `driver/`、`cluster/`、`cascade/`、`server/` | UDP QUIC/mTLS 驱动、`etcd`/`redis`/`gossip`/`standalone` 目录、L1/L2/L3 与三级树状级联、JWT 鉴权（`e2ee-ctrl` 管理员红线）、WS `QMUX-v1`、房间 API/Webhook 与 `agent.dispatch` | Native |
| `client/`、`archive/`、`rtmp/`、`ffi/`、`sdk/` | Layer-2 Native QUIC 客户端、`.moqa`/CMAF/S3 SigV4 归档、纯 MoonBit RTMP/FLV 解复用、纯同步 C ABI（`liblunacast_core`）、Python `asyncio` 与 `@lunacast/client` TS SDK | Native / 多语言 |
| `cmd/{lunacast,lunacast-cli,lunacast-recorder,lunacast-rtmp-ingest}/` | 闭包严格隔离的四路生产二进制：核心服务（`lunacast`）、管道与 Sidecar CLI（`lunacast-cli`）、合规录制/DVR 回放（`lunacast-recorder`）、零转码 RTMP/RTMPS 推流网关（`lunacast-rtmp-ingest`） | Native |
| `deploy/`、`examples/`、`bpf/`、`bench/`、`testkit/` | Helm Chart、Grafana（26 指标）、PrometheusRule/ServiceMonitor、K8s/systemd/Windows（`check_deploy_manifests.py`）、示例套件、Linux eBPF 路由、混沌/弱网压测与测试客户端 | Native / Ops |

---

## 开发路线图（Roadmap）

- [x] **Phase 0 — 项目初始化**：仓库搭建、四层包边界定义与中英文架构蓝图。
- [x] **Phase 1 — 传输层基准**通过 `bench/phase1_probe` 测量包保护和 `moonquic` + `moontls` 协议栈。
- [x] **Phase 2 — WebTransport over HTTP/3** 包含 `webtransport_h3`、`driver`、`cid`、`bench/wt_echo`、UDP 基准与无头 Chrome 测试。
- [x] **Phase 3 — Sans-I/O MOQT 协议核**　实现 `moqt/{wire,session}`（draft-23）、`loc`（draft-05）和 `msf`（draft-02），覆盖 10 万组变异测试。CI 使用固定版本的 [`websprit/imquic`](https://github.com/websprit/imquic/tree/lunacast-interop)（基于 `meetecho/imquic` `134ccba` 仅合入 GLib 事件循环与关闭生命周期同步修复，协议编解码、时限与 TAP 断言完全不变），在 Raw QUIC 和 WebTransport 上分别执行 7 项控制用例的逐例与连续测试，并在直接发布、按需拉流与故障恢复中核对对象内容。Linux x86-64 和 ARM64 各执行两轮 26 阶段批处理调度验证，以及两轮完整的 26 阶段系统默认调度验证。任一轮失败都会阻止发布，包括 TAP 全部通过后的崩溃或 GLib 严重错误。详见[复现方法](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.zh-CN.md)和[`ea86cca` 的互通验证记录](https://github.com/websprit/LunaCast/actions/runs/52204370195)。如需完整日志，可在[发布页](https://github.com/websprit/LunaCast/releases/latest)查找对应版本的 `lunacast-<版本>-imquic.zip`。
- [x] **Phase 4 — MoQ Relay 转发引擎**：实现零拷贝 `RelayEngine`、每个 Worker 默认 64 MiB 的 LRU `TrackCache` / `FETCH` 与两级 `PeerPacer` 拥塞裁剪（`bench/phase4_relay_bench`）。
- [x] **Phase 5 — 多进程集群与跨机级联**：实现 `cluster`（`etcd`/`redis`/`gossip`/`standalone`）、L2 32B 回环 + L3 Raw QUIC mTLS 级联、中途 `SIGKILL` 自愈与 `GOAWAY` 排空（`bench/lunacast_bench`、`bpf/`）。
- [x] **Phase 6 — SFU 会议层、浏览器 Wasm-GC SDK 与部署清单**：实现 `sfu/`、`wasm_sdk/`（`web/lunacast_wasm.wasm`）、`web/` WebTransport + WS `QMUX-v1` + WebCodecs 舞台、HS256/EdDSA/JWK JWT 鉴权、房间管理 API + 防 SSRF 签名 Webhook 及 K8s/systemd 清单。
- [x] **Phase 7 — 真多轨 Simulcast 切层、内置 Token CLI 与交付闭环**：打通 MSF `altGroup` 关键帧边界跨轨原子重绑定（`rebind_subscription_track`）、内置 `lunacast token` 安全签发子命令、浏览器双档位 Simulcast 推流（含无摄像头合成源回退）及可运行 `examples/` 套件。
- [x] **演进阶段 1–4 — 协议一致性底座、集群治理、纯 Relay 模式与 Native CLI 生态**：完成机器校验 `docs/protocol-matrix.json`、四包 Fuzz/一致性套件、MoonBit <-> WebCrypto 扁平双槽 SFrame Epoch 轮换与 E2EE 默认隐藏音量头模式、向后兼容 `LO`/`LS` `hop_path`/成本/`node_epoch` 防护、多租户配额/`429` 限流/脱敏 `[AUDIT]` JSON、`--server-mode=relay` 纯 MoQ 模式、全节点 L2 Prometheus 指标聚合、跨平台无 root 弱网矩阵 `scripts/bench_netem_matrix.sh`、Layer 2 `client/` 与 `cmd/lunacast-cli`（支持 FFmpeg/AI 管道推拉流、`fetch` 与 `probe`）。
- [x] **v0.2 阶段 5–8 — 标准深化、AI Agent 生态、直播录制与企业级 K8s 运维**：完成 MOQT `draft-23` Range Filters（`0x25–0x29`）、标准 `moq-secure-objects` + LOC `0x0A`、MSF `eventtimeline`/`mediatimeline`、WT 动态流控与 SVC `LID+TID` 裁剪（阶段 5）；纯同步 C ABI（`ffi/`）、Python `asyncio` 与 `@lunacast/client` TS SDK、`RESET_STREAM` 语音打断与 HMAC `agent.dispatch`（阶段 6）；`archive/` + `cmd/lunacast-recorder`（`.moqa`/CMAF/S3 SigV4/DVR 与 `● REC` 合规标记）及 `rtmp/` + `cmd/lunacast-rtmp-ingest` + 浏览器 AAC-LC `web/watch.html`（阶段 7）；三级 `Edge->Mid->Origin` `--cascade-reannounce` 树状级联、管理员独占 `e2ee-ctrl` PCS 协调、Grafana/PrometheusRule/Helm Chart 与 `scripts/bench_chaos_k8s.sh`（阶段 8）。

---

<a id="cli-video"></a>

## Native 媒体与 AI 管道 CLI（`lunacast-cli`）

在[启动服务时的终端](#手动签发房间令牌并启动服务)继续操作，需安装支持 `libx264` 的 FFmpeg。先生成 10 帧 H.264 测试视频，让 Bob 订阅，再由 Alice 发布。两个客户端都指定 Alice 的 SFrame 发布者 ID 并使用同一个随机口令。服务端不接收此口令或签名种子。

```sh
BOB_JWT="$BOB_JWT" "$CLI" probe --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT --json
DEMO="$(mktemp -d)"
E2EE_PASS="$(openssl rand -hex 32)"
ffmpeg -nostdin -loglevel error -f lavfi -i testsrc2=size=160x90:rate=5 \
  -frames:v 10 -c:v libx264 -threads 1 -tune zerolatency -g 10 -f h264 "$DEMO/input.h264"

BOB_JWT="$BOB_JWT" E2EE_PASS="$E2EE_PASS" "$CLI" subscribe \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns room/demo/alice --track video-sframe --media-kind video --framing raw \
  --sframe-room demo --sframe-publisher alice --sframe-passphrase-env E2EE_PASS \
  --max-objects 10 --timeout-ms 5000 --output "$DEMO/live.h264" &
SUB_PID=$!
sleep 0.3
ALICE_JWT="$ALICE_JWT" E2EE_PASS="$E2EE_PASS" "$CLI" publish \
  --addr "$ADDR" --insecure-dev-cert --token-env ALICE_JWT \
  --ns room/demo/alice --track video-sframe --media-kind video --framing annexb \
  --sframe-room demo --sframe-publisher alice --sframe-passphrase-env E2EE_PASS \
  --input "$DEMO/input.h264" --hold-ms 4000 &
PUB_PID=$!
wait "$SUB_PID"
cmp "$DEMO/input.h264" "$DEMO/live.h264" && echo LIVE_OK

BOB_JWT="$BOB_JWT" E2EE_PASS="$E2EE_PASS" "$CLI" fetch \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns room/demo/alice --track video-sframe --media-kind video --framing raw \
  --sframe-room demo --sframe-publisher alice --sframe-passphrase-env E2EE_PASS \
  --start-group 1 --end-group 1 --timeout-ms 3000 --output "$DEMO/cache.h264"
cmp "$DEMO/input.h264" "$DEMO/cache.h264" && echo FETCH_OK
wait "$PUB_PID"
```

预期看到 `LIVE_OK` 和 `FETCH_OK`，分别表示实时接收与缓存回取解密后的内容与原视频逐字节一致。第二次读取在发布者仍在线时新建连接。安装了 ffplay 时可用 `ffplay -f h264 "$DEMO/live.h264"` 播放。结束后停止本地服务并清理凭据。

```sh
unset ALICE_JWT BOB_JWT E2EE_PASS VERIFY_KEY
kill "$SERVER_PID"
wait "$SERVER_PID" || [ "$?" -eq 143 ]
unset SERVER_PID
```

---

## 浏览器和 TypeScript SDK

运行 `./scripts/build_web_wasm.sh` 构建浏览器文件，并为 `sdk/ts` 准备同一份运行时。在 `sdk/ts` 下执行 `npm pack` 会重新构建并打包 SDK。如果禁用了生命周期脚本，请先构建，再执行 `npm pack --ignore-scripts`。包内包含 `@lunacast/client`、`/timeline`、`/e2ee` 和 `@lunacast/client/lunacast_wasm.wasm`。将该 Wasm 文件部署到网页同级目录，或通过 `LunaCastSession` 的 `wasmUrl` 传入文件地址或字节。

会话连接后，`await session.publishConfirmedTrack(["room", "demo", "alice"], "audio", 1n, {timeoutMs: 5000})` 会在写入完成且收到确认后返回请求流 ID。用 `delays` 和 `onRetry` 控制轨道被占用时的重试。超时将关闭会话，再次发布前需重新连接。`await session.unpublishTrack(id, {timeoutMs: 2000})` 在清理超时时返回 `false`。

## 全量验证与工具链要求

请使用 **`moonc` 1.0.0-rc3 或更新版本**，支持 Linux（x86-64 或 arm64）和 macOS（Apple Silicon）。安装方法见 [MoonBit 工具链下载指南](https://www.moonbitlang.com/download/)。要复现仓库中的 `.mbti` 文件，请使用 `moon 0.1.20261218` 与 `moonc v1.0.0-rc3+59b6157b9`。rc2 工具链生成的文件头略有不同。检查脚本会单独读取编译器版本。

运行下面的全量检查还需安装 Make、Clang、OpenSSL、curl 和 Chrome 或 Chromium。建议使用 Node.js 24 和 npm 运行 SDK 测试。测试会加载生成的 Wasm-GC 模块，并在临时项目中离线安装 npm 压缩包。Node.js 18 无法加载该模块。

Linux CI 要求 **Native 整体行覆盖率达到 95%**，**自有 30 个包每包达到 90%**，下方 Wasm-GC 检查列出的 **11 个跨平台核心包每包达到 98%**。整体覆盖率按全部包的可执行行数汇总，包含根包、4 个命令和 6 个基准包。`server/ws_tls.mbt` 和 `server/ws_qmux.mbt` 还需各自满足 80% 的单文件门槛。

在 Git 工作区运行 `moon run --deny-warn scripts/check_coverage.mbtx`。脚本在独立目录构建 Worker 和基准程序，用本机回环地址启动多个进程，验证 Worker 异常退出后的恢复。在 Linux 和 macOS 上，驱动测试会用 `cc` 编译临时 QUIC 插件，执行常规命令 `moon test --target native` 时也会运行这项测试。覆盖率测试还会为模拟轨道开启媒体传输和组更新诊断。每个包的统计包含本轮所有 Native 测试命中的源码行，包括跨包调用。外部依赖不计入，只有启用覆盖率统计的测试进程会贡献命中数。

检查按取整前的命中行数和总行数判定，明细保存在 `_build/coverage/native.json`。在同一份源码上运行 `moon run --deny-warn scripts/check_coverage.mbtx -- --report _build/coverage/native.json` 即可复查报告。

```sh
moon version --all
node --version
npm --version
git submodule update --init --recursive
moon update
moon run --deny-warn scripts/check_toolchain.mbtx
python3 scripts/check_package_boundaries.py
python3 scripts/check_protocol_matrix.py
python3 scripts/check_deploy_manifests.py
make -C bpf selftest
./scripts/build_web_wasm.sh
moon check --target native --deny-warn
moon check --target wasm-gc --deny-warn . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
moon test --target native
moon run --deny-warn scripts/check_coverage.mbtx
moon test --target wasm-gc . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
moon test --target native --release -j 2
moon test --target wasm-gc --release . cid webtransport_h3 moqt/wire moqt/session loc msf sframe relay sfu wasm_sdk
node scripts/test_sframe_webcrypto.mjs
./scripts/interop_phase2_chrome.sh
python3 scripts/e2e_chrome_invites.py
python3 scripts/test_demo_startup.py
LUNACAST_E2E_LOOPBACK_WORKERS=4 python3 scripts/e2e_chrome_meeting.py
./scripts/test_cli_e2e.sh
moon run --deny-warn scripts/test_cli_capture.mbtx
moon run --deny-warn scripts/test_cli_capture.mbtx -- --cluster
moon run --deny-warn scripts/check_loc_allocations.mbtx
./scripts/build_ffi.sh
python3 sdk/python/tests/test_python_sdk.py -v
node --test sdk/ts/test/*.test.mjs
./examples/05_ai_voice_agent_demo.sh --smoke-check
./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check
./scripts/bench_chaos_k8s.sh --skip-k8s
QUICK=1 ./scripts/bench_netem_matrix.sh
```

在安装了 Google Chrome 的 OrbStack 主机上运行 `./scripts/verify_local_k8s.sh` 即可进行[本地 Kubernetes 验证](https://github.com/websprit/LunaCast/blob/main/docs/performance.zh-CN.md#local-k8s)。设置 `IMQUIC_EXAMPLES_DIR` 可加入独立客户端互操作测试。脚本会打印结果目录，并在退出时删除临时命名空间。

[构建和互通指南](https://github.com/websprit/LunaCast/blob/main/docs/build-and-interop.zh-CN.md)列出了外部依赖版本、两种互通测试方式、分配检查和镜像覆盖方法。

---

## 开源协议

LunaCast 基于 [Apache-2.0](./LICENSE) 开源。设计参考、改编范围及上游声明详见 [NOTICE](./NOTICE)。
