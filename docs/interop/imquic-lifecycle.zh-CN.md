# imquic 端点生命周期复现

[English](./imquic-lifecycle.md) | 简体中文

按[构建指南](../build-and-interop.zh-CN.md)准备原生 Linux ARM64 环境和 `IMQUIC_EXAMPLES_DIR`。上游固定为 `134ccba28182456d3a2ee999b3b73733da76f2cb`。在仓库根目录的 Bash 子终端执行以下命令，使用空闲的本机端口和专用临时目录存储日志。保持 `SCHED_OTHER`、优先级 0 和系统默认的亲和性与定时器容差。仅对回环开发证书关闭验证。

```sh
moon build --target native --release cmd/lunacast
BIN="$PWD"/_build/native/release/build/websprit/lunacast/cmd/lunacast/lunacast.exe
logs=$(mktemp -d) || exit 1
cd "$logs" || exit 1
pwd
"$BIN" --workers=1 --listen=127.0.0.1:4433 --admin-http=127.0.0.1:9088 \
  --allow-unauthenticated=true >relay.log 2>&1 &
pid=$!
trap 'kill -TERM "$pid" 2>/dev/null || true' EXIT
for n in $(seq 1 100); do
  kill -0 "$pid" || exit 1
  curl --noproxy '*' -fsS http://127.0.0.1:9088/healthz >health 2>/dev/null && break
  sleep 0.1
done
test -s health && kill -0 "$pid" || exit 1
export LD_LIBRARY_PATH="$IMQUIC_EXAMPLES_DIR/../src/.libs${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
ctl="$IMQUIC_EXAMPLES_DIR/.libs/imquic-moq-interop-test"
export TLS_DISABLE_VERIFY=1 VERBOSE=1 RELAY_URL=https://127.0.0.1:4433/moq
unset TESTCASE
uname -sm
chrt -p $$
sha256sum "$ctl"
for n in $(seq 1 12); do
  code=0
  "$ctl" >"$n.tap" 2>"$n.stderr" || code=$?
  printf 'n=%s exit=%s ok=%s\n' "$n" "$code" "$(grep -c '^ok ' "$n.tap")"
  grep -E 'GLib-(CRITICAL|ERROR)' "$n.stderr" || true
  curl --noproxy '*' -fsS http://127.0.0.1:9088/healthz >"$n.health" || break
done
kill -TERM "$pid"
wait "$pid"
trap - EXIT
```

对 Raw QUIC 使用 `RELAY_URL=moqt://127.0.0.1:4433`。缩小到单项时，在循环前运行 `export TESTCASE=setup-only`。每次都保留退出码、标准错误和完整 TAP。这个循环只用于诊断，连续用例的正式检查还会验证 7 个用例的顺序、嵌套断言、订阅结果和中继存活情况。短批次可能全部通过。

## 两个独立的 WebTransport 崩溃样本

两次原版控制程序分别在完成 5 项、2 项后因 `SIGSEGV` 退出。离线调用栈中的相同帧如下，省略了进程地址和线程编号。

```text
imquic-loop
  g_mutex_lock
  imquic_quic_next_step             quic.c:256
  imquic_network_source_dispatch    loop.c:71
  g_main_context_dispatch
  g_main_loop_run
  imquic_loop_thread                loop.c:39
main
  g_usleep
  imquic_moq_interop_perform_test   moq-interop-test.c:389
```

[定时器创建](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/loop.c#L179-L185)会交给事件循环并释放创建方的引用。[下一次调度](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/quic.c#L254-L260)会销毁旧事件源。启动端点和事件回调都能触发调度。另一个竞争发生在测试即将退出时，主线程会回收仍可能收到回调的客户端。这两份栈只定位了对应的 WebTransport 样本。单独的 139、超时和任何未知断言都需要独立检查。

另一份原版 Raw QUIC 的 `subscribe-before-announce` 单项记录在 TAP 通过后以 139 退出。栈顶为 `imquic_moq_interop_publish_namespace_accepted`（`moq-interop-test.c:602`），上一层是 `imquic_moq_parse_request_ok`（`moq.c:2693`）。单独的退出码无法确定调用位置。

在隔离的 Linux 测试环境中，如果 `core_pattern` 为 `core` 或 `core.%p`，可安装 GDB 和 util-linux 并为对照命令设置 `IMQUIC_NATIVE_BACKTRACE=1`。脚本只对控制进程设置 128 MiB 的转储上限，结束后离线读取，公开证据中只写匹配的函数和行号。临时目录随即删除。若系统不支持或未能获得有效堆栈，未知信号仍会阻断检查。

[控制程序补丁](./imquic-134ccba-endpoint-lifecycle.patch)将端点启动、解除回调与释放放在事件循环上执行。原版发布和订阅示例也曾在启动时报告 `g_source_destroy` 引用计数断言。`--compare-native-full` 在临时目录里另行构建[修补后的媒体示例](./imquic-134ccba-media-lifecycle.patch)，关闭时持有连接引用，在事件循环上启动和释放端点。原版源码和程序保持不变，两组共用同一动态库、用例、时限和断言。请核对 `versions.txt` 和 `companion.txt` 中的散列。修补版通过只能证明该配置的结果。公开记录不包含内存转储和环境变量。

一次四 Worker WebTransport 测试中，订阅端在 `Bye!` 之后还输出了 `Connection closed`。该上游版本的 [`imquic_deinit`](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/imquic.c#L65-L71) 释放协议状态时没有等待事件循环结束。两个媒体对照程序在释放最后一个端点后，由应用主线程调用[循环停止函数](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/loop.c#L149-L154)，等待事件线程退出。该函数是此版本的内部接口。对照仍加载原版动态库，结束行之后出现回调会导致检查失败。

## 仅修补动态库的对照

[动态库补丁](./imquic-134ccba-loop-lifecycle.patch)在所属 [GLib 上下文](https://docs.gtk.org/glib/method.MainContext.invoke.html)上注册套接字并启动 QUIC。关闭时在同一上下文移除套接字，等待正在分发的回调结束，在应用释放协议状态前等待循环线程退出。通知新连接、会话就绪和命名空间已接受之前都会检查端点是否正在关闭。控制、发布和订阅程序逐字节复用原版可执行文件。

[原版控制程序](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L94-L102)在调用 `imquic_shutdown_endpoint` 之前就从自己的表中移除了连接，动态库无法保护此前的操作。在 Debian ARM64 上单独运行 `subscribe-before-announce` 时，即使应用了动态库补丁，也曾在 TAP 报告成功之后于 `moq-interop-test.c:602` 崩溃。上文的控制程序补丁会先在所属线程上解除回调，再释放相关状态。定位问题时应区分这两层。

运行 `moon run --deny-warn scripts/imquic_control.mbtx -- --library-pair` 可单独对修补库执行两轮完整测试。改用 `--compare-native-full` 可同时独立运行原版和修补示例。请对照 `versions.txt`、`companion.txt` 和 `library.txt` 中的程序与库散列。发布检查要求所有组的两轮均通过，已定位的调用栈也不会豁免失败。
