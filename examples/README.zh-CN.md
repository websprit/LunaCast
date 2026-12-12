# LunaCast 可运行示例套件

[English](./README.md) | 简体中文

编译示例前，在仓库根目录执行 `git submodule update --init --recursive`。

所有脚本均从源码构建并在内存中生成临时密钥（零命令行明文密钥）。完整的视频会议使用、多端局域网联调及 Docker / Kubernetes / `systemd` 生产部署手册请见 [`docs/meeting-guide.zh-CN.md`](../docs/meeting-guide.zh-CN.md)。

| 脚本 | 场景说明 | 启动命令 |
| --- | --- | --- |
| [`01_single_node_jwt_room.sh`](./01_single_node_jwt_room.sh) | 单核鉴权 SFU、内置 `lunacast token` 签发 HS256 房间票据、房间 MSF `altGroup` 目录拉取、单向闭麦红线（远端解除闭麦返回 `403`）与即时踢人吊销。 | `./examples/01_single_node_jwt_room.sh` |
| [`02_cluster_4workers_cascade.sh`](./02_cluster_4workers_cascade.sh) | 单端口 4 进程纯 MoonBit 两级 CID 分流集群（`--workers=4 --dispatch=pure`）、同机 32B Loopback TCP L2 级联与客户端 UDP 端口迁移零丢包验证。 | `./examples/02_cluster_4workers_cascade.sh` |
| [`03_browser_simulcast_demo.sh`](./03_browser_simulcast_demo.sh) | 编译 Wasm-GC SDK 并一键拉起浏览器实时 Simulcast 会议室（`WebTransport` + `WS QMUX-v1` 降级 + Annex-B `WebCodecs` + 合成源兜底），自动打印 Alice（`180p+360p`）、Bob（`300 kbps` 限速切 `180p`）、Carol（不限速 `360p`）预填票据链接；加 `--smoke-check` 可执行非交互自检。 | `./examples/03_browser_simulcast_demo.sh` |
| [`04_browser_meeting_demo.sh`](./04_browser_meeting_demo.sh) | 支持局域网多机 HTTPS 的最小闭环浏览器多方视频会议示例（`web/meeting.html` + `meeting_dev_server.py`），可接入外部 Let's Encrypt 域名/短期公网 IP 证书并自动热重载，或自动使用 `mkcert` / `openssl` 局域网 IP SAN 证书；支持 720p/1080p Simulcast、H.265/H.264、Opus 48kHz AudioWorklet、1080p 屏幕共享、移动端竖屏自适应以及 `--smoke-check` / `--e2e`。 | `./examples/04_browser_meeting_demo.sh` |
| [`05_ai_voice_agent_demo.sh`](./05_ai_voice_agent_demo.sh) | 实时多模态 AI 语音 Agent（`ai_agent_echo.py` + `sdk/python`）：自动校验 HMAC 签名 `agent.dispatch` Webhook、MSF Catalog 自动发现、流式 48kHz TTS Subgroup 音频与 `eventtimeline` 字幕流、以及 `RESET_STREAM(CANCELLED=0x0)` 语音打断。 | `./examples/05_ai_voice_agent_demo.sh --smoke-check` |
| [`06_obs_rtmp_to_moq_demo.sh`](./06_obs_rtmp_to_moq_demo.sh) | 直播推流与合规录制闭环：端到端校验 `lunacast-recorder`（`has_active_recorder=true`、`.moqa`、CMAF fMP4、`0600` 权限、VOD 回放与 `--from-ms` DVR 精准定位）及零转码 `lunacast-rtmp-ingest`（OBS RTMP/RTMPS H.264/H.265/AAC-LC/Opus -> MOQT 与 `web/watch.html` 播放）。 | `./examples/06_obs_rtmp_to_moq_demo.sh --smoke-check` |

## Native CLI 管道示例（`cmd/lunacast-cli`）

运行 `./scripts/test_cli_e2e.sh` 可自动端到端校验明文、`RFC 9605 SFrame` Annex-B 推拉 SHA-256 一致性、`fetch` 缓存拉取与 `probe --json`。

```sh
# 推送按行分隔的 JSON 事件流（AI Agent / 实时遥测）
printf '{"role":"agent","text":"hello"}\n' | \
  ./_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe publish \
    --addr 127.0.0.1:4433 --ca-cert cert.pem \
    --ns ai/agent1 --track events --framing line --media-kind data

# 拉取房间缓存的 MSF Catalog 快照
./_build/native/release/build/websprit/lunacast/cmd/lunacast-cli/lunacast-cli.exe fetch \
  --addr 127.0.0.1:4433 --ca-cert cert.pem \
  --ns lunacast/v1/room/demo --track catalog --start-group 1 --end-group 1 --framing raw
```
