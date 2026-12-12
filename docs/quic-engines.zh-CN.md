# 选择 QUIC 引擎

[English](./quic-engines.md) | 简体中文

LunaCast 公网服务端在启动时选择 QUIC 实现。四种引擎均支持原生 `moqt-23` 和 HTTP/3 WebTransport，共享 MoonBit 协议、中继、SFU 和认证代码。详见[实测数据与限制](./performance.zh-CN.md#quic-engines)。

| `--quic-engine` | 实测版本 | 默认拥塞控制 | `--quic-cc=bbr` | `--quic-cc=newreno` |
| --- | --- | --- | --- | --- |
| `moonquic` | websprit 分支 `46d343e` | NewReno | 分支的 BBR 实现 | 支持 |
| `msquic` | Microsoft 2.5.14 | Cubic | 预览版 BBR | 拒绝启动 |
| `quiche` | Cloudflare 0.30.1 | Cubic | BBRv2 gcongestion | Reno |
| `picoquic` | private-octopus `d99fc523` | NewReno | picoquic BBR | 支持 |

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
- 在宿主机构建 release 版服务端、UDP 代理和 Web SDK。使用本地 OrbStack 上下文与 Google Chrome，针对每种引擎运行 `python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE --image lunacast:validation-all --quic-engine=quiche --quic-cc=bbr --profile=loss5_rtt60_reord2 --sample-seconds=10 --require-output`。
