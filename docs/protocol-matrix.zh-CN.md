# LunaCast 协议兼容矩阵

基线提交为 `56de354`，机器可读权威数据源为 [`protocol-matrix.json`](./protocol-matrix.json)。

| 协议 | 规范版本 | IETF 状态 | 实现要点 |
| --- | --- | --- | --- |
| MOQT Transport | `draft-ietf-moq-transport-23` | `wg-draft` | 控制/数据编解码、确定性 Fuzz、`SUBSCRIBE`/`FETCH`/`FILL_PARAMETERS`、Range Filters（`0x25-0x29` + `MAX_FILTER_RANGES`）与 `REQUEST_UPDATE` |
| WebTransport over HTTP/3 | `draft-ietf-webtrans-http3-17` | `wg-draft` | `SETTINGS_WT_ENABLED`、Extended `CONNECT`、`WT_MAX_DATA`/`WT_MAX_STREAMS` 动态信用（`--wt-max-sessions`）、严格 `Origin` 校验与 2 万组 Fuzz |
| LOC | `draft-ietf-moq-loc-05` | `wg-draft` | 7 项标准属性、`IMMUTABLE_PROPERTIES (0x0B)`、Private Properties（`0x0A`）、E2EE 隐藏音量头与单轨 SVC `LID+TID` 联合裁剪 |
| MSF | `draft-ietf-moq-msf-02` | `wg-draft` | 独立与增量 Catalog、`validate_catalog`（防明文 `trackBaseKey` 泄露）、`eventtimeline`（`0x7B`）与 `mediatimeline`（显式/模板 + Seek）及 `altGroup` 切层 |
| SFrame & Secure Objects | `RFC 9605` + `RFC 10079` + `moq-secure-objects` | `standard` / `wg-draft` | 全部 8 套 SFrame 套件、128 帧反重放、MoonBit <-> WebCrypto Epoch 棘轮/PCS 与 3 套 `moq-secure-objects` 套件 |
| LunaCast 集群控制面 | 项目自研控制面 | `project-defined` | L1 CID/eBPF 分流、L2 回环与 L3 mTLS + 三级 `--cascade-reannounce` 树状级联、房间级吊销、`agent.dispatch`、`e2ee-ctrl` 管理员守卫、`GOAWAY` 热迁移 |
| 归档录制与 RTMP 推流 | `.moqa` / CMAF fMP4 / S3 SigV4 / RTMP 1.0 + Enhanced RTMP | `project-defined` | 无损 `.moqa` 与增量 `mediatimeline` DVR 定位（`--from-ms`）、每 GOP CMAF fMP4（`0600`）、防 DNS 重绑定/IPv6 SSRF 的 S3 Multipart、零转码 H.264/H.265/AAC-LC/Opus 推流 |

运行 `python3 scripts/check_protocol_matrix.py` 可校验 JSON 结构并基于严格正则核验所有绑定测试声明。

## 直播交付验证

下表逐项对应 [Linux 实测记录](./build-and-interop.zh-CN.md)。控制用例记录请求响应，媒体阶段还逐一比对发出和收到的对象。

| 路径 | 阶段 | 通过条件 |
| --- | --- | --- |
| 直接 PUBLISH | `multi` | 直接发布的对象跨 Worker 送达，载荷和顺序符合预期。 |
| 命名空间公告 | `missing`、`multi-missing`、`recovery`、`multi-recovery` | 缺轨且不等待时返回 16，显式等待到期返回 2，均不输出字节。原发布者被强制终止后，在同一中继上由新发布者交付首个及后续对象。 |
| 等待中的订阅 | `late`、`multi-late` | CLI 在公告前已连接，并在非零等待期限内收到前两个片段。 |
| 多发布者 | `owners`、`multi-owners`、`multi-local-owners` | 6 个发布者公告相同命名空间，仅匹配源发送数据。单元测试另行区分流额度耗尽与轨道不存在。 |
| 跨 Worker 拉流 | `multi-announce`、`multi-wt-pub`、`multi-wt-sub` | 两个 Worker 都观察到对象。区分上游确认与首帧到达，核对字节和顺序，并覆盖 WebTransport 发布与订阅两个方向。 |
| 等待和交接 | `stale-late`、`wrong-first` 及对应的 `multi-` 阶段 | 旧源强退或同命名空间中只有其他轨道时，等待正确的新源并核对前两个对象。 |
| 持续交付 | `additional`、`multi-additional` | 第二名公告者收到一次匹配请求，原源的前五个对象连续交付。 |
| 跨 Worker 文件 | `scripts/test_cluster_process.mbtx` | 直接文件、立即写入、延迟接入和确认后再发送逐字节核对，另测首组过期、缓存期限和进程信号。 |
