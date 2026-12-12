# LunaCast 极致性能分布式工程架构蓝图（v0.2.0）

[English](./architecture.md) | 简体中文

![LunaCast v0.2 全景架构图](./architecture-overview.svg)

> [!IMPORTANT]
> 本蓝图确立三条不可妥协的最高工程铁律：**性能第一、内存尽可能少用、调用链路尽可能短**。
> 在此铁律下，全系统围绕四项硬指标展开设计：
> 1. **协议标准**：锁定 IETF **`draft-ietf-moq-transport-23`** + **MSF Catalog** + **LOC（Low Overhead Container）**；
> 2. **冷热路径物理分离**：控制面保持清晰抽象与强类型校验；媒体转发热路径**零动态 Trait 虚派发、零中间事件数组分配、原字节切片直通**，单对象转发压缩至 **$\le 4$ 次直接调用**；
> 3. **极致内存预算**：单连接常驻内存目标 **`< 64 KiB`**，音频轨道 `0 B` 缓存，单连接队列硬顶 `128 KiB`，全 Worker 级全局内存硬水位防 OOM；
> 4. **分布式与跨平台原生**：从首日面向 **多实体机、多 VM、Kubernetes** 设计，MVP 优先保障 **Linux / macOS** 原生构建（同时为 **Windows** 预留清晰跨平台扩展槽位），单二进制部署，消除多余进程与多余网络跳数。

---

## 1. 实测物理边界与性能铁律

基于 **Phase 1 `--release` 实测数据**（`moonc v1.0.0-rc1`，Apple Silicon 单核）与运行时源码审计，确立 6 条硬件级约束：

| 物理约束 | 实测 / 源码核查事实 | 强制性能优化决策 |
| --- | --- | --- |
| **单线程非原子 RC** | 运行时事件循环与引用计数均为无锁单线程实现，无原子指令开销，但高频短命堆对象会触发 `moonbit_malloc` 与 `moonbit_cycle` 扫描 | 热路径数据结构广泛采用 **`#valtype` 值类型**（栈上/平铺数组内联，**0 堆分配、0 RC 头**）；用密集 `Int32` SlotMap 下标替代热路径 `Map` 哈希查询 |
| **纯软件加密极限** | 1-RTT 双工加解密：`ChaCha20-Poly1305` **1.12 Gbps**（全栈同核 **671 Mbps**）；`AES-128-GCM (ct64)` **379 Mbps** | TLS 1.3 服务端强制将 **`ChaCha20Poly1305` 置顶**（性能提升 2.96x）；保留 `moonquic` `@spec.Aead` 槽位供未来按需挂接硬件加速 |
| **UDP 拷贝与循环热点** | Phase 1 探针使用 `Bytes::makei` 逐字节拷贝 + 单协程串行超时等待，吞吐从 671 Mbps 跌至 67 Mbps（双向 134 Mbps） | L0 驱动采用**读写协程解耦 + 块拷贝/零拷贝转 `Bytes`（`Bytes::from_array` / `unsafe_reinterpret_as_bytes`）+ 批排空 socket** |
| **QUIC 流调度局限** | `moonquic/stream::Scheduler` 仅支持纯 Round-Robin（不支持 RFC 9218 流优先级） | 严禁将大量视频塞入 QUIC 发送队列；Relay 维持单流 **`16~24 KiB` 低水位喂包** + LOC 两级精细裁剪 |
| **进程与跨 Worker 开销** | 多一个常驻进程即多一份运行时内存与一跳 IPC；同机再跑一遍 QUIC/MOQT 编解码既耗 CPU 又拉长链路 | **单二进制架构**：取消独立 `agent` 进程（由 Worker 0 内置轻量控制协程）；同机跨 Worker 走 **`127.0.0.1` Loopback TCP + 32 字节定长直通帧**（零加密、零 Varint 重编解码，Linux/macOS/Windows 三端一致） |
| **多核 UDP 路由与语言纯粹性** | 默认 `SO_REUSEPORT` 4-tuple 哈希在客户端切换网络或 Worker 变动时引发断流雪崩；同时 Linux eBPF 需要可选 C 字节码，不可破坏纯 MoonBit 构建 | 采用匹配 `moonquic` 固定 `cid_size = 8` 的**私有两级 8B 路由 CID（`NodeId + WorkerSlotId`，参考 QUIC-LB 首字节轮转位）**并提供双分流模式：**全平台（含 Linux）默认支持纯 MoonBit 模式（`--dispatch=pure`，零 C 编译依赖）**；Linux 高密生产可选开启 **`--dispatch=ebpf`** 内核零跳加速 |

---

## 2. 极短调用链路：冷热路径物理分离

传统分层架构的通病是在热路径叠 6~7 层抽象和中间事件数组。LunaCast 严格切分**媒体热路径（Hot Path）**与**控制冷路径（Cold Path）**：

```mermaid
flowchart LR
    subgraph HotPath["媒体热路径: 零虚表 / 零中间数组 / 原字节直通 (<= 4 步)"]
        U1["1. UDP Recv / 批排空"] --> Q1["2. moonquic 解密"]
        Q1 --> P1["3. 静态剥头 + Subgroup 切片解码 (产 #valtype ObjectChunk)"]
        P1 --> R1["4. RelayEngine SlotMap 直访扇出 -> 下游低水位 write + UDP Send"]
    end

    subgraph ColdPath["控制冷路径: 低频高内聚 (Seam 抽象 + 严格校验)"]
        C1["TLS 握手 / WebTransport CONNECT / JWT 鉴权"]
        C2["MOQT SETUP / SUBSCRIBE / PUBLISH_NAMESPACE / FETCH"]
        C3["MSF Catalog 聚合 / 活跃发言人计算 / Simulcast 切层"]
        C4["ClusterDirectory (etcd / Redis / Gossip) / GOAWAY 排空"]
    end

    P1 -.->|"仅控制流或首包注册"| C2
    C2 -.->|"绑定 TrackId(SlotKey) 与直通路由表"| R1
    C3 -.->|"更新订阅状态与优先级"| R1
```

### 热路径 5 条性能禁令（写代码前即锁定）

1. **禁止热路径动态 Trait 对象（`&Trait`）**：传输层直通调用使用 `ActivePeerConn` 上的静态字段（`is_wt` / `wt_session_id` / `wt` 及独立 `ws_qmux` 路径）与定长 32 字节 `LoopHeader` 回环帧，编译器直接内联消除间接跳转；Seam Trait 仅用于冷路径（`ClusterDirectory`）与测试替身。
2. **禁止每包分配中间 `Array`**：不构造每包 `Array[ObjectProperty]` 或重组缓冲；流读取器收到数据块后直接原地游标扫描，将零拷贝 `ObjectChunk` / `FastObjectRef` 值直推 `RelayEngine::on_object_chunk(...)` / `RelayEngine::on_fast_object(...)`。
3. **Wire Pass-Through（原字节透传，禁止“解码再重编码”）**：
   - 上游发来的 MOQT `ObjectProperties` 字节段与媒体 `Payload` 字节段均保持原样不可变；
   - 解析器只做**只读扫描**，提取出 **24 字节 `#valtype struct LocFastMeta`**（`timescale`、`timestamp` 与打包的帧标记/音量位），**0 堆分配**；MOQT 读取器本身只交出零拷贝 `ObjectChunk` 视图，`loc` 按需解析属性；
   - 向 100 路下游扇出时，直接将原字节 `raw_props` + `payload` `BytesView` 切片按需拼入下游 Subgroup 流，**免去 100% 重复编解码开销**！
4. **热路径零字符串 / 零 `Map[Bytes, ...]` 查找**：
   - `FullTrackName` 仅在控制面 `PUBLISH` / `SUBSCRIBE` 时查一次 `NamespaceTrie` 并分配世代句柄 **`TrackId(SlotKey)`**、**`PeerId(SlotKey)`**；
   - 媒体流建立后，会话的 `track_alias -> TrackId` 与 `RelayEngine` 内的下游列表全部为**扁平密集数组直访（带 32 位防 ABA 世代号的 `SlotMap[T]`）**，$O(1)$ 无哈希碰撞、极高 CPU Cache 命中率。
5. **共享只读 `BytesView` + `#valtype` 描述符**：
   ```moonbit
   ///| 世代密集句柄（0 堆分配，防止槽位复用引发 ABA 访问）
   #valtype
   pub(all) struct SlotKey {
     idx : Int32
     gen : UInt32
   }

   ///| LOC 快捷元数据（24 字节，只含标量，`loc` 按需解析）
   #valtype
   pub(all) struct LocFastMeta {
     timescale : UInt64
     timestamp : UInt64
     packed : UInt64         // 存在位 + RFC 9626 帧标记字节 0..3 + RFC 6464 音量字节
   }

   ///| 单个对象的零拷贝分片（`SubgroupReader` / `FetchReader` / Datagram）
   #valtype
   pub(all) struct ObjectChunk {
     delivery : Delivery     // Subgroup | Datagram | Fetch
     track_alias : UInt64    // `relay` 将其映射为 TrackId(SlotKey)
     request_id : UInt64     // 仅 Fetch 流使用
     group_id : UInt64
     subgroup_id : UInt64
     object_id : UInt64
     priority : Byte
     default_priority : Bool
     end_of_group : Bool
     status : UInt64
     properties : BytesView  // 首个分片携带完整属性，原样透传
     payload_len : Int32
     offset : Int32
     data : BytesView        // 指向收到数据块的零拷贝视图；载荷从不重组
   }
   ```

---

## 3. 极致内存控制预算（拒绝 Bufferbloat 与 OOM）

严格按**单连接预算 + 单轨道预算 + 全 Worker 全局硬天花板**三层限流，确保内存随并发线性且极低增长：

| 资源项 | 预算硬指标 | 省内存工程机制 |
| --- | --- | --- |
| **单活跃连接常驻内存** | **`< 64 KiB / conn`**（1,000 并发约 ~64 MiB） | 预分配连接槽位池；禁用 HTTP/3 QPACK 动态表（`table_capacity = 0`，立省每连接数十 KiB 动态表内存）；收发复用固定 64 KiB 共享 scratch 缓冲池 |
| **音频轨道 TrackCache** | **`0 B`（默认不缓存）** | 实时互动语音绝不回放历史音频，纯直通转发，零缓存占用 |
| **视频轨道 TrackCache** | **SFU 默认仅留当前 Group 关键帧 `Object 0`（上限 `512 KiB / track`，代码默认 `525,312 B` 含 `1 KiB` 头部余量）；直播模式可配至 `1 MiB`** | 仅保留秒开所需的最新关键帧与当前活跃帧指针；超过上限按整 Group 立刻释放引用 |
| **单下游发送待发队列** | **硬上限 `128 KiB` 与 `128` 活跃流 / 对端** | `PeerPacer` 对单订阅端实施 `128 KiB`（2 Mbps 下 500ms）与 `128` 并发流双顶限制，超限触发 Level 1/2 裁剪 |
| **QUIC 默认流控预算** | **单连接 `256 KiB` / 单流 `64 KiB` / 双向 `32` + 单向 `32`** | `QuicServerConfig::default` 紧缩多租户窗口（`max_connections = 16,384`）；`high_throughput` 配置为 `16 MB`（`16,000,000 B`）/ `960 KiB` / 双向 `128` + 单向 `128` 流 |
| **QUIC 层单流写入水位** | **`16~24 KiB / stream`** | 避免数据沉底进 `moonquic` 内部缓冲，既省内存又夺回流优先级控制权 |
| **Worker 级全局缓存总闸** | **默认 `64 MiB / Worker`（可配）** | 所有 `TrackCache` 共享 `GlobalCacheBudget`（$O(1)$ 侵入式双向链表 LRU），触顶自动淘汰空闲缓存组防 OOM |
| **WebTransport 抢发流暂存** | **每连接最多 `8` 条流 / `16 KiB` / `1s`；挂起 CONNECT `4` / 请求头 `8` / 事件队列 `4096`** | 防恶意客户端在 `CONNECT` 前抢发 `0x54`/`0x41` 流、投递超大或挂起请求头、或泛洪控制帧耗尽内存 |
| **MOQT 会话解析缓冲** | **`max_data_streams x (max_object_properties + 64 B)` + `256 KiB` 请求流重组 + 1 条控制消息（默认最坏约 0.6 MiB / conn）** | 载荷以零拷贝分片交付、从不重组；只复制跨数据块的对象头；请求流超出共享预算即以 `EXCESSIVE_LOAD` 重置该流 |

---

## 4. 分布式拓扑与极短跨机/跨核路径

```mermaid
flowchart TD
    subgraph Clients["接入客户端"]
        Browser["浏览器 (WebTransport + WebCodecs + lunacast_wasm)"]
        Native["Native 端 (Raw QUIC)"]
    end

    subgraph Ingress["集群入口 (可选 Anycast / XDP / 云 QUIC LB)"]
        L4["L4 入口: 读 8B CID.NodeId 直达目标节点 (0 状态)"]
    end

    subgraph Control["分布式目录 (Seam 5: ClusterDirectory)"]
        Dir["etcd v3 HTTP / Redis RESP2 / 认证 UDP Gossip / Standalone"]
    end

    subgraph NodeA["单二进制节点 A (物理机 / VM / K8s Pod, NodeId=1)"]
        DispA["分流模式: --dispatch=pure (三端纯 MoonBit cid_router) | --dispatch=ebpf (Linux 可选内核零跳)"]
        WA0["Worker 0 (媒体核 + 内置轻控制协程, 省掉独立 Agent 进程)"]
        WA1["Worker 1 (纯媒体核)"]
    end

    subgraph NodeB["单二进制节点 B (NodeId=2)"]
        DispB["分流模式: pure (纯 MoonBit) | ebpf (Linux 可选)"]
        WB0["Worker 0 (媒体核 + 内置轻控制协程)"]
    end

    Browser --> L4
    Native --> L4
    L4 -->|"CID.NodeId=1"| DispA
    L4 -->|"CID.NodeId=2"| DispB
    DispA -->|"CID.WorkerSlotId"| WA0
    DispA -->|"CID.WorkerSlotId"| WA1
    DispB -->|"CID.WorkerSlotId"| WB0

    WA0 <-->|"租约 / Watch (仅 1 条控制连接/节点)"| Dir
    WB0 <-->|"租约 / Watch (仅 1 条控制连接/节点)"| Dir
    WA0 <-->|"L2 同机级联: Loopback TCP 32B 定长直通帧 (免加密/免重编码)"| WA1
    WA0 <-->|"L3 跨机级联: Raw QUIC MOQT (mTLS + ChaCha20, 单轨单次汇聚)"| WB0
```

### 4.1 削减跳数的四项关键设计
1. **单二进制、零多余进程**：取消独立的 `lunacast-agent` 常驻进程。每个节点由 **`Worker 0`** 独占维护与 `ClusterDirectory`（etcd / Redis / Gossip）的 1 条外部连接，经 `LoopHeader` 控制帧（`loop_op_dir_*`）向 `Worker 1..N-1` 广播目录增量并代理发布/撤回兄弟命名空间路由；监管器通过 `--supervisor-ctrl` 监控并在子进程崩溃时自动重启恢复；`workers = 1` 时单进程直绑 UDP，**全程 0 IPC 跳数**。
2. **房间亲和优先（95% 流量零跨核）**：常规互动会议（1~50 人）通过接入 URL / 信令将同房成员优先定向到同一 Worker 进程，**直接走 Level 1 进程内零拷贝直通（0 网络跳、0 序列化）**；仅在大房间跨核或客户端随机落入不同 Worker 时才触发级联。
3. **Level 2 同机跨 Worker：32 字节定长直通帧（砍掉二次协议栈！）**：
   - 同机 Worker 均为同版本可信进程，基于全平台统一的 `127.0.0.1` Loopback TCP（`TCP_NODELAY` + 启动随机 256-bit HMAC 握手），使用**定长 32 字节二进制帧头 + 原始 `raw_props` + `payload` 直通**：
     ```text
     [Magic: 2B][Op: 1B][Flags: 1B][TrackSlot: 4B][GroupId: 8B][SubgroupId: 4B][ObjectId: 4B][Priority: 1B][Status: 1B][LocFlags16: 2B][PropsLen: 2B][PayloadLen: 2B]
     ```
   - 相比在同机再走一遍 QUIC/MOQT：**免二次加密、免 Varint 编解码、免流状态机重建**，三操作系统（Linux / macOS / Windows）零代码分叉且吞吐轻松突破 10 Gbps。
4. **Level 3 跨机 / 跨 VM / 跨 K8s Pod：标准 Raw QUIC MOQT 单次汇聚**：
   - 节点 B 无论有多少 Worker、多少观众订阅节点 A 的 Track `T`，节点 B 按一致性映射选定 1 个汇聚类 Worker 向节点 A 发起 **1 次 Raw QUIC MOQT `SUBSCRIBE`**（mTLS + `ChaCha20-Poly1305` 优先），拉回后在本机走 Level 2 极速扇出，将跨机带宽与加密 CPU 压至 $O(1)$；
   - 携带 `OriginNodeId` 与 `HopLimit`（默认 4）严格防环路。

### 4.2 路由租约与恢复

- Worker 0 按命名空间合并本机发布者，在最后一个发布者离开后撤销路由。默认租期 10 秒，约每 3.33 秒续租。写入确认后才记为成功，普通路由写入失败时按 200 毫秒至 2 秒退避重试。
- 同一节点的 Worker 需运行相同版本。除即时增量外，各 Worker 每 3 秒发送一次分块的所有权快照（L2 操作码 `0x17`），Worker 0 同时接收各进程的 L3 拉流需求。接收端只应用完整快照，10 秒没有更新则移除该 Worker 的所有权。Worker 0 每 5 秒及同伴重启后刷新远端目录镜像。
- 三级级联最多跟踪 256 个聚合前缀。首次公告及路径变更按先进先出顺序共享令牌桶，续租和撤销各自独立调度。本地发布者优先。实际容量还受后端写入延迟限制。
- 通过 `lunacast_route_leases` 查看普通和级联路由的待处理、有效及已过期数量，结合 `lunacast_route_write_failures_total` 识别写入失败。指标反映 Worker 最后一次确认的状态，目录丢失数据后，指标与实际状态之间可能存在短暂差异。
- `server/directory_sync.mbt` 负责心跳和增量同步，`route_leases.mbt` 管理普通路由，`route_owners.mbt` 处理同机所有权，`route_mirror.mbt` 刷新远端镜像。L2 控制写入超时为 250 毫秒，连接与握手共用 1 秒。一次性的撤权、静音、房间和排空广播可绕过连接失败后的 500 毫秒退避。Worker 重启后若回放失败，下次按最新策略和房间状态重试。
- 每条 L3 连接单独分配内部 Relay 对端，允许多个源站同时使用轨道别名零。原生与 Mesh 客户端在 FIN 后通告补充的流额度。使用固定版本的 MoonQUIC 分支时，单路径客户端额外记录通过验证的应用数据包，用于判断连接是否空闲。连接时钟从建连时起算，Relay 缓存过期时间仍使用 Worker 时钟。
- QUIC 和 WebSocket 共用 `media_rate_limiter.mbt` 和 `sfu_demand.mbt`。每个连接分别累计不足 1 字节的限速额度，每次 SFU 调度只为每条视频轨解析一次分层信息。Worker 0 可以读取原有 312 字节及新增 392 字节的指标快照。

---

## 5. 私有两级 8B 路由 CID 与三操作系统平台矩阵

### 5.1 8 字节私有两级集群 CID 编码（Day 1 统一单机与集群）

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|Rot|Chk5 |       Obfuscated NodeId (16 bits)       | ObfWorkId |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                    32-bit OS CSPRNG Nonce                     |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

- **协议边界声明**：`moonquic::Endpoint` 固定 `cid_size = 8`，无法承载 `draft-ietf-quic-load-balancers-22` 所需的 16 字节 AES-ECB 分组。LunaCast 因此采用参考 QUIC-LB 3-bit `Config Rotation` 前缀（`Rot`）的**私有两级 8B 路由格式**，首字节不保留常量版本指纹，由外层 L4 网关与 `cid_router` 直接解码。
- `NodeId`（16-bit，最高 65,535 节点）与 `WorkerSlotId`（8-bit，单机最高 256 核）将每条 QUIC 连接固定到所属主机与 Worker，在 Wi-Fi/5G 迁移及相邻进程重启时保持 **0 重路由、0 断流**；QUIC v1 与 v2 的 `Initial` 及 `0-RTT` 长头包均走 Initial 路由路径，不误丢 `0-RTT`。
- `obfuscated_route = (NodeId || WorkerSlotId) ^ splitmix64_24(cluster_secret, nonce32)` 使用完整 **32-bit OS CSPRNG Nonce** 并附带 4,096 槽本地防重环（`CidGenerator` 遇 CSPRNG 故障直接报错，绝不静默退回计数器或硬编码默认密钥）。5-bit `Chk5` 仅作快速噪声过滤（$1/32$ 误包过滤），不承担密码学认证；eBPF 可在 $O(1)$ 无循环指令内解码。

### 5.2 Linux / macOS 主力目标与 Windows 扩展槽位

| 维度 | Linux（主力生产：实体机 / VM / K8s） | macOS（主力开发 / 边缘轻节点） | Windows（MVP 后扩展槽位） |
| --- | --- | --- | --- |
| **构建链 / I/O 引擎** | `moonc native` + GCC/Clang / `epoll` | `moonc native` + Apple Clang / `kqueue` | `moonc native` + **MSVC** / `IOCP` |
| **单端口多核 UDP 分流** | **双模式显式切换**：<br>1. `--dispatch=pure`（**纯 MoonBit 模式**，默认，零 C 依赖、无需特权，走纯 MoonBit `cid_router`，内置 4,096 槽 8 路 15s-TTL 握手亲和表与零分配 `sockaddr` 哈希）；<br>2. `--dispatch=ebpf`（已通过 `driver/ebpf_reuseport.c` 原始 `bpf()` 系统调用与抽象 Unix 套接字 `SCM_RIGHTS` 直接集成进 `cmd/lunacast` 主进程，零 `-lbpf` 动态库依赖实现 `SO_ATTACH_REUSEPORT_EBPF` 内核零跳直通；附加 `--ebpf-fallback=true` 可在无 `CAP_BPF` 环境自动回退 `pure`） | `--dispatch=pure`（纯 MoonBit 用户态前置 `cid_router`，同构 CID 解码） | `--dispatch=pure`（复用同一套纯 MoonBit `cid_router`） |
| **单核极简部署** | `workers = 1` 单进程直绑 UDP（0 路由跳） | `workers = 1` 单进程直绑 UDP（0 路由跳） | `workers = 1` 单进程直绑 UDP（0 路由跳） |
| **同机跨 Worker 通道** | `127.0.0.1` Loopback TCP（32B 定长直通） | `127.0.0.1` Loopback TCP（32B 定长直通） | `127.0.0.1` Loopback TCP（32B 定长直通） |

---

### 5.3 公网 QUIC 监听器

`driver.run_server_transport` 在启动时选择一个引擎。Worker 通过 `QuicPeer` 消费事件、开启流、发送数据报、采样拥塞并向中继调度器反馈。四种引擎共用 MoonBit 的 WebTransport、MOQT、认证和 SFU 逻辑。MoonQUIC 适配器封装原有 UDP 端点。可选的 [Linux 插件](./quic-engines.zh-CN.md) 自行管理套接字与 TLS 上下文。路由 CID、代理封装、eBPF 分发、原生客户端和 mTLS Mesh 继续使用 MoonQUIC。

插件 ABI 采用监听器内唯一的连接键与 QUIC 流 ID。插件只在轮询时同步回调，桥接层在事件循环线程复制借用的数据，每批上限 32 MiB，超限时关闭受影响连接。对端取消媒体流时释放对应调度槽位。各引擎对未确认字节的可见性不同，分析队列计数时需结合接收端交付率。插件缓冲区和工作线程会额外消耗内存与 CPU。

## 6. 核心协议层实现要点（对齐 2026 最新 IETF 标准）

### 6.1 `webtransport_h3`（浏览器接入，独立可拆包）
- 构建在 `moonbitstack/moonhttp/http3` 之上，对齐 **`draft-ietf-webtrans-http3-17`** 并向后兼容现网 Chrome 草案：
  - 控制流宣告 `QPACK_MAX_TABLE_CAPACITY (0x01) = 0`、`QPACK_BLOCKED_STREAMS (0x07) = 0`、`ENABLE_CONNECT_PROTOCOL (0x08) = 1`、`H3_DATAGRAM (0x33) = 1`、**`SETTINGS_WT_ENABLED (0x20b8933b) = 1`**，并按 `max_sessions` 同步宣告旧草案设置（`0x2b603742 = 1`、`0xc671706a`、`0x14e9cd29`）；
  - 同时接受 `:protocol = "webtransport-h3"`（draft-17）与 `"webtransport"`（Chrome 兼容），支持 RFC 9651 `wt-available-protocols` / `wt-protocol` 协商，延迟处理 `CONNECT` 直至收到客户端 `SETTINGS`（§7.1），未协商 WT 流控时默认强制 **`max_sessions = 1`**（§5.1，超限以 `H3_REQUEST_REJECTED` 重置），支持 `Origin` 白名单校验（`403`），拒绝畸形/重复/错序伪头及非零 QPACK 编码流指令，并校验 `session_id % 4 == 0`；
  - 实现 §4.4 错误码双向映射（`wt_app_code_to_h3` / `h3_code_to_wt_app`）、`CLOSE_WEBTRANSPORT_SESSION (0x2843)` 严格 UTF-8 / `<= 1024 B` / 关闭后追加数据校验、`DRAIN_WEBTRANSPORT_SESSION (0x78ae)`、连接错误终止隔离以及 64 槽直索引流快表。
- 流解复用：`0x54`（WT 单向流）与 `0x41`（WT 双向流）读取 `session_id` 后直接绑定至连接槽位，后续数据**跳过 HTTP/3 帧层直通 `moqt` 热路径**；Datagram 剥离 `quarter_stream_id` 后直通。
- **底层传输限制**：`moonquic` 尚未实现 draft-17 §4.4 要求的 QUIC `RESET_STREAM_AT` 传输参数与帧，流重置当前退回标准 QUIC `RESET_STREAM`。

### 6.2 `moqt`（`draft-ietf-moq-transport-23`，`supported_targets = "all"` 双端共享）
- **四轨模型**：
  1. 双向各 1 条单向会话控制流：首消息 `SETUP (0x2F00)` + Setup Options，之后只允许 `GOAWAY`（draft-23 已删除 `MAX_REQUEST_ID`，请求并发由 QUIC `MAX_STREAMS` 约束）；控制流 FIN 或重置即以 `CLOSED_CONTROL_STREAM` 关闭会话；
  2. 每请求独立双向流：`SUBSCRIBE` / `PUBLISH` / `FETCH` / `TRACK_STATUS` / `PUBLISH_NAMESPACE` / `SUBSCRIBE_NAMESPACE (0x50)` / `SUBSCRIBE_TRACKS (0x51)` 各占一条；响应（`SUBSCRIBE_OK` / `REQUEST_OK` / `REQUEST_ERROR`）不带 Request ID，`REQUEST_UPDATE` 消耗新 Request ID，两个方向独立关闭（FIN 表示完成，重置表示取消）；
  3. Subgroup / Fetch 单向数据流：`SUBGROUP_HEADER`（`0b0XX1XXXX`：`0x01` Properties、`0x06` Subgroup ID Mode、`0x08` End of Group、`0x20` Default Priority、`0x40` First Object）、带 Serialization Flags 的 `FETCH_HEADER (0x05)`、填充流 `0x132B3E28`；未知类型、模式 `0b11` 或取值 `>= 128` 以 `INVALID_STREAM_HEADER` 关闭；
  4. Object Datagram：`0x01` Properties、`0x02` End of Group、`0x04` Zero Object ID、`0x08` Default Priority、`0x20` Status；bit 4 或未知位以 `INVALID_STREAM_HEADER` 关闭；填充 Datagram `0x132B3E29` 直接丢弃。
- **流式增量解码与令牌鉴权**：完整实现 `draft-23` §8.1 `vi64` 变长整数编解码（1..9 字节，满 64 位无符号范围）、`AUTHORIZATION_TOKEN` Token Alias 缓存状态机（`MAX_AUTH_TOKEN_CACHE_SIZE`、`0x13/0x14/0x16/0x17/0x18`）、`FILL_PARAMETERS (0x23)` 补帧流与 §6.3 有界预 `SETUP` 请求流缓冲，直接从每个 `StreamData` 数据块交出零拷贝 `ObjectChunk` 分片，从不重组载荷（每条流最多复制 `max_object_properties + 64` 字节跨块对象头）。

### 6.3 `loc` + `msf` + `sframe`（零解密媒体感知、标准会议目录与 RFC 9605 E2EE）
- **LOC Public Properties（`draft-ietf-moq-loc-05`）**：热路径只读扫描出 `LocFastMeta`，直接利用：
  - `0x09` `Video Frame Marking`（1..4 字节，RFC 9626 `I`/`D`/`B`/`TID`/`LID`/`TL0PICIDX`）驱动 **Level 1 轻度拥塞丢弃 `Discardable`/高 `TID` 帧** 与 **零黑屏关键帧切层**；
  - `0x0C` `Audio Level`（VAD + dBov）在 **不解密端到端加密（E2EE）载荷** 的前提下实现 Top-N 活跃发言人检测；
  - `0x08` Timescale、`0x0B` Immutable Properties、`0x0D`/`0x0F` Video/Audio Config、`0x10` Timestamp（`timestamp_us`）、`0x11` Codec String 原字节透传。
- **两级拥塞裁剪（`PeerPacer`）**：
  - **Level 0（正常）** 按订阅和发布优先级调度。在优先级相同时，带时限的跨轨调度先选音频，再选最新视频组的基础层关键帧。同一订阅保留请求的组顺序。
  - **Level 1（轻度拥塞）**：跳过 `Discardable=1` / 高 `TID` 非参考帧，不阻塞当前 GOP、不花屏（若 Subgroup 流已打开则遵循 `draft-23` §11.3.2 重置旧流并续开 `FIRST_OBJECT=0` 新流）；
  - **Level 2（重度拥塞）** 在新关键帧到达后，根据实际停滞时间和队列压力决定是否重置旧视频组。队列达到 75% 时优先回收有待发数据的旧组，默认硬上限仍为每个接收端 128 KiB。重置用 `RESET_STREAM(DELIVERY_TIMEOUT)`，已淘汰的组不能重新开流。
  - **分片与流控** 单流达到默认 20 KiB 写入水位时暂停发送，等待 ACK。旧组仍有发送额度、正在等待或发送续片且没有显式投递超时时，连续未收到 ACK 的时限为停滞间隔的四倍（默认 1,800 毫秒）。部分 ACK 只更新这项计时。分片写满额度或发完尾片时恢复正常计时。队首等待时间和显式超时仍单独检查。续片必须匹配存活的流、对象和下一字节偏移。
  - **实时投递** 按对象在中继的排队时间执行订阅时限。排队和轮询时都检查过期对象。音频或数据对象缺片时丢弃剩余分片，必要时先重置旧流再发送下一对象。上游 FIN 不取消时限。超时为零时仍沿用原有背压策略。
- **原生发布** 的 CLI、录制回放和 RTMP 转推在新开单对象流前调用 `wait_publish_slot`，等待期间持续驱动 QUIC。每个对象仅占一个单向流。NewReno 按拥塞窗口和一个最小 RTT 内的节奏预算取小值，限制流序号跨度。BBR 按总字节预算限制活跃流，乱序确认可释放额度。两者均向上折算成对象数再加一个备用位，最早未确认流起算的序号跨度上限为 24。PTO 退避期间仅空队列允许写入。
- **MoonQUIC 在丢包下的 BBR 行为** 启动阶段按实际确认的字节数限制窗口增长。单次丢包不会结束启动，排空在途数据的小额控制交换不计入连续三轮带宽增长不足 25% 的判断。高增益探测在未填满管道且未遇丢包时最多延长一个最小 RTT。持续拥塞仍会将窗口降到下限。长时间无在途数据后恢复发送，过期的最小 RTT 由新样本刷新，空闲时间不计入带宽采样。
- **BBR 丢包恢复** 在处理 ACK 和定时检查时使用相同的乱序容限。更高包号得到确认后，发送端可在时间阈值到达时安排缺包重传，无需等到 PTO。只有连续丢包区间才会触发持续拥塞。窗口降到下限后，BBR 以四包窗口探测至少 200 毫秒并等待 RTT 样本，随后重新进入启动阶段，重新采样时排除探测和空闲时间。
- **恢复期间的发送节奏** 仅在 ProbeBW 的单位增益阶段补偿重传开销。采样间隔至多为两倍最小 RTT，交付速率至少为估计带宽的 75%，损失字节不超过交付字节的一半，且在途数据大于零、至多为带宽时延积的 1.5 倍。下一间隔增加的速率取损失速率与交付速率八分之一的较小值。RTT 样本超过最小值的 1.5 倍时取消补偿，拥塞窗口不因此增加。
- **QUIC 发送调度** 每个连接每轮发送一个数据报，后续轮询会检查新近可发送的连接。ACK 帧携带 48 字节内可容纳的最新完整区间，接收端保留完整去重记录。原生 BBR 客户端将接收等待时间限制在下一次发送时刻以内，向上取整到毫秒。
- **原生接收调度** 每轮最多处理 16 个数据报。首包之后的报文共享 1 毫秒预算，并受 BBR 下次发送时刻约束。定时任务在内部处理已读到的报文。高吞吐客户端让 MOQT 与已声明的 128 条 QUIC 单向流额度对齐，普通客户端保留 64 条 MOQT 流上限。未完成的载荷共享 256 MiB 预算，超过 64 KiB 的对象按需扩容，完成后将缓冲区直接移交给接收端。
- **SFrame 认证** 按流复用 AES 轮密钥、GCM 或 HMAC 状态以及静态元数据前缀。每帧独立绑定帧头、组号、对象号和关键帧标志。接收端仅在认证成功后才接纳新缓存项并推进重放窗口。
- **大帧 AES-GCM** 每批按四块并行处理 AES 计数器，在批内复用临时空间。密钥展开、计数器构造和标签校验由 MoonCrypt 完成。MoonQUIC 按 1-RTT 方向为内置 AES 套件预建数据包和包头保护密码器，每次密钥更新后绑定实际密钥。
- **建连后的 BBR** 从首次媒体采样中排除空闲间隔。如果 ProbeRTT 打断了 Startup，探测结束后继续寻找可用带宽。已测出带宽的连接返回 ProbeBW。 参考 MsQuic 的轮次判断，MoonQUIC 用最大新确认包的原始 RTT 还原发送时间。只有确认新一轮的数据已送达，才再计一次带宽增长停滞。如果最大包号对应纯确认包，无法获得新 RTT 样本，也可由新增确认字节超过上一轮在途量判定。丢失的字节不计入。
- **BBR 丢包恢复** 仅在 ProbeBW 增益为 1 且交付活跃时按实测丢失速率补偿发送节奏。首轮上限为交付速率的八分之一，连续满足条件时为五分之一。RTT 明显升高时取消补偿。从 ProbeBW 定期进入 ProbeRTT 时，取估计 BDP 与 ACK 前在途量中较小值的一半固定探测窗口，下限为四个数据报。启动和持续拥塞后的探测仍使用下限。
- **迟到确认** 可靠帧按首次到达的有效 ACK 结算。每个发送器最多保留 64 份丢包回执，有效期为两倍基础 PTO 且不超过 2 秒，迁移时清空。BBR 在迟到 ACK 证实误判后，按实测乱序间距调整包序阈值，保留 16 个平滑 RTT。小流量的上限为 16 个包，在途量较大时上限按在途数据报数的三分之一计算，最高 32 个包。独立的丢包定时器仍按 RTT 波动留出余量。迟到 ACK 不会重复释放在途字节或更新 RTT。
- **服务端单向流额度** 由对端的 `initial_max_streams_uni` 和后续递增的 `MAX_STREAMS` 决定。超出额度的流在发送器内等待，暂不消耗连接字节额度。已有流重传、双向流和控制帧可以继续发送。
- **BBR 发布字节预算** 通过 `publish_credit` 区分待首次发送字节和全部未确认字节。前者的写前水位为拥塞窗口的四分之一，有发送速率估计时再取 5 ms 节奏预算的较小值。后者的水位为拥塞窗口加待发水位。一次完整写入可跨过水位，实际发包仍受 QUIC 拥塞控制、节奏和对端流控约束。客户端 `MoqtClientConfig::new(..., quic_cc=Bbr)` 和公网服务端 `--quic-cc=bbr` 独立生效，均默认 NewReno。
- **部分确认** 后，若仅剩少量重传字节，BBR 可有限增加可用流数。所有未确认字节仍计入预算，首尾流跨度含空洞最多为 24。扇出基准为每次阻塞的 I/O 等待只记录一个限制原因，各项等待时间可以相加。
- **空闲 BBR 连接的 SFU 基础层探测** 仅适用于没有音频预留、只有一条视频轨且所有层都来自同一条轨的连接。稀疏流量可能让发送速率估计低到无法产生新样本。当没有在途数据和 PTO 时，若按拥塞窗口与 RTT 推算的预算在 JWT 限速内能容纳基础层，分配器可恢复基础层。升级余量和退避冷却仍生效。
- **发布收尾** 用单调时钟计量 `--hold-ms`。CLI 发布与录制回放在保持期间持续驱动 QUIC，之后可再等至多 15 秒，确认媒体字节获 ACK 后才发出 `PUBLISH_DONE`。传输层 ACK 仅证明对端已接收。
- **浏览器实时订阅** 通过 `subscribeTrack(..., {deliveryTimeoutMs})` 调用新增的 `lunacast_client_subscribe_live`，默认值 0 保留原 ABI 路径。会议为音频请求 200 毫秒，为视频和屏幕共享请求 500 毫秒。同组独立对象流使用可区分的子组 ID。每个远端视频轨按 SFrame KID 和组整理乱序帧。默认新组等关键帧最多 200 毫秒，当前组等缺失帧最多 120 毫秒，缓存上限为 8 帧或 512 KiB。当前组的丢帧不会清空同轨同密钥的后续组。
- **会议连续性** 在双方完成 SETUP 后开始订阅。音频重排最多等待 60 毫秒，缓存上限为 5 包或 24 KiB。参考帧迟到或缺口超时后，视频轨在四秒内允许缓存最多 12 帧，每个缺口最多等待 320 毫秒，仍受 512 KiB 上限约束。通过认证的迟到差分帧可以先于关键帧到达，迟到 480 毫秒以内只用于修复解码参考链，不绘制。摄像头保留配置的码率，每个 GOP 最多 12 个编码帧。输出测试分别统计 PCM 入队、画布绘制和解码回调。
- **MSF Catalog（`draft-ietf-moq-msf-02`）**：支持独立目录（`version: "draft-02"`）、`MSF_COMPRESSION (0x78)` GZIP 压缩、`deltaUpdate` 操作（`add` / `remove` / `clone` / `update`）以及标准 `encryptionScheme: "sframe"` + 非空 `cipherSuite` 元数据；房间聚合 `["lunacast", "v1", "room", room_id]` / `"catalog"` 轨道（JSON，`packaging: "loc"`，`renderGroup` 音画同步，`altGroup` 在明文轨与 `*-sframe` 加密轨间严格隔离并在 `Independent=1` 关键帧边界零黑屏切层）。跨 Worker 发现 `altGroup` 清晰度阶梯会依次读取本地 `RoomManager` 或本 Worker 缓存的房间目录（按 `group_id` 缓存解析结果）；无房间目录的原生客户端自动退化为单轨时域 SVC 分层。
- **跨目标 Wasm-GC SDK（`wasm_sdk`，已完成）、`sframe` 核心包与零打包 `web/` Demo**：直接复用 `moqt` + `loc` + `msf` 与 500 ppm `SlewClock` / `SharedSyncPlayhead` / `LunaClient`（含 §8.8 确认态 Token Alias 状态机与 `on_stream_reset` 配额回收）编译为零宿主导入 `foreign_library` 工件（`web/lunacast_wasm.wasm`，约 276 KiB，由 `scripts/build_web_wasm.sh` 生成），直驱 `web/` 经 WebTransport（自动 `/certificate.sha256` + WebSocket `QMUX-v1` 降级）、Annex-B WebCodecs 及比特级同构的 **IETF `RFC 9605 (SFrame)` + `RFC 10079`** 媒体端到端加密（`sframe/` Sans-I/O 包与零依赖 `web/e2ee_crypto.js` WebCrypto 栈，支持紧凑可变长帧头、HKDF 密钥派生/棘轮、64-bit `KID` 及按发布者隔离的 128 帧滑动防重放窗口）运行。

---

## 7. 多实体机、多 VM 与 Kubernetes（K8s）生产规范

1. **Kubernetes 零 Conntrack 与零 CFS 限流红线**：
   - 首选 `DaemonSet` / 反亲和 `StatefulSet` + **`hostNetwork: true`** + `dnsPolicy: ClusterFirstWithHostNet`（或 Cilium eBPF 无 `kube-proxy` + `externalTrafficPolicy: Local`），彻底绕开 iptables/IPVS UDP conntrack 瓶颈；
   - **禁止设置易触发 Linux CFS 调度冻结的 CPU `limits`**，使用 `requests.cpu` 配合独占核/Static CPU Manager 保障确定性低抖动。
2. **零中断滚动升级（Make-Before-Break Graceful Drain）**：
   - K8s 配置 `PodDisruptionBudget`、`service-headless.yaml`、动态 `--node-id-from-hostname` / `LUNACAST_NODE_ID` 节点身份、分离 `/livez` + `/readyz`（排空期回 `503`）与充足 `terminationGracePeriodSeconds`；
   - 收到 `SIGTERM` → Worker 0 立刻通过 `ClusterDirectory` 将节点标为 `Draining`（拒接新 Initial）→ 所有 Worker 向在线连接下发 MOQT **`GOAWAY(new_session_uri)`** + WebTransport **`DRAIN_WEBTRANSPORT_SESSION (0x78ae)`**，触发客户端 `SessionDraining` 事件以便业务侧平滑重连至健康节点。
3. **多实体机 / 多 VM 混合组网**：
   - 双地址分离：`--public-uri`（`public_uri`，外部客户端公网接入 URI）与 `--mesh-advertise`（`mesh_advertise` / `NodeRecord.mesh_addr`，内网高速跨机级联）；
   - `ClusterDirectory`（Seam 5）提供四种零第三方依赖可插拔 Adapter（`EtcdDirectory`、`RedisDirectory`、`StaticGossipDirectory` 256-bit `HMAC-SHA256`、`StandaloneDirectory`），在同步命名空间路由的同时全局复制集群治理策略（按房间 `"room/<room_id>/<uid>"` 隔离的 Max-Semilattice `SubjectRevocation` 踢人作废世代——跨节点重启持久化、不误伤其他房间同名 `uid`，目录写入失败显式返回 `503` / `cluster_synced: false` + 支持 `@role:<role>` 通配的 LWW `TrackMuteRecord` 轨道静音）。

---

## 8. 精简仓库目录结构

Git 子模块固定 [websprit/moonquic](https://github.com/websprit/moonquic) 的提交。修复版和上游共用模块名 `moonbitstack/moonquic` 及版本号 0.4.2。包边界检查会确认 MoonBit 实际解析到本地源码。版本更新后执行 `git submodule update --init --recursive`，通过 `git submodule status vendor/moonquic` 核对提交。该分支包含 [PTO 确认处理修复](https://github.com/moonbitstack/moonquic/pull/1) 和 [BBR 计时修复](https://github.com/moonbitstack/moonquic/pull/2)。

```text
LunaCast/
├── moon.mod                          # websprit/lunacast (Apache-2.0)
├── moon.work                         # 选择本地 MoonQUIC 模块
├── vendor/moonquic/                  # 固定提交的 Git 子模块
├── Dockerfile                        # 多阶段非 root（UID 10001）生产容器构建文件
├── AGENTS.md                         # 仓库级工程规范与包边界铁律
├── .github/workflows/ci.yml          # Linux + macOS 双端 CI（包边界、fmt、mbti、eBPF、Chrome E2E、压测）
├── .githooks/                        # 本地 pre-commit 守卫（包边界 + 双端检查 + fmt + info）
├── docs/
│   ├── architecture.{md,zh-CN.md}    # 架构蓝图（英文主版 / 简体中文版）
│   ├── meeting-guide.{md,zh-CN.md}   # 视频会议使用、局域网联调与生产部署手册
│   └── performance.{md,zh-CN.md}     # 性能基准、K8s/Chrome 压测报告与调优指南
├── bpf/                              # 已完成（位级同构自测 + libbpf 校验）：可选 Linux --dispatch=ebpf 加速模块
│   ├── cid_reuseport.c               # Linux SO_ATTACH_REUSEPORT_EBPF 两级 CID 路由 + clang 自测
│   ├── ebpf_attach_check.c           # Linux libbpf ELF/BTF 结构与真实 SO_ATTACH_REUSEPORT_EBPF 挂载验证器
│   └── Makefile
├── deploy/                           # 已完成：生产部署编排清单（由 scripts/check_deploy_manifests.py 机器校验）
│   ├── helm/lunacast/                # 标准 Helm Chart（DaemonSet/StatefulSet、SFU/Relay、Recorder、RTMP Ingest、监控）
│   ├── grafana/                      # 开箱即用 Grafana Dashboard（lunacast-overview.json，覆盖 26 组 Prometheus 指标）
│   ├── k8s/                          # hostNetwork + PDB + Graceful Drain 清单与 monitoring/{servicemonitor,prometheusrule}.yaml
│   ├── systemd/                      # Linux 实体机 / VM 模板与内核 UDP 调优脚本
│   └── windows/                      # MVP 后扩展槽位：Windows Server 服务模板
├── cid/                              # 已完成：私有两级 8B 路由 CID 编解码（32-bit Nonce、v1/v2 0-RTT、Native + Wasm）
├── webtransport_h3/                  # 已完成：L2b WebTransport over HTTP/3（draft-17 + 动态流控信用、Native + Wasm）
├── moqt/                             # 已完成：L3 draft-23 Sans-I/O 核（vi64、Range Filters 0x25-0x29、预 SETUP 缓冲、Native + Wasm）
│   ├── wire/                         # 控制消息 / Range Filters / Subgroup + Fetch 读取器 / Datagram
│   └── session/                      # 控制流、请求流与数据流状态机、TrackAlias、有界缓冲
├── loc/                              # 已完成：L4.5 draft-ietf-moq-loc-05 #valtype LocFastMeta 与 Private Properties 0x0A (Native + Wasm)
├── msf/                              # 已完成：L4.5 draft-ietf-moq-msf-02 目录、校验器、event/mediatimeline 与房间聚合 (Native + Wasm)
├── sframe/                           # 已完成：L4.5 RFC 9605 + RFC 10079 SFrame 与 moq-secure-objects E2EE 编解码 (Native + Wasm)
├── relay/                            # 已完成：L4 SlotMap / NamespaceTrie / TrackCache / PeerPacer (SVC LID+TID) / Range Filters / RelayEngine (Native + Wasm)
├── driver/                           # 已完成：L0 读写分离 UDP 驱动、双向 mTLS 1.3、16B HMAC 代理信封、严格 CSPRNG、P-256 短期证书
├── cluster/                          # 已完成：Seam 5 ClusterDirectory (etcd / redis / gossip / standalone + LO/LS + HopPath + Epoch Fencing)
├── client/                           # 已完成：Layer 2 生产级 Native QUIC/MOQT 客户端 + Len32/AnnexB/Line 切帧 + SFrame + Barge-In Reset
├── archive/                          # 已完成：Layer 2 无损 .moqa 归档、ISO BMFF CMAF fMP4 封装与防 DNS 重绑定/IPv6 SSRF 的 S3 SigV4
├── rtmp/                             # 已完成：Layer 2 纯 MoonBit RTMP 1.0 / Enhanced RTMP 分块流、AMF0 与 FLV H.264/H.265/AAC-LC/Opus 解复用
├── ffi/                              # 已完成：纯同步 C ABI 核心库（`liblunacast_core.{a,so,dylib}`，零异步运行时依赖）
├── sdk/                              # 已完成：多语言 SDK（`sdk/python/` asyncio sidecar + ctypes；`sdk/ts/` `@lunacast/client`）
├── cascade/                          # 已完成：L2 32B Loopback TCP 直通 + 纯 MoonBit CID 路由器 + L3 Raw QUIC mTLS 级联
├── server/                           # 已完成：双栈 ActivePeerConn、JWT AuthVerifier（`e2ee-ctrl` 管理员守卫）、WS QMUX-v1、房间/Agent 调度、三级 `cascade_tree`、监管器
├── testkit/                          # 已完成：基于 `client/` 的薄封装测试工具（与生产依赖闭包严格隔离）
├── sfu/                              # 已完成：L5 Sans-I/O ActiveSpeaker / Dynacast / Allocator / SimulcastSwitcher / RoomManager (Native + Wasm)
├── wasm_sdk/                         # 已完成：跨目标 Wasm-GC foreign_library SDK (LunaClient + EventTimeline + Barge-In -> web/lunacast_wasm.wasm)
├── cmd/
│   ├── lunacast/                     # 已完成：核心服务端入口 (--role=worker|router|standalone, --server-mode=sfu|relay, 'lunacast token')
│   ├── lunacast-cli/                 # 已完成：生产级 MOQT 管道 CLI (publish / subscribe / fetch --from-ms / probe / agent-stdio)
│   ├── lunacast-recorder/            # 已完成：合规录制器（.moqa/CMAF/S3/0600）与 VOD/DVR 回放二进制
│   └── lunacast-rtmp-ingest/         # 已完成：零转码 OBS RTMP/RTMPS -> MOQT 推流网关
├── examples/                         # 已完成：可运行端到端示例套件 (01 单节点鉴权 .. 05 AI 语音 Agent .. 06 OBS RTMP 与 DVR 录制)
├── bench/
│   ├── phase1_probe/                 # 已完成：Phase 1 传输与加密基准探针
│   ├── phase2_udp_bench/             # 已完成：Phase 2 单核/双进程 UDP 吞吐压测基准
│   ├── phase4_relay_bench/           # 已完成：Phase 4 1 推 100 转发延迟、千连接 RSS 与 64 MiB 总闸压测基准
│   ├── wt_echo/                      # 已完成：Phase 2 WebTransport over HTTP/3 Echo 与 Chrome 实测服务
│   ├── lunacast_bench/               # 已完成：自动化多连接端口迁移、真实 QUIC RSS 与弱网压测 Bot
│   └── udp_netem_proxy/              # 已完成：跨平台无 root 确定性 UDP 丢包/延迟/抖动/乱序代理
├── scripts/
│   ├── check_package_boundaries.py   # 基于 moon tree 的 30 包 DAG 与 5 路二进制闭包 / Sans-I/O 隔离守卫
│   ├── check_deploy_manifests.py     # K8s / Helm / Grafana / Alerts / systemd / Windows 契约校验器
│   ├── check_protocol_matrix.py      # 协议兼容矩阵 JSON 与正则绑定测试守卫
│   ├── build_web_wasm.sh             # 构建零宿主导入 Wasm-GC SDK -> web/lunacast_wasm.wasm
│   ├── build_ffi.sh                  # 构建静态与动态 `liblunacast_core` 并执行 C ABI 冒烟测试
│   ├── e2e_chrome_webtransport.py    # 零第三方依赖 CDP 管道无头 Chrome WebTransport + MOQT-23 E2E 驱动
│   ├── e2e_chrome_meeting.py         # 局域网 HTTPS 多方 Chrome 会议 E2E（WT <-> WSS、屏幕共享、TLS 热重载）
│   ├── interop_phase2_chrome.sh      # 可复现无头 Chrome WebTransport + MOQT-23 + DRAIN/GOAWAY 验收脚本
│   ├── bench_phase2_udp.sh           # 可复现多轮 Phase 2 UDP 吞吐压测脚本
│   ├── bench_phase4_relay.sh         # 可复现 Phase 4 1 推 100 延迟、OS RSS 与零泄漏长稳压测脚本
│   ├── bench_phase5_cluster.sh       # 可复现 Phase 5 4-Worker 强杀 + 端口迁移 + 百连接真实 QUIC RSS 压测脚本
│   ├── bench_netem_matrix.sh         # 可复现弱网损伤矩阵基准（丢包/RTT/乱序 x SFrame 开关）
│   ├── bench_chaos_k8s.sh            # 阶段 8 四场景混沌长稳套件（三级强杀、弱网 E2EE、租户隔离、Helm/K8s）
│   └── interop_phase5_imquic.sh      # 可复现 meetecho/imquic 跨栈 MOQT draft-23 互操作验证脚本
└── web/                              # 已完成：零打包 meeting.html（REC + E2EE）+ watch.html（AAC-LC/Opus）+ AudioWorklet + lunacast_wasm.wasm
```

---

## 9. 量化性能与交付验收门禁（Go / No-Go 红线）

每个阶段除功能验收外，**必须通过量化性能与内存红线**，否则禁止进入下一阶段：

| 阶段 | 核心交付 | 功能 + 极致性能/内存硬门禁 |
| --- | --- | --- |
| **Phase 1（已完成）** | 依赖审计 + `bench/phase1_probe` | 纯 MoonBit `ChaCha20` **1.12 Gbps**，QUIC 全栈 **671 Mbps**，Datagram 与 `RESET_STREAM` 通过 ✅ |
| **Phase 2（已完成）** | `driver` + `cid` + `webtransport_h3`（`draft-17` + Chrome 兼容）+ `bench/wt_echo` + `scripts/{bench_phase2_udp.sh,interop_phase2_chrome.sh}` | 1. 可复现 3 轮 `scripts/bench_phase2_udp.sh`（Apple M4 Pro、Darwin arm64、双进程 loopback、1280B MTU、ChaCha20、`high_throughput` 配置）：**最低 351.57 / 中位 358.22 / 最高 392.01 Mbps**，跨越 $\ge 350$ Mbps 门禁 ✅；<br>2. 50,000 组变异 CID 包与 20,000 组变异 WebTransport/H3 流 0 panic；严格 CSPRNG、安全默认窗口（`256 KiB` / `64 KiB`）、Origin 校验、`WtWireError` 会话 ID 强校验与 `draft-17` SETTINGS/CLOSE 规则全部生效 ✅；<br>3. 无头 Chrome 自动化 `scripts/interop_phase2_chrome.sh`（`--remote-debugging-pipe`）实测通过握手、4 KiB Bidi/Uni Echo、64 流突发（跨越 32 流配额回收）、Datagram、服务端 Bidi（`sid=1`）、`CLOSE` Capsule 及真实 `"moqt-23"` 推拉流与 `wt.draining` + `GOAWAY` ✅（`moonquic` `RESET_STREAM_AT` 为上游可选特性） |
| **Phase 3（已完成）** | `moqt/{wire,session}` (`draft-23`) + `loc` + `msf` + `.github/workflows/ci.yml` | 1. Native 与 Wasm-GC 构建和测试通过 `--deny-warn` 与 `moon fix`，并配备 Linux（`ubuntu-latest`）+ macOS（`macos-15`）GitHub Actions 自动化 CI ✅（Windows 预留扩展槽位）；<br>2. 数据读取器交出零拷贝 `#valtype ObjectChunk` 从不重组载荷，且 Phase 4 C 代码审计确认稳态转发 `0` 次 `moonbit_malloc` ✅；<br>3. 完整覆盖 `draft-23` §8.1 `vi64` Table 4 官方测试向量、10 万组变异线格式输入、2 万次会话操作（0 panic），并通过 `meetecho/imquic`（Raw QUIC 7/7 + WebTransport 7/7）与无头 Google Chrome 双跨栈 MOQT `draft-23` 互操作 ✅ |
| **Phase 4（已完成）** | `relay`（`SlotMap` / `NamespaceTrie` / `TrackCache` / `PeerPacer` / `RelayEngine`）+ `bench/phase4_relay_bench` + `scripts/bench_phase4_relay.sh` | 1. 可复现 `scripts/bench_phase4_relay.sh`（Apple M4 Pro，1 推 100 $\times$ 4 KiB LOC 对象，单轮 30 万次投递）：**P50 `56.2~90.4 us`、P99 `158.2~183.0 us`**（优于 `< 1 ms` 门禁约 6 倍），零拷贝扇出吞吐 `33.8~52.8 Gbps`，稳态 C 热路径 **`0` 次 `moonbit_malloc`**；OS Max RSS 增量：纯 L4 态 **`5.89 KiB / peer`**、Sans-I/O 全栈 **`16.13 KiB / conn`**、真实活跃 UDP QUIC 全栈 **`~52~57 KiB / conn`**（严守 `< 64 KiB` 红线） ✅；<br>2. 20% 丢包慢端精确触发 Level 1（跳过 `Discardable`/高 `TID` 帧并按 §11.3.2 重置续开 Subgroup 流）与 Level 2（`RESET_STREAM(DELIVERY_TIMEOUT=0x2)`），严守 `128 KiB` 队列上限、音频 100% 存活、健康端 0 丢帧 ✅；<br>3. 54,000 个独立分配 4 KiB 帧经 $O(1)$ 侵入式 LRU 严守 64 MiB 上限（`66,947,136 B <= 67,108,864 B`），`soak-wallclock`（支持 `SOAK_SECONDS` 配至 1800s）验证动态连接轮转 + 拥塞重置 + 全量销毁后 `post_teardown_bytes = 0` ✅ |
| **Phase 5（已完成）** | `cluster` + `cascade` + `server` + `testkit` + `cmd/lunacast` + `bench/lunacast_bench` + `bpf/{cid_reuseport.c,ebpf_attach_check.c}` + `scripts/*` | 1. **零 TOCTOU 纯 MoonBit 多核模式（`--workers=4 --dispatch=pure`）**：子进程自绑 `:0` 并经 `loop_op_worker_ready` 认证汇报、禁绝明文 CLI 密钥（`argv` 与 `.mbti` 零密钥暴露）、16B 全载荷 HMAC-SHA256 代理信封、Prometheus `0.0.4` `/metrics` 指标导出，并在**第 10 组中途 `SIGKILL (-9)` 强杀 Worker 3** 叠加 **18 次 UDP 源端口迁移**下 6/6 存活订阅端 `198` 对象零丢帧；100 条在线 UDP QUIC 会话常驻内存 **`~57 KiB / conn`**（严守 `< 64 KiB`） ✅；<br>2. **双跨栈 MOQT `draft-23` 实测互操作（`meetecho/imquic` C/`picoquic` + 无头 Chrome）**：**Raw QUIC 7/7 + WebTransport 7/7 全绿**，Subgroup/Datagram/WT-QUIC 桥接、4-Worker 推拉流、`TrackStatus(LARGEST_OBJECT)`、跨节点 `SUBSCRIBE_NAMESPACE` 服务发现及 Chrome `wt.draining` + `GOAWAY` 全部通过 ✅；<br>3. **集群目录、零私钥共享 mTLS、分离角色与 eBPF 验证器**：四种适配器（`etcd`、`Redis`、`StaticGossip` 64 槽防重放、`Standalone`）+ 3 节点 Raw QUIC 双向 mTLS 1.3 级联 + 分离 `--role=router`/`worker` + 19 包边界守卫在 Native（**131/131**）与 Wasm-GC（**84/84**）全绿且通过 `--deny-warn` 与 `moon fix` ✅；`bpf/ebpf_attach_check.c` 在 Linux CI 校验 ELF/BTF 结构并在 `CAP_BPF` 主机执行真实 `SO_ATTACH_REUSEPORT_EBPF` 4-Worker 内核分流校验 ✅ |
| **Phase 6（已完成）** | `sfu` + `sframe` + `wasm_sdk`（`foreign_library` -> `web/lunacast_wasm.wasm`）+ `web/` + `deploy/{k8s,systemd,windows}` + 阶段 A/B 协议补齐、JWT 鉴权、DX/WebSocket `QMUX-v1`、L3 自动回退与房间管理/Webhook | 1. **22 包依赖边界守卫（11 Sans-I/O + 11 Native）**、`check_deploy_manifests.py`（9 个 K8s YAML + systemd + Windows CLI/环境变量/kustomize 契约、动态 `node-id`、禁 `limits.cpu`、禁命令行密钥）、`--deny-warn`、`moon fmt`、`wc -l <= 1,000`、RFC 9605 Appendix C.1/C.2/C.3 官方测试向量及双目标全量单测全绿 ✅；<br>2. 无头 Chrome 三套件 E2E（`scripts/interop_phase2_chrome.sh`）通过 `WebAssembly.instantiateStreaming` 真实实例化约 237 KiB 零导入 `web/lunacast_wasm.wasm`，跑通 WebTransport + 统一控制面 WebSocket `QMUX-v1` 跨传输扇出、Rendezvous 唤醒 MSF 房间目录解析、LOC-05 关键帧闭环与 500 ppm `SlewClock` 调度，并完成 `WorkerRuntime` 100ms 实时接线的 SFU 四大控制器（LOC `ActiveSpeakerObserver`、`DynacastController`、`moonquic` `PeerBandwidthAllocator`、`SimulcastSwitcher`）、JWT + §8.8 Token Alias 状态机、3 节点 L3 自动回退、跨核 `/kick` 断连与数据面真 `/mute` 静音，以及防 SSRF 域分离签名 Webhook ✅ |
| **Phase 7（已完成）** | `RelayEngine::rebind_subscription_track` 原子跨轨重绑 + MSF `altGroup` 真多流切层 + `lunacast token` 子命令 + 双档位 `web/` + `examples/` | 1. 真多清晰度 MSF `altGroup` Simulcast（`video-180p` + `video-720p`）在干净 IDR 关键帧（`Independent=1`）边界复用原 `tx_alias` 零黑屏无缝切轨，并支持可选 `--auto-room-catalog` 自动目录合成 ✅；<br>2. 内置 `lunacast token` 子命令签发 HS256/EdDSA 房间票据（零命令行密钥、自动授予同房目录只读权限），配套双编码器 Annex-B 浏览器 Simulcast（含合成测试源回退）与实测通过的 `examples/` 套件 ✅ |
| **演进阶段 1–4（已完成）** | 协议矩阵与四包 Fuzz + SFrame 双槽 Epoch 轮换 + E2EE 隐藏音量头 + LO/LS `hop_path`/成本/fencing + 多租户配额审计 + `--server-mode=relay` + 方案 B 全节点 L2 指标聚合与直方图 + `bench/udp_netem_proxy` + Layer 2 `client/` + `cmd/lunacast-cli` | 1. 机器校验 `docs/protocol-matrix.json`（`check_protocol_matrix.py`）、MoonBit <-> WebCrypto 位级同构 Epoch 棘轮与 PCS 轮换、以及 E2EE 默认隐藏 `0x0C` 音量头配本地解密说话人检测均已通过 K8s 4-Worker eBPF 实测 ✅；<br>2. 向后兼容 `LO`/`LS` v2 集群线格式、`Healthy > Draining` + `route_cost` + `hop_path` 防环选路、`node_epoch` fencing、以及 Admin `429` 限流与脱敏 `[AUDIT]` JSON ✅；<br>3. 纯 MoQ `--server-mode=relay` 解耦、单调防倒退 PeerPacer 裁剪 Counter + 全节点 L2 `/metrics` 聚合（完整暴露 `worker_slot="0..N-1"`）、`--log-format=json`、无 root 弱网矩阵 `scripts/bench_netem_matrix.sh` 与 Windows CI 编译探针 ✅；<br>4. 25 包 DAG（`client/` 零 `cluster/` 依赖、`cmd/lunacast-cli` 与 `cmd/lunacast` 闭包隔离），FFmpeg Annex-B/Len32/Line 与 SFrame 管道通过 `client/client_e2e_test.mbt` 及 `scripts/test_cli_e2e.sh` SHA-256 端到端验证 ✅ |
| **v0.2 阶段 5–8（已完成）** | MOQT Range Filters（`0x25–0x29`）+ `moq-secure-objects`/LOC `0x0A` + MSF 时间线 + WT 流控 + SVC `LID+TID` + 纯同步 C ABI `ffi/` + Python/TS SDK + 语音打断 + `agent.dispatch` + `archive/` + `cmd/lunacast-recorder` + `rtmp/` + `cmd/lunacast-rtmp-ingest` + `server/cascade_tree.mbt` + `e2ee-ctrl` PCS + Grafana/Prometheus/Helm + `scripts/bench_chaos_k8s.sh` | 1. **30 包四层 DAG 与 5 路二进制闭包隔离**（`cmd/lunacast` 严格锁定为 `{"cascade","server"}`），双目标 `--deny-warn`（Wasm-GC `158/158`、Native `280+/280+`）与全仓生产 `.mbt <= 1,000` 行全部通过 ✅；<br>2. 标准 `moq-secure-objects` + LOC `0x0A` 黄金向量、`RESET_STREAM(CANCELLED=0x0)` AI 语音打断、纯同步 `liblunacast_core.{a,so,dylib}`、Python Sidecar `asyncio` SDK、`@lunacast/client` TS SDK 与 HMAC 签名 `agent.dispatch` ✅；<br>3. 合规录制器 `lunacast-recorder`（`has_active_recorder` + `recording-status` MSF 标记、`.moqa`、CMAF fMP4、防 DNS 重绑定与二进制 IPv6 SSRF 的 S3 SigV4 Multipart、`--from-ms` DVR 定位）及零转码 `lunacast-rtmp-ingest`（RTMPS TLS、H.264/H.265/AAC-LC/Opus 与 `web/watch.html`） ✅；<br>4. 三级 `Edge->Mid->Origin` `--cascade-reannounce` 防环与滞回树状级联、管理员独占 `e2ee-ctrl` `lunacast.e2ee.epoch.v1` PCS 协调器、静态核验 Grafana（26 指标）+ PrometheusRule + Helm Chart（`helm lint`/`template`），以及 4 场景 `scripts/bench_chaos_k8s.sh` 通过本机 OrbStack K8s 4-Worker eBPF 实测 ✅ |
