# LunaCast Runnable Examples / 可运行示例套件

All scripts build from source and allocate ephemeral secrets in memory (zero plaintext CLI secrets).

| Script | Scenario / 场景说明 | Command |
| --- | --- | --- |
| [`01_single_node_jwt_room.sh`](./01_single_node_jwt_room.sh) | Single-node authenticated SFU, built-in `lunacast token` HS256 JWT minting, synthesized MSF `altGroup` catalog fetch, one-way Mute redline (`403` on remote Unmute), and instant Kick revocation.<br>单核鉴权 SFU、内置 `lunacast token` 签发票据、房间 MSF 目录拉取、单向闭麦红线与踢人吊销。 | `./examples/01_single_node_jwt_room.sh` |
| [`02_cluster_4workers_cascade.sh`](./02_cluster_4workers_cascade.sh) | 4-Worker single-port pure-MoonBit CID router cluster (`--workers=4 --dispatch=pure`), 32B Loopback TCP L2 cascade fan-out, and live QUIC client UDP port migration.<br>单端口 4 进程纯 MoonBit 两级 CID 分流集群、同机 32B Loopback 级联与客户端端口迁移零丢包验证。 | `./examples/02_cluster_4workers_cascade.sh` |
| [`03_browser_simulcast_demo.sh`](./03_browser_simulcast_demo.sh) | Compiles `web/lunacast_wasm.wasm` and launches a live browser conferencing stage (`WebTransport` + `WS QMUX-v1` fallback + Annex-B `WebCodecs` + synthetic canvas fallback) with pre-minted URLs for Alice (`180p+360p` Simulcast), Bob (`300 kbps` capped -> `180p`), and Carol (uncapped -> `360p`).<br>编译 Wasm-GC SDK 并一键拉起浏览器实时 Simulcast 会议室（打印 Alice/Bob/Carol 预填票据链接；加 `--smoke-check` 可执行非交互自检）。 | `./examples/03_browser_simulcast_demo.sh` |
