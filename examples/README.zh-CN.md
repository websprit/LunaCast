# LunaCast 可运行示例套件

[English](./README.md) | 简体中文

在仓库根目录依次运行 `git submodule update --init --recursive`、`moon update` 和 `python3 scripts/check_package_boundaries.py` 核对 MoonQUIC。[外部项目示例](./consumer) 使用公开的协议和传输接口。运行 `moon test --target native examples/consumer/core examples/consumer/transport` 和 `moon test --target wasm-gc examples/consumer/core`。测试已发布的库时，请从对应发布标签复制 `examples/consumer` 到仓库外，先运行 `moon update`。主分支可能依赖尚未发布的版本。

所有脚本均从源码构建并在内存中生成临时密钥（零命令行明文密钥）。完整的视频会议使用、多端局域网联调及 Docker / Kubernetes / `systemd` 生产部署手册请见 [`docs/meeting-guide.zh-CN.md`](../docs/meeting-guide.zh-CN.md)。

| 脚本 | 场景说明 | 启动命令 |
| --- | --- | --- |
| [`01_single_node_jwt_room.sh`](./01_single_node_jwt_room.sh) | 单核鉴权 SFU、内置 `lunacast token` 签发 HS256 房间票据、房间 MSF `altGroup` 目录拉取、单向闭麦红线（远端解除闭麦返回 `403`）与即时踢人吊销。 | `./examples/01_single_node_jwt_room.sh` |
| [`02_cluster_4workers_cascade.sh`](./02_cluster_4workers_cascade.sh) | 一个监督进程和四个 Worker 通过用户态 CID 分流共用一个 UDP 端口（`--workers=4 --dispatch=pure`）。示例验证使用 32 字节帧头和回环 TCP 的 L2 级联扇出，以及客户端在线迁移端口。 | `./examples/02_cluster_4workers_cascade.sh` |
| [`03_browser_simulcast_demo.sh`](./03_browser_simulcast_demo.sh) | 编译 Wasm-GC SDK 并一键拉起浏览器实时 Simulcast 会议室（`WebTransport` + `WS QMUX-v1` 降级 + Annex-B `WebCodecs` + 合成源兜底），自动打印 Alice（`180p+360p`）、Bob（`300 kbps` 限速切 `180p`）、Carol（不限速 `360p`）预填票据链接；加 `--smoke-check` 可执行非交互自检。 | `./examples/03_browser_simulcast_demo.sh` |
| [`04_browser_meeting_demo.sh`](./04_browser_meeting_demo.sh) | 仅用于开发，默认监听回环。`--e2e` 使用 HTTPS 和随机访问码。显式指定 `--bind=0.0.0.0` 可在可信局域网测试，交互模式还须设置至少 16 个字符的 `LUNACAST_MEETING_ACCESS_CODE`。邀请制会议见[虚拟机部署手册](../deploy/meeting/README.zh-CN.md)。 | `./examples/04_browser_meeting_demo.sh --e2e` |
| [`05_ai_voice_agent_demo.sh`](./05_ai_voice_agent_demo.sh) | 实时多模态 AI 语音 Agent（`ai_agent_echo.py` + `sdk/python`）：自动校验 HMAC 签名 `agent.dispatch` Webhook、MSF Catalog 自动发现、流式 48kHz TTS Subgroup 音频与 `eventtimeline` 字幕流、以及 `RESET_STREAM(CANCELLED=0x0)` 语音打断。 | `./examples/05_ai_voice_agent_demo.sh --smoke-check` |
| [`06_obs_rtmp_to_moq_demo.sh`](./06_obs_rtmp_to_moq_demo.sh) | 直播推流与合规录制闭环：端到端校验 `lunacast-recorder`（`has_active_recorder=true`、`.moqa`、CMAF fMP4、`0600` 权限、VOD 回放与 `--from-ms` DVR 精准定位）及零转码 `lunacast-rtmp-ingest`（OBS RTMP/RTMPS H.264/H.265/AAC-LC/Opus -> MOQT 与 `web/watch.html` 播放）。 | `./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check` |

## Native CLI 管道示例（`cmd/lunacast-cli`）

运行 `./scripts/test_cli_e2e.sh` 可自动端到端校验明文、`RFC 9605 SFrame` Annex-B 推拉 SHA-256 一致性、`fetch` 缓存拉取与 `probe --json`。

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
