# 构建和测试 LunaCast

[English](./build-and-interop.md) | 简体中文

## 构建并验证服务端

在包含子模块的 Git 仓库根目录操作。准备好 [MoonBit 工具链](https://www.moonbitlang.com/download/)、本机 C 编译器和 `nm`。默认服务端链接 [driver/moon.pkg](../driver/moon.pkg) 中列出的五个 C 文件。纯 MoonBit 构建排除这五个文件，使用固定版本的 MoonQUIC 子模块，不修改原始源码。 0.2.4 的预编译 macOS 工具面向 arm64 和 macOS 26.0 及以上版本，采用临时签名，未公证。其他版本的 macOS 请用本机工具链从源码构建并验证兼容性。

```sh
git submodule update --init --recursive
moon update
moon version --all
moon run --deny-warn scripts/check_toolchain.mbtx
moon build --target native --release cmd/lunacast cmd/lunacast-cli
moon run --deny-warn scripts/test_cli_capture.mbtx
moon run --deny-warn scripts/check_loc_allocations.mbtx
moon run --deny-warn scripts/build_pure.mbtx
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure
moon run --deny-warn scripts/test_cli_capture.mbtx -- --pure --cluster
```

`CLI_CAPTURE_OK` 覆盖接收数量不足的文件传输和仅供实时订阅的音频轨道。文件订阅指定对象数量后，未能收齐就会返回错误。`CLI_CLUSTER_OK` 确认四个独立订阅端都收到了同一发布端发出的两帧数据。测试集群在本机回环运行，包含一个监督进程和四个 Worker。带身份认证的会话请参阅[会议指南](./meeting-guide.zh-CN.md)。

`LOC_ALLOCATIONS_OK` 表示服务端的六个解析函数以及 FFI 中的相同路径和 `extract_loc_configs` 生成的 Native release C 代码中，除已识别的错误构造外，未发现直接调用 `moonbit_malloc` 的位置。此检查依赖编译器符号命名，找不到指定函数时会失败。检查范围不含传输层、对象存储和进程总内存。运行时测量见[性能指南](./performance.zh-CN.md)。

## 本地镜像与 Helm 配置

Chart 中的镜像仓库名称是可配置的默认值，无法保证相应标签允许匿名拉取。可在本地构建镜像，也可使用节点有权访问的镜像仓库。示例沿用 Chart 的 `v0.2.4` 标签和 UID/GID 10001。Helm 命令仅在本地渲染 YAML，并开启两个可选工作负载供检查。

```sh
docker build --target runtime -t local/lunacast:v0.2.4 .
docker build --target recorder -t local/lunacast-recorder:v0.2.4 .
docker build --target rtmp-ingest -t local/lunacast-rtmp-ingest:v0.2.4 .
docker run --rm --read-only --network none local/lunacast:v0.2.4 --version
docker run --rm --read-only --network none local/lunacast-recorder:v0.2.4 --help
docker run --rm --read-only --network none local/lunacast-rtmp-ingest:v0.2.4 --help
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

`util-linux pkg-config build-essential automake autoconf libtool libtool-bin cmake libglib2.0-dev libjansson-dev libconfig-dev libmicrohttpd-dev libcurl4-openssl-dev libbrotli-dev python3 procps libevent-dev zlib1g-dev libnghttp3-dev libssl-dev git curl ca-certificates`

```sh
LAB=$(mktemp -d)
git clone https://github.com/meetecho/imquic.git "$LAB/imquic"
git -C "$LAB/imquic" checkout --detach 134ccba28182456d3a2ee999b3b73733da76f2cb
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
```

默认模式为每个用例启动独立进程，Raw QUIC 和 WebTransport 各七项。`--continuous` 为每种传输各启动一个进程，在其中连续运行七项。两种模式都对同一中继先测 Raw，再测 WebTransport。测试使用开发证书，外部示例仅在回环测试中关闭证书验证。

Linux 下，测试工具对外部客户端执行 `taskset -c <允许的首个 CPU> chrt -b 0`，减少启动端点时 GLib 线程唤醒造成的抢占。仅在启动原版控制程序时，启动器在自身进程内将 [Linux 定时器容差](https://man7.org/linux/man-pages/man5/proc_pid_timerslack_ns.5.html) 设为 50 ms，再通过 `exec` 执行原程序。测试工具检查 `exec` 后的生效值并写入 `scheduling.txt`。中继和媒体示例均不继承这项额外容差。协议期限和用例顺序保持不变。

上游 `134ccba` 的[定时器清理](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/quic.c#L254-L260)存在竞态。最后一项报告成功后，还可能触发另一处竞态。[控制程序](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L389)每微秒轮询一次，可能在发布者的[就绪回调](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L492-L497)执行前移除发布者。定时器容差允许 Linux 合并这些唤醒。调度设置可降低风险，上游源码和二进制保持原样。用 `IMQUIC_SCHEDULING=native ./scripts/interop_phase5_imquic.sh --continuous` 单独记录系统默认调度下的对照结果。非 Linux 平台默认采用系统调度。

请从干净的递归检出执行 `--record-pair`。Linux 发布检查要求三份外部源码都位于固定提交且已跟踪文件没有修改。每轮在 `_build/interop/<时间戳>-upstream/round-{1,2}/` 保存版本、实际服务端、三个客户端和加载的 imquic 动态库的 SHA-256、调度方式、控制面 TAP、标准错误、退出状态、媒体日志和指标。每个阶段独立保留结果。未运行的阶段有状态标记。非零退出、超时、TAP 缺项、子用例失败或 `GLib-CRITICAL` 都会失败。失败后不会自动重试。

每轮额外使用新中继独立执行两种传输，再强制终止已公告命名空间的 Raw 发布者，确认服务器仍保留旧连接后复测 WebTransport。第六项 `announce-subscribe` 要求新发布者和订阅者都报告成功。第七项 `subscribe-before-announce` 必须观察到订阅请求及响应，`.outcome` 文件记录响应结果和发布者是否已公告。没有可用发布者且未请求[等待发布者](https://www.ietf.org/archive/id/draft-ietf-moq-transport-23.html#section-9.19.6)时，中继应立即返回错误。故障恢复时，示例发布者不会确认此次订阅，超时响应也可结束该用例。

媒体阶段分别运行带属性的子组、数据报、WebTransport 到 Raw QUIC 和四 Worker 级联。脚本比较两端对象组号、对象号、顺序、长度、文本载荷、投递方式和属性，并检查双方退出状态。跨 Worker 还要求同一次采样中出现两个承载连接的 Worker、活跃级联和四份正确的缓存预算。外部预置中继没有本地管理指标时，结果标为 `external-unverified`，不用于发布。

使用 `moon run --deny-warn scripts/imquic_control.mbtx -- --record` 可单独保存一轮诊断，包括以下可选补丁的对照结果。对照组与原版分目录存放。

### 可选的 imquic 测试程序调整

在 Linux ARM64 上，imquic `134ccba` 控制测试程序连续运行时偶尔会报告 GLib 定时器错误，并以 139 退出。请先保留原版运行结果，再在同一终端的 LunaCast 根目录执行以下命令。使用临时的 imquic 源码目录。[补丁](./interop/imquic-134ccba-endpoint-lifecycle.patch) 在 imquic 回调线程启动首个端点，并在移除每个客户端前请求正常关闭连接。它只调整外部控制测试程序。imquic 库、媒体工具、断言、超时、用例顺序和 LunaCast 二进制均保持不变。

```sh
test "$(git -C "$LAB/imquic" rev-parse HEAD)" = 134ccba28182456d3a2ee999b3b73733da76f2cb &&
  test "$(git -C "$LAB/imquic" hash-object examples/moq-interop-test.c)" = e2af88b985e3d0e7542570b565f0907426fab3f5 &&
  git -C "$LAB/imquic" apply --unidiff-zero "$PWD/docs/interop/imquic-134ccba-endpoint-lifecycle.patch" &&
  test "$(git -C "$LAB/imquic" hash-object examples/moq-interop-test.c)" = 70e7b6b1d43c1bf2baa74cdd35e28ed83f8b0331 &&
  make -C "$LAB/imquic/examples" -j4 &&
  ./scripts/interop_phase5_imquic.sh &&
  ./scripts/interop_phase5_imquic.sh --continuous
```

请分别记录原版和调整后的结果。如需恢复原版，执行 `git -C "$LAB/imquic" apply --unidiff-zero -R "$PWD/docs/interop/imquic-134ccba-endpoint-lifecycle.patch"` 撤销补丁，再重新构建示例。
