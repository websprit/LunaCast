# LunaCast 协议兼容矩阵

基线提交为 `56de354`，机器可读权威数据源为 [`protocol-matrix.json`](./protocol-matrix.json)。

| 协议 | 规范版本 | IETF 状态 | 实现要点 |
| --- | --- | --- | --- |
| MOQT Transport | `draft-ietf-moq-transport-23` | `wg-draft` | 控制/数据编解码、确定性 Fuzz、`SUBSCRIBE`/`FETCH`/`FILL_PARAMETERS`、命名空间发现与 `REQUEST_UPDATE` |
| WebTransport over HTTP/3 | `draft-ietf-webtrans-http3-17` | `wg-draft` | `SETTINGS_WT_ENABLED`、Extended `CONNECT`、Capsule、Datagram、严格 `Origin` 校验与 2 万组变异 Fuzz |
| LOC | `draft-ietf-moq-loc-05` | `wg-draft` | 7 项标准属性、单层 `IMMUTABLE_PROPERTIES (0x0B)`、私有扩展属性透传、E2EE 隐藏明文音量头模式 |
| MSF | `draft-ietf-moq-msf-02` | `wg-draft` | 独立与增量 Catalog、`validate_catalog`/`validate_delta`、500 步状态机等价测试与 `altGroup` 跨轨 Simulcast 切层 |
| SFrame E2EE | `RFC 9605` + `RFC 10079` | `standard` | 全部 8 套密码套件（`0x0001..0x0008`）、128 帧反重放、MoonBit <-> WebCrypto 位级同构 Epoch 棘轮与 PCS 轮换 |
| LunaCast 集群控制面 | 项目自研控制面 | `project-defined` | L1 CID/eBPF 分流、L2 回环与 L3 mTLS 级联、房间级吊销、`GOAWAY` 热迁移（不绑定未采纳的 `draft-lcurley-moq-cluster-01`） |

运行 `python3 scripts/check_protocol_matrix.py` 可校验 JSON 结构并基于严格正则核验所有绑定测试声明。
