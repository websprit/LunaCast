# 选择 QUIC 引擎

[English](./quic-engines.md) | 简体中文

LunaCast 公网服务端在启动时选择 QUIC 实现。四种引擎均支持原生 `moqt-23` 和 HTTP/3 WebTransport，共享 MoonBit 协议、中继、SFU 和认证代码。详见[实测数据与限制](./performance.zh-CN.md#quic-engines)。

| `--quic-engine` | 实测版本 | 默认拥塞控制 | `--quic-cc=bbr` | `--quic-cc=newreno` |
| --- | --- | --- | --- | --- |
| `moonquic` | websprit 分支 `25bed89` | NewReno | 分支的 BBR 实现 | 支持 |
| `msquic` | Microsoft 2.5.14 | Cubic | 预览版 BBR | 拒绝启动 |
| `quiche` | Cloudflare 0.30.1 | Cubic | BBRv2 gcongestion | Reno |
| `picoquic` | private-octopus `d99fc523` + [媒体补丁](../engines/picoquic/bbr-media.patch) | NewReno | BBR1L | 支持 |

### MoonQUIC 单 worker 加速

[MoonQUIC 分支改动](https://github.com/websprit/moonquic/pull/1)按流维护未确认字节数和待发送状态，避免轮询空闲流。LunaCast 在 Linux 上将已到发送时间的 UDP 包按最多 16 个一批提交，立即发送未满批次，短写只补发未提交的后缀。代理回程和不支持批量发送的平台保留逐包路径。

使用 OpenSSL 3 开发头文件编译且运行时可加载 `libcrypto.so.3` 时，Linux 服务端默认用 EVP 执行协商好的 1-RTT ChaCha20-Poly1305 和包头保护。服务端在创建 QUIC 端点时探测 EVP，因此空闲 RSS 已包含进程加载加密库的一次性开销。每个方向和密钥阶段独立持有上下文。TLS 协商、密钥派生、拥塞控制及 SFrame 保持不变。缺少支持或启动前设置 `LUNACAST_DISABLE_NATIVE_CRYPTO=1` 时使用 MoonBit 实现。认证失败会丢弃该包。

双向传输时，Chrome 在上行丢包后可能只发出对下行的确认。若最近 32 个包号内出现缺口，MoonQUIC 可将新的接收范围随已有的单个 STREAM 或 DATAGRAM 帧反馈给对端。每个符合条件的新最大包号最多反馈一次，遵守报文空间与最大确认延迟限制。不会单独发送确认包，也不会改变正常确认的调度。

Linux 直发且启用批量发送时，MoonQUIC BBR 对已确认的连接每轮最多取两个就绪包。每包独立检查发送时间和拥塞窗口。握手时可对缺片和重复请求发出有限探测。详见[握手与百端对照](./benchmarks/quic-tail-20261212.zh-CN.md)。

LunaCast 将安装的 `websprit/moonquic@0.4.2` 与子模块固定的 [`25bed89`](https://github.com/websprit/moonquic/commit/25bed8945a4baa94a6314d241f4386e7fd02caf6) 逐文件比对。重置流时按已发送偏移量报告最终长度，单独的 FIN 在确认前保持有效。可通过 [媒体恢复实验](./media-recovery.zh-CN.md) 启用流调度与包构造追踪。其他引擎保持各自的调度逻辑。

持续 FETCH 时，服务端按对端初始额度和后续 `MAX_STREAMS` 更新开启双向流。浏览器在这些流上的回复不占用浏览器主动开启双向流的额度。遵循 [RFC 9000 §3.2](https://www.rfc-editor.org/rfc/rfc9000.html#section-3.2)，对端发起的双向流可以在额度内先收到 `STOP_SENDING` 或 `MAX_STREAM_DATA`。取消未开始的回复时只重置发送方向，迟到的请求仍可读取。部署时请同时更新服务端和浏览器 SDK。

### BBR 丢包恢复与发送节奏

MoonQUIC BBR 在切换速率前按旧速率结算发送额度。如果已确定下一个发送的是短重传，发送器和唤醒定时器按载荷长度预留额度，最低 64 字节。新数据、探测包和优先级未定的候选包沿用原有规则。

按时间判定 STREAM 重传再次丢失仍需后续包的 ACK。重传用基础时间阈值，通常取最新 RTT 和平滑 RTT 中较大值的 9/8。首次发送保留学到的乱序宽限，包数阈值仍然自适应。每组在途包最多跟踪 128 个这样的重传。

只有连续十个负载充足且有丢包的 ProbeBW 采样均低于峰值的 75%，才会下调过时的带宽估计。每次最多下调八分之一，同时为近期最高速率保留 25% 的探测余量。空闲、路径变更和 RTT 明显升高会中断计数。

请同时重新构建可选插件和服务端以启用这些设置。各引擎的默认拥塞控制保持不变。弱网以 MoonQUIC BBR 为基准，高并发以 MsQuic BBR 为基准。

- **quiche** 在确认误判丢包后放宽丢包判定。BBRv2 启动阶段判定带宽停止增长的等待时间从 3 轮延长到 5 轮，初始窗口、发送增益和丢包退出条件保持不变。配置依赖锁定版本的 `internal` 特性，升级时需重跑乱序测试。
- **picoquic** 显式选择 BBR 时采用 BBR1L。构建时对锁定源码的导出副本打补丁。发送额度以 8 ms 为目标，受 MTU 和 64 KiB 限制。确认乱序后，1-RTT 丢包判定门限可从 3 个包提高到最多 32 个包，时间判定仍然生效。丢包率按 32 个包平滑，保留 20% 门限和连续超时响应。UDP 适配器尚未传递 ECN 信号。
- 公网 picoquic BBR 连接和同时使用 `--server-mode=relay`、`--high-throughput` 的公网 MoonQUIC BBR 连接采用 32 KiB 流写入水位，让 25,000 字节的帧能在首个 ACK 前写完。其他连接沿用配置的水位（默认 20 KiB）。队列预算和截止时间不变。picoquic 发送循环在一次唤醒没有产出数据时继续检查其他到期连接，遇到本地 UDP 发送受阻时在下一轮重试原数据报一次。

## 构建与切换

普通构建保留内置 MoonQUIC 监听器。使用 Docker BuildKit 在仓库根目录构建可选 Linux 镜像。`validation` 目标包含对照测试工具，部署时以 `runtime` 目标为基础镜像。

```sh
git submodule update --init --recursive
docker build --target validation -t lunacast:validation .
docker build -f engines/Dockerfile --build-arg BASE=lunacast:validation -t lunacast:validation-all .
docker build --target runtime -t lunacast:local .
docker build -f engines/Dockerfile -t lunacast:all .
```

也可以在目标 CPU 架构的 Debian 12 上分别构建插件。安装 GCC、G++、make、git、cmake、pkg-config、curl、ca-certificates、libssl-dev、Perl、Clang、libclang-dev 和 Rust 1.91。第二个目录用于缓存源码和中间产物，放在运行镜像之外。已有插件目录时，最后一步可以离线打包。

```sh
out="$(mktemp -d)"
cache="$(mktemp -d)"
engines/msquic/build.sh "$out/msquic" "$cache/msquic"
engines/quiche/build.sh "$out/quiche" "$cache/quiche"
engines/picoquic/build.sh "$out/picoquic" "$cache/picoquic"
engines/picoquic/test.sh "$out/picoquic" "$cache/picoquic"
docker build --target prebuilt -f engines/Dockerfile --build-arg BASE=lunacast:local -t lunacast:all "$out"
```

沿用服务端凭据，在原有参数中设置 `--workers=1 --dispatch=pure --quic-engine=quiche --quic-cc=bbr`。省略 `--quic-cc` 即使用引擎默认值。重启后检查 `LUNACAST_READY` 中的 `quic_engine=quiche quic_cc=bbr`。缺少库、ABI 不匹配或配置不受支持时，服务无法进入就绪状态。默认从 `/usr/local/lib/lunacast/<name>/liblc_<name>.so` 加载。开发时可将 `LUNACAST_QUIC_PLUGIN_DIR` 设为受信任插件根目录的绝对路径。拥有该目录写权限的用户可以服务端身份执行代码。

Helm 参数为 `server.quicEngine`、`server.quicCC`、`server.workers` 和 `server.dispatch`。直接使用 YAML 时，在 ConfigMap 中修改 `LUNACAST_QUIC_ENGINE`、`LUNACAST_WORKERS` 和 `LUNACAST_DISPATCH`，更新镜像后滚动重启。每个 Pod 使用一个直接监听的外部引擎。多 Worker CID 路由、代理返回封装、eBPF、mTLS Mesh 和原生客户端仍使用 MoonQUIC。WSS 传输保持独立。切回 `moonquic` 并重启即可回退。

## 实现与验证

- [ABI v1](../engines/lc_quic.h) 将轮询与发送串行化。MsQuic 每个注册实例使用一个工作线程，通过有界队列交接事件。quiche 和 picoquic 由宿主循环驱动非阻塞 UDP。公网监听器使用证书指纹校验所对应的同一套证书。Linux 通过匿名内存文件传入凭据，需能访问 `/proc/self/fd`。
- 各适配器的流控窗口、ACK 策略和发送节奏不同。MsQuic 关闭发送缓冲并跟踪完成回调，picoquic 读取发送队列与 ACK 区间，quiche 统计等待交给库的字节。即便队列归零，仍需接收端确认实际交付。MoonQUIC 的高吞吐预设不会覆盖插件的传输参数。
- 在验证镜像中运行 `LUNACAST_TEST_QUIC_PLUGINS=1 moon test --target native driver/engine_test.mbt`。Linux 下运行 `cc -I ~/.moon/include engines/bridge_test.c ~/.moon/lib/runtime/runtime.c -ldl -lm -o /tmp/lc-bridge-test && /tmp/lc-bridge-test` 验证超限隔离。Rust 适配器另支持 `cargo test --release --locked --manifest-path engines/quiche/Cargo.toml`。
- 在独立 Pod 的验证镜像中运行 `moon run scripts/compare_quic_engines.mbtx -- /tmp/new-results`，每次选择新目录。脚本保留 72 个单项 JSON 文件，任一项未完整交付时返回非零状态。复现单项时为 `scripts/bench_netem_matrix.sh` 分别指定 `NETEM_ENGINE`、`NETEM_SERVER_CC` 和客户端的 `NETEM_CC`。
- 在输出目录后追加 `--loss` 可运行 [36 轮持续丢包专项](./benchmarks/quic-fanout-20261212.zh-CN.md)，每轮使用 BBR 和 SFrame 发布 500 帧。单进程客户端在部分交付时也会统计从计划发布到接收达到 1 秒的帧数。Chrome 可选择对应档位并通过 `--netem-seed` 复测指定种子。
- 在宿主机构建 release 版服务端、UDP 代理和 Web SDK。使用本地 OrbStack 上下文与 Google Chrome，针对每种引擎运行 `python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE --image lunacast:validation-all --quic-engine=quiche --quic-cc=bbr --profile=loss5_rtt60_reord2 --sample-seconds=10 --require-output`。
