# Building and testing LunaCast

English | [简体中文](./build-and-interop.zh-CN.md)

## Build and verify the server

Start in a recursive Git checkout. Use the [MoonBit toolchain](https://www.moonbitlang.com/download/), a native C compiler and `nm`. The default server links the five driver stubs listed in [driver/moon.pkg](../driver/moon.pkg). The portable build omits them, uses the pinned MoonQUIC submodule and leaves the source tree unchanged. The 0.2.5 macOS binaries target arm64 on macOS 26.0 or later. They use ad hoc signing and have no notarization. For an older macOS version, build with a local toolchain and verify compatibility.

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

`CLI_CAPTURE_OK` covers a short file transfer and a live-only audio track. An explicitly finite file subscription returns an error if the requested count cannot be delivered. `CLI_CLUSTER_OK` confirms that four independent subscribers received both frames from one publisher. The cluster runs on loopback with one supervisor and four workers. Use the [meeting guide](./meeting-guide.md) for authenticated sessions.

`LOC_ALLOCATIONS_OK` covers six parser functions in the server and the same paths plus `extract_loc_configs` in the FFI library. The generated Native release C contains no direct `moonbit_malloc` call sites outside the recognized error constructors. The check depends on compiler symbol names and fails if it cannot locate them. The check excludes the transport, object storage and total process memory. Use the [performance guide](./performance.md) for runtime measurements.

## Local images and Helm overrides

The chart's registry names are configurable defaults. Anonymous access to those tags is not guaranteed. Build the images locally or use a registry your nodes can reach. The examples use the chart's `v0.2.5` tag and UID/GID 10001. The Helm command renders YAML locally and enables both optional workloads for inspection.

```sh
docker build --target runtime -t local/lunacast:v0.2.5 .
docker build --target recorder -t local/lunacast-recorder:v0.2.5 .
docker build --target rtmp-ingest -t local/lunacast-rtmp-ingest:v0.2.5 .
docker run --rm --read-only --network none local/lunacast:v0.2.5 --version
docker run --rm --read-only --network none local/lunacast-recorder:v0.2.5 --help
docker run --rm --read-only --network none local/lunacast-rtmp-ingest:v0.2.5 --help
helm lint deploy/helm/lunacast --strict
helm template local deploy/helm/lunacast \
  --set image.repository=local/lunacast \
  --set recorder.enabled=true --set recorder.image.repository=local/lunacast-recorder \
  --set rtmpIngest.enabled=true --set rtmpIngest.image.repository=local/lunacast-rtmp-ingest
```

For a deployment, load all required images on the nodes or set each `repository` and `tag` to an available build. Configure credentials, trusted certificates, persistent storage and a reachable relay address before enabling the recorder or gateway. See [deployment prerequisites](../deploy/README.md). A standalone validation image runs the repository checks without a cluster or source mount. Look for `VALIDATION_POD_OK`.

```sh
docker build --target validation -t lunacast-validation:local .
docker run --rm lunacast-validation:local bash scripts/test_validation_pod.sh
```

## Independent MOQT interoperability

The following revisions were exercised in an isolated Debian 12 ARM64 environment. Install MoonBit and the following build dependencies in the test environment.

`util-linux patch pkg-config build-essential automake autoconf libtool libtool-bin cmake libglib2.0-dev libjansson-dev libconfig-dev libmicrohttpd-dev libcurl4-openssl-dev libbrotli-dev python3 procps libevent-dev zlib1g-dev libnghttp3-dev libssl-dev git curl ca-certificates`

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

The default runs a new process per case, seven each on Raw QUIC and WebTransport. `--continuous` runs all seven in one process per transport. Both modes use the same relay for Raw followed by WebTransport. The local examples disable certificate verification for loopback development certificates.

On Linux, the harness runs the external clients with `taskset -c <first permitted CPU> chrt -b 0`. This reduces preemption by the GLib thread during endpoint startup. For the original control program alone, the launcher also sets [Linux timer slack](https://man7.org/linux/man-pages/man5/proc_pid_timerslack_ns.5.html) to 50 ms in its own process before `exec`. The harness checks that the value survives `exec` and records it in `scheduling.txt`. Neither the relay nor the media examples inherit the extra slack. Protocol deadlines and case order are unchanged.

Upstream `134ccba` can race in [timer cleanup](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/quic.c#L254-L260). A separate race can occur after the last test reports success. The [controller](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L389) polls every microsecond and can remove a publisher while its [ready callback](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L492-L497) is pending. Timer slack lets Linux coalesce these wakeups. The scheduling settings reduce the risk without changing upstream source or binaries. To collect a separate run under system defaults, use `IMQUIC_SCHEDULING=native ./scripts/interop_phase5_imquic.sh --continuous`. This is the default on other platforms.

Run `--record-pair` from a clean recursive checkout. The release check uses the unmodified Linux controller and requires clean tracked files at all three pinned external revisions. Each of two rounds has 20 stages. Under `_build/interop/<timestamp>-upstream/round-{1,2}/` you will find the revisions, SHA-256 hashes of LunaCast, its CLI, all three imquic programs and the loaded library, scheduling details, TAP, stderr, exit codes, media logs and metrics. Every stage has a result file, including skipped stages. A nonzero exit, timeout, incomplete TAP, failed subtest or GLib critical error fails the run. No stage is retried.

Each transport also runs against a fresh relay. In case six, `announce-subscribe`, both the publisher and the subscriber must report acceptance. In case seven, `subscribe-before-announce`, the controller must send a subscription and receive a response. The `.outcome` file records the response and whether the publisher announced. With no publisher and no [rendezvous wait](https://www.ietf.org/archive/id/draft-ietf-moq-transport-23.html#section-9.19.6), an immediate error is expected. A stale publisher can also cause a timeout. The separate `late` and `multi-late` stages exercise a positive wait with real objects.

Both recovery tests kill an announced Raw QUIC publisher and verify that the relay still holds its connection. The single-worker test first runs the WebTransport controller on that relay. In both tests a replacement WebTransport publisher and Raw QUIC subscriber then exchange the clock fragments on the same relay and track. Check `prior.status`, `result.status` and `handoff.status` for the injected exit, exact first and subsequent objects and cleanup. Only the old connection may remain, with no active track.

In paired media tests the harness ends the publisher first. It waits for that process to exit before stopping a subscriber still running after `PUBLISH_DONE`. Concurrent shutdown can leave an upstream callback running after the publisher prints `Bye!`. The check requires that line to be the final output of both clients and rejects GLib errors even after exact delivery.

Other stages compare subgroups with properties, datagrams and both WebTransport directions. The four-worker checks exercise direct publication and pulls after namespace announcements. They require objects on two worker slots, an active cascade, a first-frame observation and four correct cache budgets in one snapshot. The CLI cases check missing tracks and six competing publishers. In the six-publisher cases the harness pauses the matching publisher after its announcement. It resumes that process once the other five have logged the request, before a fast response can cancel their streams. All six must record a request and only the matching source may send data. A reset alone does not count. See `owner.status` and `result.status`. The [delivery matrix](./protocol-matrix.md#live-delivery-evidence) lists the stage names. Preconfigured relays without local metrics are marked `external-unverified` and excluded from release evidence.

### Default scheduler comparison

On Linux ARM64 the original controller can log `GLib-CRITICAL` or exit 139 even after producing valid TAP. Run this comparison against the same clean checkout. Use `--record` for a single diagnostic suite.

```sh
moon run --deny-warn scripts/imquic_control.mbtx -- --compare-native
```

The comparison builds a temporary copy of the [control program](./interop/imquic-134ccba-endpoint-lifecycle.patch) with Git blob `f9d44d6ef9408fb1d9767cd0deb6622ee0c74464`. It starts the first endpoint on the event loop, detaches callbacks before reading results and closes connections before releasing clients on the loop. The shared library, case order, deadlines, assertions, media clients and relay binaries stay unchanged. The original tree stays clean.

CI saves both native rounds for each controller under `_build/interop-native/` in the separate `imquic-native-<commit>` artifact. Each round runs continuous Raw QUIC and WebTransport on a shared relay and again on fresh relays. The original controller's native failures stay visible as warnings with raw exit codes. A failed patched controller, missing evidence or unexpected relay exit fails the comparison. Only the two original `--record-pair` rounds supply the release archive.
