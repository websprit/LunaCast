# 构建和测试 LunaCast

[English](./build-and-interop.md) | 简体中文

## 构建并验证服务端

在包含子模块的 Git 仓库根目录操作。准备好 [MoonBit 工具链](https://www.moonbitlang.com/download/)、本机 C 编译器和 `nm`。默认服务端链接 [driver/moon.pkg](../driver/moon.pkg) 中列出的五个 C 文件。纯 MoonBit 构建排除这五个文件，使用固定版本的 MoonQUIC 子模块，不修改原始源码。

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

Chart 中的镜像仓库名称是可配置的默认值，无法保证相应标签允许匿名拉取。可在本地构建镜像，也可使用节点有权访问的镜像仓库。示例沿用 Chart 的 `v0.2.3` 标签和 UID/GID 10001。Helm 命令仅在本地渲染 YAML，并开启两个可选工作负载供检查。

```sh
docker build --target runtime -t local/lunacast:v0.2.3 .
docker build --target recorder -t local/lunacast-recorder:v0.2.3 .
docker build --target rtmp-ingest -t local/lunacast-rtmp-ingest:v0.2.3 .
docker run --rm --read-only --network none local/lunacast:v0.2.3 --version
docker run --rm --read-only --network none local/lunacast-recorder:v0.2.3 --help
docker run --rm --read-only --network none local/lunacast-rtmp-ingest:v0.2.3 --help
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

`build-essential automake autoconf libtool libtool-bin cmake libglib2.0-dev libjansson-dev libconfig-dev libmicrohttpd-dev libcurl4-openssl-dev libbrotli-dev python3 procps libevent-dev zlib1g-dev libnghttp3-dev libssl-dev git curl ca-certificates`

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
```

默认命令为每个控制用例启动独立的 imquic 进程，原生 QUIC 和 WebTransport 各运行七项。`--continuous` 为每种传输各启动一个进程，连续运行七项，以检查各用例之间的资源清理。两种模式还会检查子组转发、数据报转发、WebTransport 到 QUIC 的桥接和四 Worker 级联。测试在本机回环使用开发证书与合成数据，外部工具在这项本地测试中关闭证书校验。

每个进程的 `.tap`、`.stderr` 和 `.status` 文件保存在 `_build/interop/<时间戳>-<模式>/`。状态文件分别记录进程退出码、TAP 检查结果和最终判定。进程非零退出、超时、用例缺失或名称不符、子测试失败或出现 `GLib-CRITICAL` 都会导致本次运行失败。脚本不会自动重试。

使用干净的递归克隆和上面的依赖布局，设置 `IMQUIC_EXAMPLES_DIR` 后运行 `moon run --deny-warn scripts/imquic_control.mbtx -- --record`。脚本使用回环中继，在 `_build/interop/<时间戳>-<控制程序类型>/` 保留两种模式的原始记录、媒体测试日志、退出码和 `versions.txt`。版本文件包含 LunaCast、MoonQUIC、imquic、picoquic、picotls 的提交，以及控制程序源码的 Git 对象 ID、编译器和平台。修改外部测试程序前后请分别构建并保存独立记录。即使第一个模式失败，脚本也会运行第二个模式。任一模式失败都会导致命令失败。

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
