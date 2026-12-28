# 构建和测试 LunaCast

[English](./build-and-interop.md) | 简体中文

## 构建并验证服务端

在包含子模块的 Git 仓库根目录操作。准备好包含 `moonc` 1.0.0-rc3 或更新版本的 [MoonBit 工具链](https://www.moonbitlang.com/download/)、本机 C 编译器和 `nm`。默认服务端链接 [driver/moon.pkg](../driver/moon.pkg) 中列出的五个 C 文件。纯 MoonBit 构建排除这五个文件，使用固定版本的 MoonQUIC 子模块，不修改原始源码。部分版本提供预编译的 macOS 工具，面向 arm64 和 macOS 15.0 及以上版本，采用临时签名，未公证。若所选版本没有 macOS 附件，或使用较早的 macOS，请用本机工具链从源码构建并验证兼容性。两种构建都保留常驻监督进程来回收和拉起异常退出的 Worker。Worker 0 负责节点目录和同机路由同步。

```sh
git submodule update --init --recursive
moon update
moon version --all
moon run --deny-warn scripts/check_toolchain.mbtx
moon build --target native --release cmd/lunacast cmd/lunacast-cli
moon run --deny-warn scripts/test_cli_capture.mbtx
moon run --deny-warn scripts/test_cli_capture.mbtx -- --cluster
moon run --target native --deny-warn scripts/test_cluster_process.mbtx
moon run --deny-warn scripts/check_loc_allocations.mbtx
moon run --deny-warn scripts/build_pure.mbtx
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure --cluster
moon run --target native --deny-warn scripts/test_cluster_process.mbtx -- --bin-dir _build/pure/bin
```

`CLI_CAPTURE_OK` 覆盖接收数量不足的文件传输和仅供实时订阅的音频轨道。文件订阅指定对象数量后，未能收齐就会返回错误。`CLI_CLUSTER_OK` 确认四个独立订阅端都收到了同一发布端发出的两帧数据。测试集群在本机回环运行，包含一个监督进程和四个 Worker。带身份认证的会话请参阅[会议指南](./meeting-guide.zh-CN.md)。

`CLUSTER_PROCESSES_OK` 覆盖 1 和 4 个 Worker。用当前构建的 CLI 检查从文件直接发布、立即写入标准输入、延迟接入、等齐订阅后再发送、首组过期和逐字节比对。四 Worker 试验会短暂暂停测试集群自己的一个子进程。另用已发布的 0.2.6 客户端验证跨版本缓存有效期，向监督进程发送真实的 `SIGTERM`，逐个检查等待中的订阅端和收发中的客户端收到的 `GOAWAY`。

`LOC_ALLOCATIONS_OK` 表示服务端的六个解析函数以及 FFI 中的相同路径和 `extract_loc_configs` 生成的 Native release C 代码中，除已识别的错误构造外，未发现直接调用 `moonbit_malloc` 的位置。此检查依赖编译器符号命名，找不到指定函数时会失败。检查范围不含传输层、对象存储和进程总内存。运行时测量见[性能指南](./performance.zh-CN.md)。

## 本地镜像与 Helm 配置

Chart 中的镜像仓库名称是可配置的默认值，无法保证相应标签允许匿名拉取。可在本地构建镜像，也可使用节点有权访问的镜像仓库。示例沿用 Chart 的 `v0.2.12` 标签和 UID/GID 10001。Helm 命令仅在本地渲染 YAML，并开启两个可选工作负载供检查。

```sh
docker build --target runtime -t local/lunacast:v0.2.12 .
docker build --target recorder -t local/lunacast-recorder:v0.2.12 .
docker build --target rtmp-ingest -t local/lunacast-rtmp-ingest:v0.2.12 .
docker run --rm --read-only --network none local/lunacast:v0.2.12 --version
docker run --rm --read-only --network none local/lunacast-recorder:v0.2.12 --help
docker run --rm --read-only --network none local/lunacast-rtmp-ingest:v0.2.12 --help
helm lint deploy/helm/lunacast --strict
helm template local deploy/helm/lunacast \
  --set image.repository=local/lunacast \
  --set recorder.enabled=true --set recorder.image.repository=local/lunacast-recorder \
  --set rtmpIngest.enabled=true --set rtmpIngest.image.repository=local/lunacast-rtmp-ingest
```

实际部署时，请将需要的镜像加载到节点，或将各自的 `repository` 和 `tag` 指向可用构建。启用录制器或网关前，请配置凭据、可信证书、持久存储和可访问的中继地址。详见[部署前提](../deploy/README.md)。独立验证镜像可以在没有集群和源码挂载的环境中运行仓库检查，完成标志为 `VALIDATION_POD_OK`。

```sh
docker build --target validation -t lunacast-validation:local .
docker run --rm lunacast-validation:local bash scripts/test_validation_pod.sh
```

## 独立 MOQT 互通测试

以下版本已在隔离的 Debian 12 ARM64 环境中验证。请在测试环境中安装 MoonBit 和以下构建依赖。

`util-linux patch pkg-config build-essential automake autoconf libtool libtool-bin cmake libglib2.0-dev libjansson-dev libconfig-dev libmicrohttpd-dev libcurl4-openssl-dev libbrotli-dev python3 procps libevent-dev zlib1g-dev libnghttp3-dev libssl-dev git curl ca-certificates`

```sh
LAB=$(mktemp -d)
git clone https://github.com/websprit/imquic.git "$LAB/imquic"
git -C "$LAB/imquic" checkout --detach 464ff893f0e603609ea4bb50bf1b6670ee558e55
git clone https://github.com/private-octopus/picoquic.git "$LAB/imquic/picoquic"
git -C "$LAB/imquic/picoquic" checkout --detach 55c3553324cec2a93c5910957b9fd1bc03e49f60
git clone https://github.com/h2o/picotls.git "$LAB/picotls"
git -C "$LAB/picotls" checkout --detach e446233b4100ebcdec60901c05bfb7f4cd369c5d
git -C "$LAB/picotls" submodule update --init --recursive
(
  set -e
  cd "$LAB/imquic/picoquic"
  cmake -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DPICOQUIC_FETCH_PTLS=Y \
    -DFETCHCONTENT_SOURCE_DIR_PICOTLS="$LAB/picotls" -DBUILD_TESTING=OFF .
  make -j4
  cd ..
  sh autogen.sh
  ./configure --enable-moq-examples
  make -j4
)
export IMQUIC_EXAMPLES_DIR="$LAB/imquic/examples"
./scripts/interop_phase5_imquic.sh
./scripts/interop_phase5_imquic.sh --continuous
moon run --deny-warn scripts/imquic_control.mbtx -- --record-pair
moon run --deny-warn scripts/imquic_control.mbtx -- --native-pair
```

默认模式为每个用例启动独立进程，Raw QUIC 和 WebTransport 各七项。`--continuous` 为每种传输各启动一个进程，在其中连续运行七项。两种模式都对同一中继先测 Raw，再测 WebTransport。测试使用开发证书，外部示例仅在回环测试中关闭证书验证。

Linux 下，测试工具对外部客户端执行 `taskset -c <允许的首个 CPU> chrt -b 0`，减少启动端点时 GLib 线程唤醒造成的抢占。仅在启动原版控制程序时，启动器在自身进程内将 [Linux 定时器容差](https://man7.org/linux/man-pages/man5/proc_pid_timerslack_ns.5.html) 设为 50 ms，再通过 `exec` 执行原程序。测试工具检查 `exec` 后的生效值并写入 `scheduling.txt`。中继和媒体示例均不继承这项额外容差。协议期限和用例顺序保持不变。

上游 `134ccba` 的[定时器清理](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/quic.c#L254-L260)存在竞态。最后一项报告成功后，还可能触发另一处竞态。[控制程序](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L389)每微秒轮询一次，可能在发布者的[就绪回调](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L492-L497)执行前移除发布者。定时器容差允许 Linux 合并这些唤醒。调度设置可降低风险，上游源码和二进制保持原样。用 `IMQUIC_SCHEDULING=native ./scripts/interop_phase5_imquic.sh --continuous` 单独记录系统默认调度下的对照结果。非 Linux 平台默认采用系统调度。

从干净的递归检出执行 `--record-pair`。发布检查使用未修改的 Linux 原版控制程序、发布端和订阅端，三份外部源码都必须位于固定提交且已跟踪文件没有修改。共两轮，每轮 26 个阶段。`_build/interop/<时间戳>-upstream/round-{1,2}/` 保存版本、LunaCast、CLI、三个 imquic 程序和实际加载的动态库的 SHA-256、调度方式、TAP、标准错误、退出码、媒体日志和指标。每个阶段独立记录结果，未运行的也有状态标记。非零退出、超时、TAP 缺项、子用例失败或 GLib 严重错误都会导致检查失败。各阶段均不重试。

每种传输还会单独连接新中继。第六项 `announce-subscribe` 要求发布者和订阅者都报告成功。第七项 `subscribe-before-announce` 要求控制程序发出订阅并收到响应。`.outcome` 文件记录响应结果和发布者是否已公告。没有可用发布者且未请求[等待发布者](https://www.ietf.org/archive/id/draft-ietf-moq-transport-23.html#section-9.19.6)时，应立即返回错误。残留的发布者连接也可能导致超时。单独的 `late` 和 `multi-late` 阶段通过真实对象验证非零等待。

两项恢复测试均强制终止已公告命名空间的 Raw QUIC 发布者，确认中继仍保留旧连接。单 Worker 测试先在该中继上运行 WebTransport 控制程序。新 WebTransport 发布者与 Raw QUIC 订阅者随后在原中继、原轨道上交换时钟片段。再收到一次完整时钟更新且收发内容连续 200 毫秒一致、不再变化后，测试程序只停止发布者。订阅者必须收到一次 `PUBLISH_DONE` 并自行退出。两端各自必须恰好报告一次断连。

检查 `prior.status`、`retirement.status`、`handoff.status` 和 `cleanup.metrics`。最终只能保留旧连接，活跃轨道和级联拉流数必须归零。其余 20 个交付阶段保存 `health-after` 后向中继发送 `SIGTERM`。每个在线端点都必须解析一次会话级 `GOAWAY`，正常退出且最后一行为 `Bye!`。节点排空时，活跃媒体流和请求流要保持到端点退出。发布端和订阅端都不能报告流重置、订阅丢失或轨道结束。正常运行时最后一名订阅者退订仍会取消上游请求。无论载荷是否一致，GLib 严重错误、退出后回调和缺失证据都会导致媒体检查失败。

[草案第 9.2 节](https://www.ietf.org/archive/id/draft-ietf-moq-transport-23.html#section-9.2)的会话级 `GOAWAY` 只含新 URI 和超时。[imquic 原版解析器](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/moq.c#L3925-L3933)还读取旧的请求 ID。仅上述 20 个阶段显式设置 `--imquic-legacy-goaway=true`，见 `relay-options.txt` 和 `drain.status`。默认禁用。开启后仅当客户端在 SETUP 中唯一且精确地声明 `imquic 0.0.3/alpha` 时，中继在会话级通知末尾追加下一个服务端请求 ID。请求流、普通客户端和草案编解码器不变。

其他阶段核对带属性的子组、数据报和 WebTransport 两个方向，逐一比对媒体对象的组号、子组号、对象号、优先级、长度、属性数量、交付方式和时钟片段。四 Worker 测试分别覆盖直接发布和命名空间公告后的拉流，同一份快照必须显示两个 Worker 收到对象、级联活跃、观察到首帧且四份缓存预算正确。CLI 用例验证缺失轨道和 6 个候选发布者。在 6 个发布者的场景中，测试程序会在公告后暂停匹配的发布者，等另外 5 个都记录到请求再恢复该进程，避免快速响应提前取消其他请求流。6 个发布者都必须记录到请求，只有匹配源可以发送数据。单独的流重置不算收到请求。详见 `owner.status` 和 `result.status`。[交付矩阵](./protocol-matrix.zh-CN.md#直播交付验证)列出各阶段名称。外部预置中继没有本地管理指标时，结果标为 `external-unverified`，不用于发布。

单 Worker 与四 Worker 各增加三项。旧发布端被强制终止后，`stale-late` 先让订阅端等待 450 ms，再启动新源。`wrong-first` 先让同命名空间的其他轨道拒绝请求，再接入正确轨道。`additional` 先确认第一路已经交付，再接入第二个发布端。第二次公告前按当时的文件长度读取快照，其中至少要有两个完整的时钟片段，且快照必须与最终输出的开头逐字节一致。新源只应收到一次匹配请求，订阅端的前五个对象必须继续与原源一致。四 Worker 对应阶段带 `multi-` 前缀。 `missing` 和 `multi-missing` 各请求两次缺失轨道。等待 0 毫秒时要求错误 16。等待 700 毫秒时要求错误 2、经过时间足够且未创建输出文件，见 `expiry.status`。

### 系统默认调度对照

原版控制程序可能在启动时或打印最后一项 TAP 结果后报告 GLib 错误或崩溃。以下命令依次用于单独运行原版、比较全部三组、单独运行修补示例和单独运行修补库。

```sh
IMQUIC_SCHEDULING=native moon run --deny-warn scripts/imquic_control.mbtx -- --record-pair
moon run --deny-warn scripts/imquic_control.mbtx -- --native-pair
moon run --deny-warn scripts/imquic_control.mbtx -- --compare-native-full
moon run --deny-warn scripts/imquic_control.mbtx -- --lifecycle-pair
moon run --deny-warn scripts/imquic_control.mbtx -- --library-pair
```

| 组别 | 程序 | 动态库 | 记录文件 |
| --- | --- | --- | --- |
| `upstream` | 原版控制、发布和订阅程序 | 原版 | `versions.txt` |
| `lifecycle-patch` | 同步启动和退出的[控制程序](./interop/imquic-134ccba-endpoint-lifecycle.patch)与[媒体示例](./interop/imquic-134ccba-media-lifecycle.patch) | 原版 | `companion.txt` |
| `loop-library` | 与 `upstream` 相同的三个可执行文件，逐一比对 SHA-256 | [端点生命周期补丁](./interop/imquic-134ccba-loop-lifecycle.patch) | `library.txt` |

脚本在临时目录复用上游的构建配置，并核对 Linux 加载器实际选择的库。三组使用相同的中继、用例、时限和断言。动态库只能在应用发起关闭后同步端点的退出过程。原版控制程序可能提前移除回调所需的状态，这一应用层竞争由示例补丁处理。

Linux ARM64 保持系统默认调度，三组各执行两轮。每轮 26 个阶段、19 个控制进程、49 个顶层 TAP 用例。Linux x86-64 的 `--compare-native` 让原版和修补版控制程序使用原版库，对共享中继和新启动的中继进行检查，每轮共 3 个阶段、4 个进程、28 个用例。

每轮都必须通过。`_build/interop-native/` 下 `summary.txt` 中的 `reviewed` 表示诊断材料是否完整。即使是已定位的调用栈且 `reviewed=true`，只要 `passed=false`，命令就会失败。非零退出码、GLib 严重错误、TAP 不完整、媒体不匹配、中继异常或证据缺失都会阻止发布。详见[复现方法和调用栈](./interop/imquic-lifecycle.zh-CN.md)。

发布包中的 `*-upstream/` 与 `arm64-batch/` 分别存放 x86-64 和 ARM64 原版批处理调度记录。两种架构都要求严格通过两轮。`x86_64-native/` 与 `arm64-native/` 分别保存默认调度的对照，解压后先看对应的 `summary.txt`。两份批处理记录各自的 `process.log` 使用相同中继及 CLI 二进制，列出 20 个独立进程测试的结果。
