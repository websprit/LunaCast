# LunaCast 可运行示例套件

[English](./README.md) | 简体中文

在仓库根目录依次运行 `git submodule update --init --recursive`、`moon update` 和 `python3 scripts/check_package_boundaries.py` 核对 MoonQUIC。[外部项目示例](./consumer) 使用公开的协议和传输接口。运行 `moon test --target native examples/consumer/core examples/consumer/transport` 和 `moon test --target wasm-gc examples/consumer/core`。测试已发布的库时，请从对应发布标签复制 `examples/consumer` 到仓库外，先运行 `moon update`。主分支可能依赖尚未发布的版本。

这些脚本在本机从源码构建。示例 02 会将临时证书种子作为命令行参数传入。示例 05 和 06 使用固定的测试凭据，06 还会在命令行中向子进程传递令牌。请在隔离的本地环境运行，勿替换为生产凭据。视频会议、局域网联调及部署步骤见[会议指南](../docs/meeting-guide.zh-CN.md)。

| 脚本 | 场景说明 | 启动命令 |
| --- | --- | --- |
| [`01_single_node_jwt_room.sh`](./01_single_node_jwt_room.sh) | 单核鉴权 SFU、内置 `lunacast token` 签发 EdDSA (Ed25519) 房间票据、房间 MSF `altGroup` 目录拉取、单向闭麦红线（远端解除闭麦返回 `403`）与即时踢人吊销。 | `./examples/01_single_node_jwt_room.sh` |
| [`02_cluster_4workers_cascade.sh`](./02_cluster_4workers_cascade.sh) | 一个监督进程和四个 Worker 通过用户态 CID 分流共用一个 UDP 端口（`--workers=4 --dispatch=pure`）。示例验证使用 32 字节帧头和回环 TCP 的 L2 级联扇出，以及客户端在线迁移端口。 | `./examples/02_cluster_4workers_cascade.sh` |
| [`03_browser_simulcast_demo.sh`](./03_browser_simulcast_demo.sh) | 编译 Wasm-GC SDK 并一键拉起浏览器实时 Simulcast 会议室（`WebTransport` + `WS QMUX-v1` 降级 + Annex-B `WebCodecs` + 合成源兜底），自动打印 Alice（`180p+360p`）、Bob（`300 kbps` 限速切 `180p`）、Carol（不限速 `360p`）预填票据链接；加 `--smoke-check` 可执行非交互自检。 | `./examples/03_browser_simulcast_demo.sh` |
| [`04_browser_meeting_demo.sh`](./04_browser_meeting_demo.sh) | 仅用于开发，默认监听回环。`--e2e` 使用 HTTPS 和随机访问码。显式指定 `--bind=0.0.0.0` 可在可信局域网测试，交互模式还须设置至少 16 个字符的 `LUNACAST_MEETING_ACCESS_CODE`。邀请制会议见[虚拟机部署手册](../deploy/meeting/README.zh-CN.md)。 | `./examples/04_browser_meeting_demo.sh --e2e` |
| [`05_ai_voice_agent_demo.sh`](./05_ai_voice_agent_demo.sh) | 实时多模态 AI 语音 Agent（`ai_agent_echo.py` + `sdk/python`）：自动校验 HMAC 签名 `agent.dispatch` Webhook、MSF Catalog 自动发现、流式 48kHz TTS Subgroup 音频与 `eventtimeline` 字幕流、以及 `RESET_STREAM(CANCELLED=0x0)` 语音打断。 | `./examples/05_ai_voice_agent_demo.sh --smoke-check` |
| [`06_obs_rtmp_to_moq_demo.sh`](./06_obs_rtmp_to_moq_demo.sh) | 检查录制器在线状态、`.moqa` 与 CMAF 输出、文件权限、VOD 回放和 DVR 定位。内置 RTMP 推流程序随后发送测试数据，订阅端逐字节比对 H.264 Annex-B 输出。去掉 `--smoke-check` 时脚本仅构建四个程序并列出路径。 | `./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check` |
| [`07_mediamtx_rtsp.mbtx`](./07_mediamtx_rtsp.mbtx) | 把 10 帧 H.264 从 LunaCast 送至 MediaMTX，验证 RTSP 播放。 | `moon run --target native --deny-warn examples/07_mediamtx_rtsp.mbtx` |
| [08 · moq-mbt](./consumer/core/moq_mbt_test.mbt) | 与 moq-mbt 双向核对媒体格式，经中继转发给两个订阅端。 | `moon test --target native --deny-warn examples/consumer/core/moq_mbt_test.mbt` |

## 通过 MediaMTX 播放收到的 H.264 视频

将支持 `libx264` 的 FFmpeg 和 [MediaMTX v1.23.0](https://github.com/bluenviron/mediamtx/releases/tag/v1.23.0) 加入 `PATH`。在仓库根目录运行示例 07。它会构建 Native 服务端和 CLI，使用临时目录、随机回环端口和合成视频。

1. FFmpeg 生成 1 秒 160×90 的 H.264 视频。`lunacast-cli publish` 以 Annex B 格式把它发到 `studio/camera`，订阅端收齐 10 个对象并逐字节核对。
2. FFmpeg 复制接收文件中的视频，循环[推流](https://mediamtx.org/docs/publish/ffmpeg)到 MediaMTX 的 `/camera` 路径。这里由 FFmpeg 衔接 MOQT 和 RTSP，MediaMTX 只启用 RTSP/TCP。
3. 另一个 FFmpeg 进程通过 RTSP [播放](https://mediamtx.org/docs/read/ffmpeg)。脚本将 10 帧解码后的 YUV420P 像素与原视频逐帧比较，两次比对均通过才输出 `MEDIAMTX_RTSP_PASSED`。退出时清理进程和临时文件。

## 两套 MoonBit 编解码器互验

[OJII3/moq-mbt](https://github.com/OJII3/moq-mbt)（MIT，草案第 22 版）提供独立的编码器和解码器。使用示例在独立模块中固定 0.9.0 版本，仅在测试时导入其协议包。LunaCast 库和生产程序均不依赖它。

1. 在仓库根目录运行示例 08。两套实现分别编解码 216 组数据报和 1,296 组子组头，跨越全部 9 种整数编码长度，逐项比较字节和字段。对于 17,280 个截断的子组头前缀，双方都应识别出数据尚未收齐。
2. 外部编码器生成 8 个对象，每个订阅端都应按协商的轨道别名收齐这 8 个对象。外部解码器检查元数据、载荷和最后一个对象的组结束标志。预期出现 `RELAY_INTEROP 16`，共 3 项测试通过。
3. 将示例 08 命令中的 `native` 换成 `wasm-gc` 或 `js` 即可验证另外两个后端。运行 `js` 需要 Node.js。
4. 验证范围是内存中的共同媒体格式。草案第 22 版客户端与第 23 版服务端之间的会话握手不在范围内。CI 会用候选 Mooncakes ZIP 测试 Native 和 Wasm-GC，并用检出的源码测试 JavaScript。发版后可运行 `moon run --deny-warn scripts/check_mooncakes.mbtx -- --published` 复测已发布的库。

### 测量读取和复制载荷的成本

运行以下命令可复测[数据报解码基准](./consumer/core/datagram_bench_test.mbt)。两套解码器使用相同的 100 个数据报，分别测量 160 字节和 1,150 字节的载荷。编码和内容核对在计时前完成。

```sh
moon bench --target native --deny-warn examples/consumer/core/datagram_bench_test.mbt
moon bench --target wasm-gc --deny-warn examples/consumer/core/datagram_bench_test.mbt
```

`moq-mbt` 返回独立的载荷字节。需要在输入数据报释放后保留载荷时，可对照 `LunaCast + copy`。如果只需就地读取，`LunaCast view` 可以直接访问原数据报，保留这个视图也会保留原缓冲区。这里测量的是每批数据报的解码耗时，不含网络传输和视频解码。

## Native CLI 管道示例（`cmd/lunacast-cli`）

运行 `./scripts/test_cli_e2e.sh` 可自动端到端校验明文、`RFC 9605 SFrame` Annex-B 推拉 SHA-256 一致性、`fetch` 缓存拉取与 `probe --json`。

要直接验证[已发布的 Linux AMD64 程序](https://github.com/websprit/LunaCast/releases/latest)，先用 `SHA256SUMS.txt` 核验归档再解压。在当前源码仓库根目录用 Bash 执行以下命令，确保 PATH 中有 Python 3 和 `shasum`。将 `release` 改为解压后的目录。

```sh
release=/path/to/lunacast-0.2.15-linux-amd64
./scripts/test_cli_e2e.sh --bin-dir "$release/bin"
./scripts/test_cli_e2e.sh --bin-dir "$release/pure"
```

两条命令都应输出 `ALL_CLI_E2E_PASSED`。测试会让发布端保持在线，直到两次 FETCH 完成。使用错误口令时，客户端必须报告 SFrame 认证失败且不输出视频。使用正确口令时，客户端须逐字节还原最初的两帧视频。

在全新的[本机服务示例](../README.zh-CN.md#room-setup)中看到 `LUNACAST_READY` 后，在同一 Bash 终端执行以下命令。Alice 发布一条 JSON 事件，Bob 在发布者在线时分别回取事件和房间目录。结束后按主 README 的说明停止服务。

```sh
printf '{"role":"agent","text":"hello"}\n' | \
  ALICE_JWT="$ALICE_JWT" "$CLI" publish \
    --addr "$ADDR" --insecure-dev-cert --token-env ALICE_JWT \
    --ns room/demo/alice --track events --framing line --media-kind data --hold-ms 4000 &
PUB_PID=$!
sleep 0.5
BOB_JWT="$BOB_JWT" "$CLI" fetch \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns room/demo/alice --track events --start-group 1 --end-group 1 --framing line
BOB_JWT="$BOB_JWT" "$CLI" fetch \
  --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
  --ns lunacast/v1/room/demo --track catalog --start-group 1 --end-group 1 --framing raw
wait "$PUB_PID"
```

### 接收短数据文件

在同一房间先启动 Bob，随即以 Alice 的身份直接发布三行数据。三行内容逐字节一致时，`cmp` 返回零。`--hold-ms` 让发布者读完文件后继续保持连接。回放窗口受缓存容量和有效期限制。传输更长的文件时，等所有订阅确认后再向发布者的标准输入写入数据。

```sh
(
  set -eu
  dir=$(mktemp -d)
  trap 'rm "$dir/src" "$dir/dst" 2>/dev/null || true; rmdir "$dir"' EXIT
  printf 'head\nbody\ntail\n' > "$dir/src"
  BOB_JWT="$BOB_JWT" "$CLI" subscribe \
    --addr "$ADDR" --insecure-dev-cert --token-env BOB_JWT \
    --ns room/demo/alice --track sample --framing line --media-kind data \
    --output "$dir/dst" --max-objects 3 --timeout-ms 5000 &
  sub_pid=$!
  ALICE_JWT="$ALICE_JWT" "$CLI" publish \
    --addr "$ADDR" --insecure-dev-cert --token-env ALICE_JWT \
    --ns room/demo/alice --track sample --framing line --media-kind data \
    --input "$dir/src" --hold-ms 1800 --data-replay-ms 5000
  wait "$sub_pid"
  cmp "$dir/src" "$dir/dst"
)
```
