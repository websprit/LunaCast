# LunaCast

[English](./README.md) | 简体中文

**LunaCast** 是一个采用纯 [MoonBit](https://www.moonbitlang.com/) 编写、基于严格 **Sans-I/O** 架构设计的 **MoQ（Media over QUIC）Relay 与 SFU**，面向亚秒级实时音视频分发与互动场景，同时覆盖 Native 服务端与 WebAssembly 浏览器客户端。

> **项目状态：Pre-Alpha / 早期初始化阶段**
>
> 当前仓库刚完成项目初始化与架构规划，底层传输验证与协议实现尚未完成，**暂不可用于任何生产环境**。

---

## 为什么做 LunaCast？

- **原生面向 MoQ，摆脱传统 WebRTC 历史包袱**：传统 WebRTC SFU 需要同时背负 `SDP + ICE + DTLS + SRTP + SCTP` 五层协议栈复杂度；MoQ（`draft-ietf-moq-transport`）直接将实时媒体发布/订阅构建在 **QUIC** 与 **WebTransport over HTTP/3** 之上。
- **一码多端（Native + Wasm 共享协议核）**：将 MOQT 编解码与会话状态机保持为严格无 I/O 依赖的纯 MoonBit 包，同一套核心逻辑既可编译为 **Native 服务端 Relay/SFU**，也可编译为 **极小体积的 Wasm 浏览器 SDK**（对接浏览器 `WebTransport` + `WebCodecs`）。
- **兼顾确定性内存与开发体验**：探索利用 MoonBit 的代数数据类型（ADT）、穷尽模式匹配、结构化并发与引用计数原生编译，在避开传统 STW GC 停顿与 Rust 借用检查器高心智负担的同时，构建高可靠实时媒体基础设施。
- **反哺 MoonBit 开源生态**：避免做成无法拆解的巨石服务，规划将关键基础设施（`webtransport-h3`、`moqt-core`、`moq-relay`）按职责拆分并沉淀回 `mooncakes.io` 生态。

---

## 架构总览

完整的 `v0.1.0` 工程架构蓝图（含冷热路径分离、`#valtype` 零堆分配转发、两级 QUIC-LB CID、全平台纯 MoonBit / Linux 可选 eBPF 双模式及分布式 `ClusterDirectory`）请见 [docs/architecture.zh-CN.md](./docs/architecture.zh-CN.md)。

LunaCast 将操作系统 I/O 与纯协议/路由逻辑彻底解耦：

```text
+-----------------------------------------------------------------------+
| L5: SFU 会议业务层（房间模型 / Token 鉴权 / Catalog 目录 / 大小流切换）  |
+-----------------------------------------------------------------------+
| L4: MoQ Relay 核心引擎（Sans-I/O：路由表 / 扇出 / Group 缓存 / 丢帧调度）|
+-----------------------------------------------------------------------+
| L3: MOQT 协议与会话层（Sans-I/O：Native 服务端与 Wasm 浏览器端共享）     |
+-----------------------------------+-----------------------------------+
| L2a: Raw QUIC 接入与级联           | L2b: HTTP/3 + WebTransport        |
|      （Native 客户端 / Relay 级联） |      （浏览器端接入必经通道）       |
+-----------------------------------+-----------------------------------+
| L1: QUIC 与 TLS 1.3 传输层（基于 moonquic + moontls 审计验证）          |
+-----------------------------------------------------------------------+
| L0: 原生 UDP 事件循环与多进程 Worker 调度池                              |
+-----------------------------------------------------------------------+
```

### 对齐规范

- **MOQT**：跟踪 IETF [`draft-ietf-moq-transport`](https://datatracker.ietf.org/doc/draft-ietf-moq-transport/)（面向最新 `-23` 草案及主流开源互操作配置演进）。
- **传输层**：同时规划 **Raw QUIC**（RFC 9000 / RFC 9221 Datagram）与 **WebTransport over HTTP/3**（Extended `CONNECT` + Capsule），确保原生端与现代浏览器均可直接接入。

---

## 显式工程权衡（Design Trade-offs）

用一门年轻语言做实时媒体服务端，必须把运行时边界摆在台面上设计：

1. **以多进程 Worker 换取多核扩展与崩溃隔离**：MoonBit 当前原生运行时为单线程协作式事件循环 + 非原子引用计数。LunaCast 采用类似 **mediasoup 的多进程单线程 Worker 模型**（房间级分片或 `SO_REUSEPORT` 路由），既吃满多核 CPU，又将单节点异常隔离在房间子集内。
2. **密码学层保留可插拔接口**：纯 MoonBit 软实现 AEAD 带来零外部依赖与跨 Wasm 复用的优势，但无法直接使用 CPU 的 AES-NI / ARMv8 Crypto 指令。项目通过 Trait 隔离加解密边界——默认纯 MoonBit 跑通全链路，若基准压测遇到加密带宽瓶颈，可平滑外挂硬件加速后端。
3. **零拷贝扇出与慢消费者隔离**：上游媒体数据通过引用计数共享只读 `Bytes` 切片向多路订阅端扇出，避免按观众数线性拷贝；下游拥塞时严格按优先级调度，优先保音频并对积压的旧视频 Group 发送 `RESET_STREAM` 跳转至最新关键帧，防止单人弱网拖垮整房。
4. **Sans-I/O 模糊测试与形式化验证**：核心解析与状态机完全脱离网络 I/O，计划结合 `moonbitlang/quickcheck` 对畸形字节流做模糊测试，并探索使用 `moonc-prove` 对关键状态机与边界不变式进行验证。

---

## 规划中的模块拆分

| 模块 | 职责说明 | 目标后端 |
| --- | --- | --- |
| `webtransport-h3` | 基于 HTTP/3 的 Extended `CONNECT`、WebTransport 流/数据报解复用与 Capsule 协议 | Native |
| `moqt-core` | 纯 Sans-I/O MOQT 编解码、增量 Subgroup 解析器与会话状态机 | Native、Wasm |
| `moq-relay` | Pub/Sub 路由表、订阅汇聚、环形 Group 缓存、Late-Join / `FETCH` 与拥塞裁剪 | Native |
| `lunacast-sfu` | 房间命名空间鉴权、Catalog 轨道发现、Simulcast 切层策略与多 Worker 调度 | Native |
| `lunacast-wasm` | 浏览器端 SDK，将 `moqt-core` 桥接至浏览器 `WebTransport` 与 `WebCodecs` | Wasm / JS |

---

## 开发路线图（Roadmap）

- [x] **Phase 0 — 项目初始化**：仓库搭建、架构边界定义与中英文文档。
- [x] **Phase 1 — 传输层地基验证与压测**：完成 `moonquic` + `moontls` + `moonhttp/http3` 源码与 API 审计、QUIC Datagram / `RESET_STREAM` 验证与单核实测（`ChaCha20-Poly1305` 1.12 Gbps 双工 / 671 Mbps 全栈，见 `cmd/phase1_probe`）。
- [ ] **Phase 2 — WebTransport over HTTP/3**：基于 `moonhttp/http3` 实现服务端 WebTransport，跑通 Chrome 原生 `new WebTransport(...)` 直连收发流与数据报。
- [ ] **Phase 3 — Sans-I/O MOQT 协议核**：实现控制消息、增量式 Subgroup/Datagram 编解码、会话状态机、`quickcheck` 模糊测试及外部 MoQ 实现互操作验证。
- [ ] **Phase 4 — MoQ Relay 转发引擎**：实现订阅汇聚、零拷贝扇出、环形 Group 缓存与 `FETCH`、慢端隔离和按优先级丢帧。
- [ ] **Phase 5 — SFU 会议层与浏览器 Wasm SDK**：补齐房间鉴权、Catalog 轨道目录、Simulcast 切层，并提供 Chrome `WebTransport + WebCodecs` 端到端实时音视频 Demo。
- [ ] **Phase 6 — 多核扩展、集群级联与可观测性**：多进程 Worker 编排、Relay-to-Relay 级联、Prometheus 指标导出与自动化压测工具。

---

## 开发环境要求

本项目面向 **MoonBit `v1.0.0-rc1` 及以上版本**（支持 macOS Apple Silicon / Linux x86-64 & ARM64）。

工具链安装方式请参考 [MoonBit 官方下载指南](https://www.moonbitlang.com/download/)。

---

## 开源协议

本项目基于 [Apache License 2.0](./LICENSE) 开源。
