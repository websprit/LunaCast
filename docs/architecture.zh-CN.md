# LunaCast 极致性能分布式工程架构蓝图（v0.2.15）

[English](./architecture.md) | 简体中文

![LunaCast v0.2 全景架构图](./architecture-overview.svg)

> [!IMPORTANT]
> **设计目标**。降低转发时延与内存开销，将 I/O 与协议状态分离。
> 实现遵循四项原则。
> 1. **协议范围**。使用 MOQT draft-23、MSF draft-02 和 LOC draft-05。
> 2. **媒体转发**。控制消息单独校验，驱动复用每个连接的事件缓冲区，并用只读切片传递媒体。
> 3. **内存预算**。每个活跃连接的 RSS 增量目标低于 64 KiB，默认禁用音频缓存，单连接队列上限为 128 KiB。
> 4. **原生部署**。LunaCast 以单个二进制文件交付，支持在 **Linux、macOS 和 Windows** 的物理服务器、虚拟机与 Kubernetes 中运行。

### Native 构建方式

默认服务端使用 `driver/` 下五个项目 C 文件，处理套接字、UDP 批量收发、包保护加速、Linux eBPF 和外部 QUIC 插件。`moon run scripts/build_pure.mbtx` 独立构建服务端和 CLI，使用 MoonQUIC 内置包保护和异步 UDP 套接字。它排除这五个 C 文件，并用 `nm` 检查生成的符号。两种构建均使用 Native 运行时和依赖中的平台代码。纯 MoonBit 版使用套接字库格式化包含作用域的 IPv6 地址，这一步可能分配内存。

默认版保留原生加速和插件支持。纯 MoonBit 版通过关闭这些功能减少项目专用的构建依赖。`--dispatch=pure` 在运行时选择用户态路由。详情见[构建和互通指南](./build-and-interop.zh-CN.md)。

---

## 1. 性能约束与设计取舍

以下约束决定了转发路径的设计。实测数据和测试条件见[性能报告](./performance.zh-CN.md)。

| 约束 | 对运行时的影响 | 设计选择 |
| --- | --- | --- |
| **单线程引用计数** | 短命堆对象会增加 Native 事件循环中的内存分配和引用计数开销 | 内联存放 `#valtype` 描述符，在热路径使用密集 `Int32` 槽位索引查询。 |
| **数据包保护** | 每个方向和密钥阶段都需要独立的加密状态 | MoonQUIC 在 TLS 1.3 中优先选择 `ChaCha20-Poly1305`。服务端在创建端点时探测 OpenSSL EVP，无法加速时使用 MoonBit 实现。 |
| **UDP 收发** | 逐字节复制和串行等待增加每个包的处理开销 | 驱动采用批量复制或零拷贝 `Bytes` 视图，在支持批量发送的 Linux 套接字上成批发送 UDP 包。 |
| **QUIC 流调度** | 突发视频数据可能在中继优先调度音频前填满传输缓冲区 | 中继限制每条流上未完成的写入量，结合 LOC 元数据与流重置进行两级拥塞裁剪。 |
| **进程与跨 Worker 开销** | 各进程占用独立内存，同机转发需要 IPC | 监督进程和所有 Worker 使用同一可执行文件。Worker 0 负责目录协调，同级 Worker 通过回环 TCP 和带认证的 32 字节帧头交换数据。 |
| **多核 UDP 路由** | 地址变化会影响四元组哈希的连接亲和性 | 8 字节路由 CID 编码节点和 Worker 槽位。两种构建都支持用户态分流，默认 Linux 构建还支持 eBPF。 |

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
   - MOQT 读取器提供零拷贝 `ObjectChunk` 视图。`loc` 按需原地扫描属性，将时间尺度、时间戳、帧标记与音量写入 `LocFastMeta` 值类型。
   - 快速路径以 `KvpView` 值读取键值对，用标量累积已解析字段，最多进入一层不可变属性。错误路径仍会为诊断信息分配内存。`scripts/check_loc_allocations.mbtx` 检查服务端六个解析函数以及 FFI 中的相同路径和 `extract_loc_configs`，定位 Native 生成代码中的直接分配点，检查范围不含进程 RSS 和传输层总分配量。
   - 每个连接复用转换后的 `PeerEvent` 批次，处理后立即清空。MoonQUIC 0.4.2 的 `Session::take_events` 仍会复制其内部事件数组。中继先接收子组头，再处理对象回调，双向控制数据在单向流建立之后处理。
   - 中继将原始 `raw_props` 和 `payload` 切片写入各下游 Subgroup 流，避免为每个订阅端重复编码属性。
4. **热路径零字符串 / 零 `Map[Bytes, ...]` 查找**：
   - `FullTrackName` 仅在控制面 `PUBLISH` / `SUBSCRIBE` 时查一次 `NamespaceTrie` 并分配世代句柄 **`TrackId(SlotKey)`**、**`PeerId(SlotKey)`**；
   - 媒体流建立后，会话的 `track_alias -> TrackId` 与 `RelayEngine` 内的下游列表全部为**扁平密集数组直访（带 32 位防 ABA 世代号的 `SlotMap[T]`）**，$O(1)$ 无哈希碰撞、极高 CPU Cache 命中率。
5. **共享只读 `BytesView` + `#valtype` 描述符**：
   ```moonbit
   ///| 世代计数器防止槽位复用时发生 ABA 问题。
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
| **单活跃连接常驻内存** | **每连接 RSS 增量 `< 64 KiB`** | Phase 5 用负载下的服务端 RSS 减去空闲 RSS，再除以订阅端数量。启用 EVP 时，空闲基线已包含进程加载加密库的开销。 |
| **音频轨道缓存** | **默认 `0 B`** | `--media-kind audio` 设置 `MAX_CACHE_DURATION=0` 和应用自定义轨道属性 `0x3C01`，值为 `lunacast/audio`。中继在发布和级联时识别这一确切键值对，仍兼容旧客户端的 `audio`、`opus` 和 `mic` 等名称。 |
| **数据轨道缓存** | **默认每轨上限 1 MiB** | 显式指定数据类型的客户端使用 `0x3C01`（`lunacast/data`）。默认有效期 5 秒，显式指定的期限优先。缓存还受共享预算限制，零期限禁止回放。 |
| **视频轨道 TrackCache** | **SFU 默认仅留当前 Group 关键帧 `Object 0`（上限 `512 KiB / track`，代码默认 `525,312 B` 含 `1 KiB` 头部余量）；直播模式可配至 `1 MiB`** | 仅保留秒开所需的最新关键帧与当前活跃帧指针；超过上限按整 Group 立刻释放引用 |
| **单下游发送队列** | **每个对端最多 `128 KiB` 与 `128` 条活跃流** | `PeerPacer` 对每个订阅端执行两级拥塞裁剪，限制待发队列的字节数和流数。 |
| **QUIC 默认流控预算** | **单连接 `256 KiB` / 单流 `64 KiB` / 双向 `32` + 单向 `32`** | `QuicServerConfig::default` 紧缩多租户窗口（`max_connections = 16,384`）；`high_throughput` 配置为 `16 MB`（`16,000,000 B`）/ `960 KiB` / 双向 `128` + 单向 `128` 流 |
| **QUIC 单流写入水位** | **默认 `20 KiB`，公网 picoquic BBR 连接和高吞吐 MoonQUIC BBR 中继使用 `32 KiB`** | 限制未完成的写入量，让中继保留流调度权。两种设置均遵守每个对端的队列上限。 |
| **MoonQUIC 媒体策略** | **默认关闭** | [可选策略](./media-recovery.zh-CN.md)按流设置优先级。`keyframe` 策略会在关键帧首次发送完毕后调整优先级。只有订阅设置了交付时限、后续独立帧已完整交给传输层，才允许重置超时的单对象视频差分流。普通事件轨不占用视频分配名额。 |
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
        DispA["监督进程 A 和分流器（用户态或 Linux eBPF）"]
        WA0["Worker 0（媒体和目录协调）"]
        WA1["Worker 1 (纯媒体核)"]
    end

    subgraph NodeB["单二进制节点 B (NodeId=2)"]
        DispB["监督进程 B 和分流器（用户态或 Linux eBPF）"]
        WB0["Worker 0（媒体和目录协调）"]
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
1. **进程模型**。单 Worker 直接绑定 UDP。配置 `--workers=N` 且 `N > 1` 时，一个常驻监督进程用同一可执行文件启动 N 个 Worker，通过 `--supervisor-ctrl` 监控并重启失效的槽位。四个 Worker 共使用五个进程。首次启动或重启时，两种调度方式都会等待 Worker 上报地址，并通过经过身份验证的回环 TCP 连接，等新地址表中的所有 Worker 确认已安装该表。eBPF 调度还要等待 UDP 套接字注册。恢复时如有确认失败，替代进程会等到下一次同步成功再接收流量。这一设计增加一份运行时开销，使 Worker 0 退出时仍有独立的故障恢复能力。Worker 0 负责节点目录对接，经 `loop_op_dir_*` 控制帧向同级 Worker 传递更新。
2. **房间亲和**通过接入 URL 或信令提示，优先将同一房间的成员引导到同一 Worker，使用进程内零拷贝扇出。分布在不同 Worker 的成员通过级联互通。
3. **Level 2 同机跨 Worker：32 字节定长直通帧（砍掉二次协议栈！）**：
   - 同机 Worker 均为同版本可信进程，基于全平台统一的 `127.0.0.1` Loopback TCP（`TCP_NODELAY` + 启动随机 256-bit HMAC 握手），使用**定长 32 字节二进制帧头 + 原始 `raw_props` + `payload` 直通**：
     ```text
     [Magic: 2B][Op: 1B][Flags: 1B][TrackSlot: 4B][GroupId: 8B][SubgroupId: 4B][ObjectId: 4B][Priority: 1B][Status: 1B][LocFlags16: 2B][PropsLen: 2B][PayloadLen: 2B]
     ```
   - 该帧格式避免在同一主机上重复执行 QUIC 加密、Varint 编码和流状态重建。Linux、macOS 和 Windows 共用同一格式。
   - 同一版本的 Worker 在鉴权后使用 `SUB_TRACK` 标志 `0x02` 请求起始范围。登记实时接收端和截取缓存快照之间没有异步让出点。快照上限为 256 个 32 KiB 分片，截断时保留完整对象。控制帧 `0x1A` 传递原始接收时间，期限来自轨道属性，发送与接收时重查，换 Worker 不重置有效期。
   - 每条 L2 实时拉流的发送队列最多容纳 256 个线帧，给控制消息预留 4 个位置。关键帧需要腾出空间时，只能整批淘汰完整对象。跨多次读取到达的对象按组、子组、对象编号和下一偏移量跟踪。缺片时发出 `RESET`，忽略后续残片。如果连控制消息也无法安全入队，该拉流以 `TOO_FAR_BEHIND` 结束，其他订阅者继续接收。
   - 新发布者的连接标识和匹配请求分别通过 `0x1B` 和 `0x1C` 传递。目标 Worker 核对连接代次和仍有效的命名空间，避免向复用槽位的其他连接拉流。
4. **Level 3 跨机 / 跨 VM / 跨 K8s Pod：标准 Raw QUIC MOQT 单次汇聚**：
   - 节点 B 无论有多少 Worker、多少观众订阅节点 A 的 Track `T`，节点 B 按一致性映射选定 1 个汇聚类 Worker 向节点 A 发起 **1 次 Raw QUIC MOQT `SUBSCRIBE`**（mTLS + `ChaCha20-Poly1305` 优先），拉回后在本机走 Level 2 极速扇出，将跨机带宽与加密 CPU 压至 $O(1)$；
   - 携带 `OriginNodeId` 与 `HopLimit`（默认 4）严格防环路。

### 4.2 路由租约与恢复

- Worker 0 按命名空间合并本机发布者，在最后一个发布者离开后撤销路由。默认租期 10 秒，约每 3.33 秒续租。写入确认后才记为成功，普通路由写入失败时按 200 毫秒至 2 秒退避重试。
- 同一节点的 Worker 需运行相同版本。除即时增量外，各 Worker 每 3 秒发送一次分块的所有权快照（L2 操作码 `0x17`），Worker 0 同时接收各进程的 L3 拉流需求。接收端只应用完整快照，10 秒没有更新则移除该 Worker 的所有权。Worker 0 每 5 秒及同伴重启后刷新远端目录镜像。
- 独立 `FETCH` 先在接入 Worker 鉴权。发布者在同机其他 Worker 时，按完整命名空间及其上级公告查找持有者，通过一次性双向认证的回环连接发送查询（操作码 `0x18`）。不转发令牌，不创建实时订阅。持有者按原请求 ID、位置范围、排序、过滤和有效期读取缓存。返回前再次检查授权与静音状态。每个对端最多同时发起 4 个查询，每个 Worker 的入站和出站查询各限 16 个，每次最多 2 MiB、2 秒。
- 精确视频补帧优先使用接入端的本地缓存。持有者返回结果时，原订阅和发布者须仍然有效，且不能达到 500 毫秒的补帧时限。实时级联结束时，持有者先发完已排队的对象，再转发 `PUBLISH_DONE` 终止状态（操作码 `0x19`）。若上游发布者在发送结束通知前断连，持有者会检查已确认的订阅请求，只结束没有替代发布者的级联转发。复用别名也可能移除旧轨道。转发端在现有的 250 毫秒空闲检查时核对轨道是否仍存在，静默本身不会令订阅结束。整个节点停机时，Worker 保留 L2 发布者别名，直到发完 `GOAWAY`。若级联连接突然中断且没有终止帧，两端均留出 20 毫秒处理同时到达的停机信号。持有者立即停止向该连接排入对象，在这段时间内保留上游引用，避免在发送 `GOAWAY` 前重置发布者的请求。收到明确的 `PUBLISH_DONE` 或 `UNSUB_TRACK` 时立即处理。
- 三级级联最多跟踪 256 个聚合前缀。首次公告及路径变更按先进先出顺序共享令牌桶，续租和撤销各自独立调度。本地发布者优先。实际容量还受后端写入延迟限制。
- 通过 `lunacast_route_leases` 查看普通和级联路由的待处理、有效及已过期数量，结合 `lunacast_route_write_failures_total` 识别写入失败。指标反映 Worker 最后一次确认的状态，目录丢失数据后，指标与实际状态之间可能存在短暂差异。
- `server/directory_sync.mbt` 负责心跳和增量同步，`route_leases.mbt` 管理普通路由，`route_owners.mbt` 处理同机所有权，`route_mirror.mbt` 刷新远端镜像。L2 控制写入超时为 250 毫秒，连接与握手共用 1 秒。一次性的撤权、静音、房间和排空广播可绕过连接失败后的 500 毫秒退避。Worker 重启后若回放失败，下次按最新策略和房间状态重试。
- 每条 L3 连接单独分配内部 Relay 对端，允许多个源站同时使用轨道别名零。原生与 Mesh 客户端在 FIN 后通告补充的流额度。使用固定版本的 MoonQUIC 分支时，单路径客户端额外记录通过验证的应用数据包，用于判断连接是否空闲。连接时钟从建连时起算，Relay 缓存过期时间仍使用 Worker 时钟。 QUIC 和 Mesh 监听端与 Worker 共用单调时钟，按统一时间基准计算拉流期限和媒体时间戳。
- QUIC 和 WebSocket 共用 `media_rate_limiter.mbt` 和 `sfu_demand.mbt`。每个连接分别累计不足 1 字节的限速额度，每次 SFU 调度只为每条视频轨解析一次分层信息。Worker 0 读取 312、392 和 472 字节的指标快照。472 字节格式单列上游拉流建立耗时，下游按成功确认的订阅计数。
- `RENDEZVOUS_TIMEOUT` 为正时，等待期间到达的匹配前缀公告可触发拉流。没有指定等待且没有可用源时返回 `DOES_NOT_EXIST`。每个 Worker 同时向最多 128 个不同的匹配发布者请求轨道，每 500 毫秒检查新增候选，单次共享拉流的期限为 2.5 秒。各订阅者在重试期间保留各自原有的等待期限。容量耗尽时可返回 `EXCESSIVE_LOAD`。本机与其他 Worker 的候选共用一次订阅，采用首个通过鉴权并完成绑定的发布者。L2 只在绑定后确认，另行统计首帧到达耗时。内部 `control_only` 订阅只保留上游引用，TCP 发送端负责回放和实时对象，不在对端节奏控制队列中重复缓存。
- 每个 `SUBSCRIBE_NAMESPACE` 请求按后缀合并本地发布者计数与外部来源状态。目录增量晚于快照到达时不会重复公告，最后一个来源离开才发送 `NAMESPACE_DONE`。每次目录同步成功后，Worker 轮流核对最多 8 个订阅。若新增后缀会使单个订阅超过 4,096 个后缀或 512 KiB 的编码键，服务端会取消该订阅。
- 自动房间目录按 Worker、房间、成员、轨道名及发布实例跟踪归属。撤销和 Worker 重启只清理对应来源，最后一个来源退出时才清理目录及 Dynacast。相同账号重入可触发旧连接存活探测，探测不授予替换权限。 Worker 每 3 秒分段交换活跃发布编号，每段独立覆盖一个区间，最多 256 项。缺失编号只清除该区间内的过期记录。归属探测也可让持有者确认撤销或重新公告当前实例。
- 录制提示按房间统计。一个录制端在同一房间订阅多条轨道时只计一次。Worker 0 只接受持有该记录的 Worker 发出的离开消息。最后一个录制端退出时，即使房间随即关闭，最新目录快照和对应增量也会移除 `recording-status`。
- MOQT 和 WebTransport 在热路径使用 `take_events_if_any()` 与 `take_actions_if_any()`。空队列返回 `None`，非空批次独立交付，回调中新写入的事件在下一次轮询时交付。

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
- `NodeId`（16-bit，最高 65,535 节点）与 `WorkerSlotId`（8-bit，单机最高 256 核）将每条 QUIC 连接固定到所属主机与 Worker，在 Wi-Fi/5G 迁移及相邻进程重启时保留路由绑定。所属 Worker 退出时，受影响的连接需要重建。QUIC v1 与 v2 的 `Initial` 及 `0-RTT` 长头包均走 Initial 路由路径，不误丢 `0-RTT`。
- `obfuscated_route = (NodeId || WorkerSlotId) ^ splitmix64_24(cluster_secret, nonce32)` 使用完整 **32-bit OS CSPRNG Nonce** 并附带 4,096 槽本地防重环（`CidGenerator` 遇 CSPRNG 故障直接报错，绝不静默退回计数器或硬编码默认密钥）。5-bit `Chk5` 仅作快速噪声过滤（$1/32$ 误包过滤），不承担密码学认证；eBPF 可在 $O(1)$ 无循环指令内解码。

<a id="platform-support"></a>

### 5.2 跨平台原生支持（Linux、macOS 与 Windows）

| 维度 | Linux（主力生产：实体机 / VM / K8s） | macOS（开发 / 边缘轻节点） | Windows（原生 MSVC / IOCP） |
| --- | --- | --- | --- |
| **构建链 / I/O 引擎** | `moonc native` + GCC/Clang / `epoll` | `moonc native` + Apple Clang / `kqueue` | `moonc native` + **MSVC** / `IOCP` |
| **单端口分流** | 两种构建默认使用 `--dispatch=pure` 用户态 CID 路由。标准版在内核支持且具备相应权限时可用 `--dispatch=ebpf`，设置 `--ebpf-fallback=true` 可允许回退。 | 用户态 CID 路由 | 用户态 CID 路由（`--dispatch=pure`） |
| **单核极简部署** | `workers = 1` 单进程直绑 UDP（0 路由跳） | `workers = 1` 单进程直绑 UDP（0 路由跳） | `workers = 1` 单进程直绑 UDP（0 路由跳） |
| **同机跨 Worker 通道** | `127.0.0.1` Loopback TCP（32B 定长直通） | `127.0.0.1` Loopback TCP（32B 定长直通） | `127.0.0.1` Loopback TCP（32B 定长直通） |

Windows CI 覆盖全部 30 个包的 Native 与 Wasm-GC 测试、构建全部 4 个 `.exe` 发行二进制、运行单 Worker 与 4-Worker `--cluster` QUIC/MOQT 端到端测试，并构建 Windows C ABI（`liblunacast_core.lib` / `lunacast_core.dll`）。原生 WSS（`--ws-listen`）与 RTMPS（`lunacast-rtmp-ingest`）通过纯 MoonBit TLS 1.3/1.2（`driver/tls_server.mbt`，基于 `moontls`）在 Linux、macOS 与 Windows 上提供完全一致的零 OpenSSL 服务端实现；全部 4 个二进制均注册 `SIGBREAK`（`CTRL_BREAK_EVENT`）以支持 Windows 协作式优雅排空。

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
  - 公开的 `0x0C` 音量属性（VAD + dBov）支持服务端在不解密载荷的情况下检测主讲人。策略要求端到端加密时，会议客户端隐藏音量，服务端无法获得该信号。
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
- **上游确认** 同一次唤醒中，Raw QUIC 和 WebTransport 优先处理待决上游请求的响应，先登记别名，再读首个子组。首次暂停的订阅也要等轨道建立，暂停期间不向该订阅者交付。QMUX 发布者的请求、响应、取消和断连使用同一套拉流状态。
- **等待和换源** 同轨请求可以共享查找，每位订阅者保留原截止时间。拒绝、旧源消失和新公告都能触发重新选源。显式等待到期返回错误 2，未请求等待且查无轨道返回 16。发布者稍后公告时也会收到匹配请求，已选源继续负责交付。
- **SFrame 认证** 按流复用 AES 轮密钥、GCM 或 HMAC 状态以及静态元数据前缀。每帧独立绑定帧头、组号、对象号和关键帧标志。接收端仅在认证成功后才接纳新缓存项并推进重放窗口。
- **大帧 AES-GCM** 每批按四块并行处理 AES 计数器，在批内复用临时空间。密钥展开、计数器构造和标签校验由 MoonCrypt 完成。MoonQUIC 按 1-RTT 方向为内置 AES 套件预建数据包和包头保护密码器，每次密钥更新后绑定实际密钥。
- **建连后的 BBR** 从首次媒体采样中排除空闲间隔。如果 ProbeRTT 打断了 Startup，探测结束后继续寻找可用带宽。已测出带宽的连接返回 ProbeBW。 参考 MsQuic 的轮次判断，MoonQUIC 用最大新确认包的原始 RTT 还原发送时间。只有确认新一轮的数据已送达，才再计一次带宽增长停滞。如果最大包号对应纯确认包，无法获得新 RTT 样本，也可由新增确认字节超过上一轮在途量判定。丢失的字节不计入。
- **BBR 丢包恢复** 仅在 ProbeBW 增益为 1 且交付活跃时按实测丢失速率补偿发送节奏。首轮上限为交付速率的八分之一，连续满足条件时为五分之一。RTT 明显升高时取消补偿。从 ProbeBW 定期进入 ProbeRTT 时，取估计 BDP 与 ACK 前在途量中较小值的一半固定探测窗口，下限为四个数据报。启动和持续拥塞后的探测仍使用下限。
- **迟到确认** 可靠帧按首次到达的有效 ACK 结算。每个发送器最多保留 64 份丢包回执，有效期为两倍基础 PTO 且不超过 2 秒，迁移时清空。BBR 在迟到 ACK 证实误判后，按实测乱序间距调整包序阈值，保留 16 个平滑 RTT。小流量的上限为 16 个包，在途量较大时上限按在途数据报数的三分之一计算，最高 32 个包。独立的丢包定时器仍按 RTT 波动留出余量。迟到 ACK 不会重复释放在途字节或更新 RTT。
- **服务端单向流额度** 由对端的 `initial_max_streams_uni` 和后续递增的 `MAX_STREAMS` 决定。超出额度的流在发送器内等待，暂不消耗连接字节额度。已有流重传、双向流和控制帧可以继续发送。
- **BBR 发布字节预算** 通过 `publish_credit` 区分待首次发送字节和全部未确认字节。前者的写前水位为拥塞窗口的四分之一，有发送速率估计时再取 5 ms 节奏预算的较小值。后者的水位为拥塞窗口加待发水位。一次完整写入可跨过水位，实际发包仍受 QUIC 拥塞控制、节奏和对端流控约束。客户端 `MoqtClientConfig::new(..., quic_cc=Bbr)` 和公网服务端 `--quic-cc=bbr` 独立生效，均默认 NewReno。
- **部分确认** 后，若仅剩少量重传字节，BBR 可有限增加可用流数。所有未确认字节仍计入预算，首尾流跨度含空洞最多为 24。扇出基准为每次阻塞的 I/O 等待只记录一个限制原因，各项等待时间可以相加。
- **空闲 BBR 连接的 SFU 基础层探测** 仅适用于没有音频预留、只有一条视频轨且所有层都来自同一条轨的连接。稀疏流量可能让发送速率估计低到无法产生新样本。当没有在途数据和 PTO 时，若按拥塞窗口与 RTT 推算的预算在 JWT 限速内能容纳基础层，分配器可恢复基础层。升级余量和退避冷却仍生效。
- **预算充足时恢复 BBR 基础层** 要求只有一条视频轨，所有层都来自该轨。在约 100 毫秒一次的调度中，同一订阅组和轨道须连续两次满足全部条件。扣除音频预留并执行 JWT 限速后，默认预算至少为基础层码率的 1.2 倍，无 PTO，且已知拥塞窗口的占用率低于 90%。此时可在升档冷却期内先恢复基础层并请求关键帧。更高层仍遵守原有的指数退避。
- **音频仍在发送时的 BBR 探测** 仅适用于单个摄像头订阅组，最低层不超过 500 kbps。保留音频后，JWT 限速仍须覆盖完整基础层和适用的重启余量。窗口与 RTT 推算的预算充足时，无 PTO 且在途数据不超过窗口一半的条件持续 200 毫秒后，允许最低层试发 600 至 2,000 毫秒。失败后按 2、4、8 秒退避。
- **高延迟下的视频恢复** 适用于 RTT 至少 200 毫秒且窗口估算为视频留下至少 150 kbps、仍不足以满足完整目标的情况。发送速率预算须覆盖音频，在途数据大于零且不超过窗口四分之一，并持续无 PTO 达两倍 RTT，等待时间限制在 600 至 1,000 毫秒。两种探测条件之间切换时重新计时。试发时报告的视频预算不超过实际可用额度。
- **长延迟链路的小窗口** 在保留音频后，可能给视频留下不足 150 kbps 的预算。若近期 RTT 基线至少为 600 毫秒，同一试发机制可从 80 kbps 起步，覆盖浏览器编码器的 64 kbps 下限并留出 25% 余量。RTT 比基线增加 250 毫秒，或在途数据超过窗口的 75% 时，立即停止这项小预算试发。其余启动条件和完整 JWT 额度要求仍然适用。
- **长延迟链路的音频送达反馈** 适用于 BBR 只能测到一路音频的情况。近期 RTT 基线至少为 600 毫秒时，每组 3 条音频流须全部排空，最近一组距今不超过 300 毫秒。在途数据须大于零且不超过窗口的一半，发送速率至少为 24 kbps，保留 64 kbps 音频预算后仍须剩余 24 kbps。连续满足条件 1.5 至 2.5 秒后，可试发摄像头最低层，时长为两倍 RTT 加 500 毫秒，上限 4 秒。初始视频额度最多 64 kbps，只有视频送达反馈可以延期。小窗口的时延、丢包和 JWT 保护仍然有效。
- **排队时保护音频** 适用于上述单路摄像头的 BBR 场景。有数据在途时，若 RTT 达到基线的两倍以上且增加至少 250 毫秒，并持续 200 毫秒，即使此前的发送速率估计仍能覆盖视频，SFU 也会暂停视频。基线在延迟降低时立即下调，路径变化后可逐步上调。没有在途数据或采样中断时清除延迟计时。
- **视频恢复反馈** 按订阅和当前绑定的轨道统计已完整排空的视频流。每新增 3 条且在途数据不超过窗口的 75%，可把基础层发送期限延至当前时间之后 500 至 1,000 毫秒。音频、局部写入和切换前的旧轨道不计入。出现 PTO 或窗口占用达到 90% 时停止探测。高层仍需满足正常预算和冷却条件。
- **浏览器 WebTransport 发布队列** 在接收媒体帧时立即计入队列深度，即使 SETUP 或 PUBLISH 仍在写入。控制写入完成后才开媒体流，同时最多处理 32 条。待发对象达到 64 个后拒绝新的视频差分帧和事件时间线对象，达到 192 个后音频或关键帧可替换排队的视频差分帧或校验事件。等待发送完成时也计入尚未放行的帧。
- **发布收尾** 用单调时钟计量 `--hold-ms`。CLI 发布与录制回放在保持期间持续驱动 QUIC，之后可再等至多 15 秒，确认媒体字节获 ACK 后才发出 `PUBLISH_DONE`。传输层 ACK 仅证明对端已接收。
- **输入完整性** CLI 对 `len32` 按无符号大端长度逐帧读取。超过 16 MiB 或在帧头、载荷中途到达 EOF 时，发布端报告出错帧的起始字节，发送 `PUBLISH_DONE` 的 `MALFORMED_TRACK` 状态并以非零状态退出。订阅端保留已接收的完整前缀并报告错误。
- **音频策略** CLI 与 Python 进程桥接在音频建轨时同时声明 `MAX_CACHE_DURATION=0` 和应用属性 `0x3C01`（`lunacast/audio`）。旧版调用若在第一个对象才指定音频，桥接会在对象属性上携带同一标记。中继在写入缓存前应用该策略，清除原有缓存并将策略传到下游。媒体类型一旦确定，桥接拒绝与其冲突的对象。
- **文件起点** 指定正数对象上限和文件路径时，CLI 请求从 `(0,0)` 开始的升序范围。CLI 的 line、raw 和 len32 数据轨道声明 `0x3C03`（`lunacast/groups/1`），要求从 `(1,0)` 起每组一个对象，组号连续。标准输出和无上限的实时订阅默认从最新组开始。
- **浏览器实时订阅** 通过 `subscribeTrack(..., {deliveryTimeoutMs})` 调用新增的 `lunacast_client_subscribe_live`，默认值 0 保留原 ABI 路径。会议为音频请求 200 毫秒，为视频和屏幕共享请求 500 毫秒。同组独立对象流使用可区分的子组 ID。每个远端视频轨按 SFrame KID 和组整理乱序帧。默认新组等关键帧最多 200 毫秒，当前组等缺失帧最多 120 毫秒，缓存上限为 8 帧或 512 KiB。当前组的丢帧不会清空同轨同密钥的后续组。
- **浏览器发布**通过 `publishConfirmedTrack` 同时等待写入完成和发布响应，超时关闭旧会话。每次 `unpublishTrack` 的默认期限为 2 秒，包含等待已排队的写入。会议页面并发启动各轨道的清理。 仅已验证备用连接的 Auto 切换会跳过旧媒体流的排空等待，仍会尝试在 600 毫秒内发送 `PUBLISH_DONE`。
- **视频恢复** 对已认证且带播放时间的帧，最多暂存 16 帧，总量仍不超过 512 KiB。当前轨道和密钥下有两张带播放时间的帧等待重排时，从上一次提交可显示画面或关键帧起计时 320 毫秒。即使没有新帧到达，到期也会请求刷新。缺帧提前补齐时取消计时。当前组即使只暂存了一帧，到修复期限也会请求刷新。该期限为 320 毫秒加剩余播放提前量，上限 460 毫秒。同轨请求共用 400 毫秒限频。当前组仍可等待参考帧，最迟到预定播放后 480 毫秒或入队后 600 毫秒，取较早者。早于关键帧到达的差分帧，须等同组首张差分帧推进解码后才能使用相同上限。计时仍从首次到达开始，刷新请求时机不变。新关键帧会取消旧组计时器。迟到超过 120 毫秒的差分帧不绘制。若紧邻的下一帧已可用，额外传输延迟超过 320 毫秒的画面也可仅用于解码。
- **关键帧请求**可通过同一 worker 的 QUIC、WebTransport 或 WebSocket QMUX 传递给当前发布者。中继合并重复的 `NEW_GROUP_REQUEST`。若更高组号的请求派发失败，已接纳的组号仍受去重保护，订阅端可重试更高组号。在线更换发布者时清除旧缓存、待发媒体及组号，保留订阅和累计流数。
- **浏览器控制流** 使用 WebTransport 发送顺序 200，优先于音频（100）、关键帧（50）、可选的关键帧校验数据（40）、选择性 FETCH 响应（30）、可选的滑动窗口校验（15）和基础层差分帧（10）。实际发送仍由传输层调度。订阅更新成功只表示本地写入端接纳了数据。关闭或重置请求流会取消该流排队中的更新。QMUX 的停止发送只影响写方向。视频重排器保留最近 4 秒内最多 128 个候选偏移量来估算最小传输延迟。认证或等待解码期间过期的候选值也会被移除。
- **摄像头发送节奏** 通常每 12 帧或 625 毫秒请求关键帧。目标码率降到标称值的四分之一及以下时，周期上限改为 48 帧或 2 秒。大关键帧后降档，或 SFrame 换钥后，保留一次 16 帧或 625 毫秒的短周期。采集速率低于 16 fps，或 32 个媒体槽位中至少有 17 个被占用时，满 625 毫秒后的下一次获准编码就请求刷新。低码率下，关键帧后的首张差分帧，或 32 个媒体发送槽位占用至少 13 个时，两次采集提交至少相隔 60 毫秒。活动层请求刷新可跳过常规抽帧。占用达到 25/32 时暂停常规采集，降至 13/32 时恢复。
- **会议上行** 仅会议页 WebTransport 启用 `liveMedia`。含头部不超过 16 KiB 的对象写完并发起关闭后，最多可临时腾出 40 个槽位。并发开流和写入至多 32 个，未结束的单向流合计至多 72 个。队列为空、实际开流与写入等操作不超过 4 个，且等待关闭的流在最近 500 毫秒内刚开始关闭或仍有关闭完成时，摄像头按每 4 条此类流占 1 个槽位计算压力，最多折算 40 条。此类流总数不超过 40 条时，合计最多占用 7 个槽位，便于恢复码率。其余操作按全额计入。排空检查和额外修复流始终按全额计算。暂停期间若队列为空、扣除上述等待关闭的流后仍占用至多 4 个槽位，且所有活动层获准后预计还剩至少 7 个槽位供音频使用，则可用八分之一的码率系数试发新采集的帧。距上次编码至少 100 毫秒才可试发，试发不解除暂停。
- **WebSocket 下行送达** 分开统计本地写入释放的额度和客户端确认收到的字节。SFU 传输期间，保活任务在上一次交互结束 250 毫秒后发送 Ping，记录此前写入的位置。收到匹配的 Pong 后才确认这部分数据。RTT 上升时先降低视频预算。如果确认变慢且积压过多，或时延持续过高，则暂停视频，继续转发音频和控制消息。确认恢复及时后解除暂停并请求关键帧。解码和播放另行统计。
- **会议 Auto** 每 500 毫秒采样一次前台已订阅的摄像头。已有画面后若音视频同时中断，客户端会在现有房间目录订阅上发送一次更新请求，借助控制应答区分断网与空闲。可在预计达到切换阈值前 2 秒内重新签票，完成 WSS 和 MOQT 握手。画面恢复即取消备用连接。确认切换后先恢复房间目录订阅，再按顺序发出媒体发布请求，并行等待各自的确认。续签继续使用 WSS。触发阈值与例外见[会议指南](meeting-guide.zh-CN.md#auto)。
- **会议连续性** 在双方完成 SETUP 后开始订阅。音频重排最多等待 60 毫秒，缓存上限为 5 包或 24 KiB。参考帧迟到或缺口超时后的 4 秒内，无播放时间的视频可以暂存最多 12 帧，每个缺口最多等待 320 毫秒。输出测试分别统计 PCM 入队、画布绘制和解码回调。
- **可选参考帧恢复** 在加密 WebTransport 下，接收端通常在看到当前组两个已认证的后续帧后，按组号与对象号 FETCH 单个 SFrame 密文。自适应计时允许下述例外。四种补帧档位的初始等待阈值均为 100 毫秒。SFU 优先读缓存，可为同一发布源合并最多 32 个已授权的回源请求。副本仍须通过视频认证与防重放检查。超时不延长绘制期限。开启补帧后，先于关键帧到达的已调度差分帧可立即使用完整的参考帧等待窗口，刷新请求仍按原有期限发送。SFU 对每条接收连接每秒最多接纳 16 个补帧请求，同时最多保留 16 条待确认的补帧响应流。
- **补帧取舍** 接收端依据同轨 FETCH 往返时间、最早到期的后续帧、新组到达情况与本地积压决定是否补取。连续三次请求未推进解码时，可额外等 20–45 毫秒。原件通过认证或新关键帧提交解码后，取消已无用的请求。发布端在关键帧待发、编码或写入期间优先保障关键帧。
- **自适应 FETCH** 在 `adaptive-fetch`、`adaptive-sliding` 和 `adaptive-idr` 下，可相对 `adaptive-repair` 将初始等待阈值提前或推后最多 40 毫秒。接收端从缺口出现时开始计时，统计一次补取可让多少个连续的后续帧进入解码，并考虑同轨近期 FETCH 往返时间、绘制与参考帧期限、请求超时和本地发送压力。若本地发送空闲且同轨近期没有失败或慢响应，等满基础间隔后，一张已认证、有调度时间且紧邻缺口的后续帧即可触发补取。仍遵守单轨 400–1,600 毫秒的请求间隔与同时最多 8 个 FETCH 的限制。
- **参考帧等待** 在三个自适应计时档位中，若仍有至少两张已调度的后续帧证实缺口，可请求下一组。根据同轨近期 FETCH 往返时间和剩余绘制时间，连续缺多帧时等待 80–120 毫秒，单个缺帧时等待 160–260 毫秒。组内首张差分帧之后的缺口还须分别满足 240 或 280 毫秒未推进可见画面。新组已经出现时不提前请求。原有 320 毫秒反馈定时器仍可先触发。各类刷新共用每轨 400 毫秒限速，发出请求不缩短原有解码参考窗口。
- **关键帧保护** 适用于启用了 SFrame 和 WebTransport 的前三种补帧档位。发送端按未完成写入的字节数、近期写入完成速率和槽位占用调整编码目标与校验片数。原始 LOC 对象保持完整。单独加密的 `events-lc-idr-v1` 事件传送 P、Q 校验片，含 Base64 的 JSON 累计字节数不超过已接纳摄像头密文的 8%。有序流只提供连续前缀，最多可补齐尾部两片。接收端同时保留最多 32 个候选，每个最多 600 毫秒，重建密文仍需通过视频认证与防重放检查。
- **自适应关键帧保护** 在 `adaptive-idr` 下保留原始 LOC、8% 校验预算和接收端认证限制。`events-lc-idr-v2` 携带片宽档位与最多三条独立校验式。接收端对通过认证的原件或恢复件发送独立加密的 `events-lc-idr-ack-v1` 回执。发布端以本地单调时钟测量含回程的确认耗时，按近期样本与编码大小调整下一张关键帧的码率提示。无有效回执时沿用本地积压判断。
- **关键帧重传调度** 由 SFU 的 `LUNACAST_QUIC_MEDIA_POLICY=keyframe` 单独启用。MoonQUIC 首次打包独立关键帧流的 FIN 后，SFU 在下一轮媒体调度时提高仍有未确认字节的当前关键帧优先级。新关键帧替代旧组时，旧流恢复基础视频优先级并继续可靠交付。
- **滑动窗口差分帧 FEC** 在 `adaptive-sliding` 下，通过 `events-lc-slide-v1` 发送单独加密的异或校验式。每个窗口包含同一发布者、同一轨道、同一组和同一密钥下连续四个摄像头差分帧，相邻窗口可重叠两帧。三个已认证的源帧和一个校验式可重建第四帧密文。重建帧必须先通过同样的认证和防重放检查，才能提交解码或参与另一窗口的恢复。接收端在同一队列中为原件、FETCH 响应和重建帧去重。额外的 8% 字节预算与关键帧校验和 FETCH 分开计算。
- **其他浏览器实验** 仅在[双端测试](./media-recovery.zh-CN.md)中启用原有四帧异或模式（`--camera-fec-window 4`）或 H.264 时间分层。SFU 可依据 LOC 时间层号和实测分层码率分配带宽。接收端只在经过认证的依赖关系与解码链匹配时跳过增强帧。
- **MSF Catalog（`draft-ietf-moq-msf-02`）**：支持独立目录（`version: "draft-02"`）、`MSF_COMPRESSION (0x78)` GZIP 压缩、`deltaUpdate` 操作（`add` / `remove` / `clone` / `update`）以及标准 `encryptionScheme: "sframe"` + 非空 `cipherSuite` 元数据；房间聚合 `["lunacast", "v1", "room", room_id]` / `"catalog"` 轨道（JSON，`packaging: "loc"`，`renderGroup` 音画同步，`altGroup` 在明文轨与 `*-sframe` 加密轨间严格隔离并在 `Independent=1` 关键帧边界零黑屏切层）。跨 Worker 发现 `altGroup` 清晰度阶梯会依次读取本地 `RoomManager` 或本 Worker 缓存的房间目录（按 `group_id` 缓存解析结果）；无房间目录的原生客户端自动退化为单轨时域 SVC 分层。
- **跨目标 Wasm-GC SDK（`wasm_sdk`，已完成）、`sframe` 核心包与零打包 `web/` Demo**：直接复用 `moqt` + `loc` + `msf` 与 500 ppm `SlewClock` / `SharedSyncPlayhead` / `LunaClient`（含 §8.8 确认态 Token Alias 状态机与 `on_stream_reset` 配额回收）编译为零宿主导入 `foreign_library` 工件（`web/lunacast_wasm.wasm`，由 `scripts/build_web_wasm.sh` 生成），直驱 `web/` 经 WebTransport（自动 `/certificate.sha256` + WebSocket `QMUX-v1` 降级）、Annex-B WebCodecs 及比特级同构的 **IETF `RFC 9605 (SFrame)` + `RFC 10079`** 媒体端到端加密（`sframe/` Sans-I/O 包与零依赖 `web/e2ee_crypto.js` WebCrypto 栈，支持紧凑可变长帧头、HKDF 密钥派生/棘轮、64-bit `KID` 及按发布者隔离的 128 帧滑动防重放窗口）运行。

---

## 7. 多实体机、多 VM 与 Kubernetes（K8s）生产规范

1. **Kubernetes 零 Conntrack 与零 CFS 限流红线**：
   - 首选 `DaemonSet` / 反亲和 `StatefulSet` + **`hostNetwork: true`** + `dnsPolicy: ClusterFirstWithHostNet`（或 Cilium eBPF 无 `kube-proxy` + `externalTrafficPolicy: Local`），彻底绕开 iptables/IPVS UDP conntrack 瓶颈；
   - **禁止设置易触发 Linux CFS 调度冻结的 CPU `limits`**，使用 `requests.cpu` 配合独占核/Static CPU Manager 保障确定性低抖动。
2. **零中断滚动升级（Make-Before-Break Graceful Drain）**：
   - K8s 配置 `PodDisruptionBudget`、`service-headless.yaml`、动态 `--node-id-from-hostname` / `LUNACAST_NODE_ID` 节点身份、分离 `/livez` + `/readyz`（排空期回 `503`）与充足 `terminationGracePeriodSeconds`；
   - 收到 `SIGTERM` → Worker 0 立刻通过 `ClusterDirectory` 将节点标为 `Draining`（拒接新 Initial）→ 所有 Worker 向在线连接下发 MOQT **`GOAWAY(new_session_uri)`** + WebTransport **`DRAIN_WEBTRANSPORT_SESSION (0x78ae)`**，触发客户端 `SessionDraining` 事件以便业务侧平滑重连至健康节点。 监督进程先停止接纳新连接，保留已有连接的双向路由，等 Worker 排空并被回收后再结束 UDP 路由。子进程的强制终止上限为排空宽限期加 500 ms。节点停机期间，若本地 QUIC 或 QMUX 对端退出，中继会释放订阅，避免向正在接收 `GOAWAY` 的对端额外发送流重置或终止通知。仅通过管理接口排空时，正常的退订和发布结束通知仍会送达。 旧版 imquic 可按[互操作指南](./build-and-interop.zh-CN.md)显式启用会话级 GOAWAY 兼容选项。
3. **多实体机 / 多 VM 混合组网**：
   - 双地址分离：`--public-uri`（`public_uri`，外部客户端公网接入 URI）与 `--mesh-advertise`（`mesh_advertise` / `NodeRecord.mesh_addr`，内网高速跨机级联）；
   - `ClusterDirectory`（Seam 5）提供四种零第三方依赖可插拔 Adapter（`EtcdDirectory`、`RedisDirectory`、`StaticGossipDirectory` 256-bit `HMAC-SHA256`、`StandaloneDirectory`），在同步命名空间路由的同时全局复制集群治理策略（按房间 `"room/<room_id>/<uid>"` 隔离的 Max-Semilattice `SubjectRevocation` 踢人作废世代——跨节点重启持久化、不误伤其他房间同名 `uid`，目录写入失败显式返回 `503` / `cluster_synced: false` + 支持 `@role:<role>` 通配的 LWW `TrackMuteRecord` 轨道静音）。

---

## 8. 精简仓库目录结构

源码构建和纯 MoonBit 构建使用固定提交的 [MoonQUIC 分支](https://github.com/websprit/moonquic/tree/lunacast-mooncakes)，包含 [PTO 确认处理修复](https://github.com/moonbitstack/moonquic/pull/1) 和 [BBR 计时修复](https://github.com/moonbitstack/moonquic/pull/2)。拉取更新后运行 `git submodule update --init --recursive`。包边界检查要求使用固定的本地源码。CI 还会在工作区外解压 LunaCast ZIP，使用 [`websprit/moonquic@0.4.2`](https://mooncakes.io/docs/websprit/moonquic) 测试外部项目。Git 版本为 rc3 更新了不透明类型 `Pacer` 的声明与生成的接口文件。ZIP 排除工作区、示例和子模块。

```text
LunaCast/
├── moon.mod                          # websprit/lunacast (Apache-2.0)
├── moon.work                         # LunaCast、MoonQUIC 和 examples/consumer
├── vendor/moonquic/                  # 源码构建使用的固定传输库
├── Dockerfile                        # 多阶段非 root（UID 10001）生产容器构建文件
├── AGENTS.md                         # 仓库级工程规范与包边界铁律
├── .github/workflows/                # Linux 和 Windows 自动检查，macOS 手动检查，发布时可选 macOS 附件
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
│   └── windows/                      # Windows Server 服务模板（--dispatch=pure，IOCP）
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
│   ├── e2e_chrome_meeting.py         # 默认回环 HTTPS 多方 Chrome 会议 E2E（WT <-> WSS、屏幕共享、TLS 热重载）
│   ├── interop_phase2_chrome.sh      # 无头 Chrome 互通测试，覆盖 WebTransport、MOQT-23 和 DRAIN/GOAWAY
│   ├── bench_phase2_udp.sh           # 可复现多轮 Phase 2 UDP 吞吐压测脚本
│   ├── bench_phase4_relay.sh         # 可复现 Phase 4 1 推 100 延迟、OS RSS 与零泄漏长稳压测脚本
│   ├── bench_phase5_cluster.sh       # 可复现 Phase 5 4-Worker 强杀 + 端口迁移 + 百连接真实 QUIC RSS 压测脚本
│   ├── bench_netem_matrix.sh         # 可复现弱网损伤矩阵基准（丢包/RTT/乱序 x SFrame 开关）
│   ├── bench_chaos_k8s.sh            # 阶段 8 四场景混沌长稳套件（三级强杀、弱网 E2EE、租户隔离、Helm/K8s）
│   └── interop_phase5_imquic.sh      # 可复现 meetecho/imquic 跨栈 MOQT draft-23 互操作验证脚本
└── web/                              # 已完成：零打包 meeting.html（REC + E2EE）+ watch.html（AAC-LC/Opus）+ AudioWorklet + lunacast_wasm.wasm
```

---

## 9. 验证方法与性能门槛

下表列出各项测试负载及对应的检查项。按环境和负载划分的实测数据见[性能报告](./performance.zh-CN.md)。

| 阶段 | 范围 | 验证方法 |
| --- | --- | --- |
| **Phase 1** | 数据包保护与传输 | `bench/phase1_probe` 分别测量 AES-128-GCM 与 ChaCha20-Poly1305 的加解密、内存中的 QUIC 和 UDP 回环，并验证数据报与 `RESET_STREAM`。 |
| **Phase 2** | UDP、CID 路由与 WebTransport draft-17 | `scripts/bench_phase2_udp.sh` 报告双进程回环吞吐的最小值、中位数与最大值。`scripts/interop_phase2_chrome.sh` 在 Chrome 中验证 WebTransport 流、数据报、MOQT draft-23 发布订阅和优雅关闭。 |
| **Phase 3** | MOQT draft-23、LOC 与 MSF | Native 和 Wasm-GC 测试覆盖线格式向量、异常输入、会话状态转换及 `ObjectChunk` 零拷贝交付。`scripts/interop_phase5_imquic.sh` 验证原生 QUIC 与 WebTransport 互操作。 |
| **Phase 4** | 中继扇出、`TrackCache` 与 `PeerPacer` | `scripts/bench_phase4_relay.sh` 测量 4 KiB 对象一推百端的扇出延迟和 1,000 个对端的峰值 RSS 增量。长稳测试覆盖 64 MiB 缓存上限、对端进出、拥塞裁剪与资源回收。可通过 `SOAK_SECONDS` 设置时长。 |
| **Phase 5** | Worker 故障、端口迁移、eBPF 分流、mTLS 级联与真实 QUIC 连接 RSS | `scripts/bench_phase5_cluster.sh` 在组号 10 暂停，验证 Worker 3 的 PID、信号发送及进程退出后继续，要求至少保留 6 个订阅端、交付 180 个对象并完成 18 次端口迁移。独立的无故障回环测试按组号、对象编号和载荷核对，每个接收端只计一次。默认 100 个订阅端必须全部收到对象，每个订阅端平均 RSS 增量低于 64 KiB。 |
| **Phase 6** | SFU、SFrame、Wasm-GC SDK、JWT 认证与房间管理 | Chrome 测试加载 `web/lunacast_wasm.wasm`，检查 WebTransport 和 WebSocket `QMUX-v1` 跨传输交付、MSF 房间目录和 LOC 关键帧。`scripts/test_sframe_webcrypto.mjs` 验证 MoonBit 与 WebCrypto 的加密和密钥轮换互操作。 |
| **Phase 7** | Simulcast、`RelayEngine::rebind_subscription_track` 与房间令牌 | 浏览器示例验证按独立关键帧切换 MSF `altGroup` 中的轨道、保持订阅端 `tx_alias` 不变，并使用 `lunacast token` 签发的 JWT 加入房间。 |
| **演进阶段 1–4** | 协议矩阵、SFrame 纪元轮换、集群路由、租户配额与 CLI | `scripts/check_protocol_matrix.py` 检查协议版本矩阵。`scripts/test_cli_e2e.sh` 验证媒体管道，`scripts/bench_netem_matrix.sh` 按配置的丢包、时延和乱序条件测量交付情况。 |
| **v0.2 阶段 5–8** | 范围过滤器、`moq-secure-objects`、MSF 时间线、SVC、C ABI、SDK、智能体、录制、RTMP 推流与部署 | Python 与 TypeScript SDK 测试、AI 语音与 RTMP 示例覆盖应用集成。`scripts/bench_chaos_k8s.sh` 验证级联恢复、丢包下的 SFrame、租户隔离与 Helm 部署。`scripts/verify_local_k8s.sh` 验证 Chrome 双向加密通话。 |
