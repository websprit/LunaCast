# Building and testing LunaCast

English | [简体中文](./build-and-interop.zh-CN.md)

## Build and verify the server

Start in a recursive Git checkout. Use `moonc` 1.0.0-rc3 or newer from the [MoonBit toolchain](https://www.moonbitlang.com/download/), a native C compiler and `nm`. The default server links the five driver stubs listed in [driver/moon.pkg](../driver/moon.pkg). The portable build omits them, uses the pinned MoonQUIC submodule and leaves the source tree unchanged. When a release includes macOS binaries, they target arm64 on macOS 15.0 or later. They use ad hoc signing and have no notarization. If your release has no macOS archive or you use an older macOS version, build with a local toolchain and verify compatibility. Both builds keep the resident supervisor for worker restarts and cleanup. Worker 0 owns the directory and sibling route updates.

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

`CLI_CAPTURE_OK` covers a short file transfer and a live-only audio track. An explicitly finite file subscription returns an error if the requested count cannot be delivered. `CLI_CLUSTER_OK` confirms that four independent subscribers received both frames from one publisher. The cluster runs on loopback with one supervisor and four workers. Use the [meeting guide](./meeting-guide.md) for authenticated sessions.

`CLUSTER_PROCESSES_OK` covers one and four workers. The current CLI sends files directly, writes to stdin immediately or waits for confirmation. The checks compare bytes, delay attachment and expire the first group. The four-worker tests briefly suspend one of their own child processes. A published 0.2.6 client checks cache lifetime across versions. A real `SIGTERM` to the parent must deliver `GOAWAY` to every waiting subscriber and every active client.

`LOC_ALLOCATIONS_OK` covers six parser functions in the server and the same paths plus `extract_loc_configs` in the FFI library. The generated Native release C contains no direct `moonbit_malloc` call sites outside the recognized error constructors. The check depends on compiler symbol names and fails if it cannot locate them. The check excludes the transport, object storage and total process memory. Use the [performance guide](./performance.md) for runtime measurements.

## Local images and Helm overrides

The chart's registry names are configurable defaults. Anonymous access to those tags is not guaranteed. Build the images locally or use a registry your nodes can reach. The examples use the chart's `v0.2.14` tag and UID/GID 10001. The Helm command renders YAML locally and enables both optional workloads for inspection.

```sh
docker build --target runtime -t local/lunacast:v0.2.14 .
docker build --target recorder -t local/lunacast-recorder:v0.2.14 .
docker build --target rtmp-ingest -t local/lunacast-rtmp-ingest:v0.2.14 .
docker run --rm --read-only --network none local/lunacast:v0.2.14 --version
docker run --rm --read-only --network none local/lunacast-recorder:v0.2.14 --help
docker run --rm --read-only --network none local/lunacast-rtmp-ingest:v0.2.14 --help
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

The default runs a new process per case, seven each on Raw QUIC and WebTransport. `--continuous` runs all seven in one process per transport. Both modes use the same relay for Raw followed by WebTransport. The local examples disable certificate verification for loopback development certificates.

On Linux, the harness runs the external clients with `taskset -c <first permitted CPU> chrt -b 0`. This reduces preemption by the GLib thread during endpoint startup. For the original control program alone, the launcher also sets [Linux timer slack](https://man7.org/linux/man-pages/man5/proc_pid_timerslack_ns.5.html) to 50 ms in its own process before `exec`. The harness checks that the value survives `exec` and records it in `scheduling.txt`. Neither the relay nor the media examples inherit the extra slack. Protocol deadlines and case order are unchanged.

Upstream `134ccba` can race in [timer cleanup](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/quic.c#L254-L260). A separate race can occur after the last test reports success. The [controller](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L389) polls every microsecond and can remove a publisher while its [ready callback](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L492-L497) is pending. Timer slack lets Linux coalesce these wakeups. The scheduling settings reduce the risk without changing upstream source or binaries. To collect a separate run under system defaults, use `IMQUIC_SCHEDULING=native ./scripts/interop_phase5_imquic.sh --continuous`. This is the default on other platforms.

Run `--record-pair` from a clean recursive checkout. The release check uses the unmodified Linux controller, publisher and subscriber and requires clean tracked files at all three pinned external revisions. Each of two rounds has 26 stages. Under `_build/interop/<timestamp>-upstream/round-{1,2}/` you will find the revisions, SHA-256 hashes of LunaCast, its CLI, all three imquic programs and the loaded library, scheduling details, TAP, stderr, exit codes, media logs and metrics. Every stage has a result file, including skipped stages. A nonzero exit, timeout, incomplete TAP, failed subtest or GLib critical error fails the run. No stage is retried.

Each transport also runs against a fresh relay. In case six, `announce-subscribe`, both the publisher and the subscriber must report acceptance. In case seven, `subscribe-before-announce`, the controller must send a subscription and receive a response. The `.outcome` file records the response and whether the publisher announced. With no publisher and no [rendezvous wait](https://www.ietf.org/archive/id/draft-ietf-moq-transport-23.html#section-9.19.6), an immediate error is expected. A stale publisher can also cause a timeout. The separate `late` and `multi-late` stages exercise a positive wait with real objects.

Both recovery tests kill an announced Raw QUIC publisher and confirm that the relay still holds its connection. The single-worker test first runs the WebTransport controller on that relay. A replacement WebTransport publisher and Raw QUIC subscriber then exchange clock fragments on the same relay and track. After another complete tick and 200 ms of matching, stable data, the harness stops only the publisher. The subscriber must receive one `PUBLISH_DONE` and exit on its own. Both clients must report disconnection exactly once.

Check `prior.status`, `retirement.status`, `handoff.status` and `cleanup.metrics`. Only the old connection may remain, with no active track or cascade pull. The other 20 delivery stages save `health-after` and send `SIGTERM` to the relay. Each connected endpoint must parse one session `GOAWAY`, exit cleanly and end its log with `Bye!`. During a node drain, the active media pair must keep its publication and request streams intact until exit. Neither peer may report a stream reset, a missing subscription or a track end. An ordinary last-viewer unsubscribe still cancels the upstream request. A GLib critical, late callback or missing evidence fails the media check even when all payloads match.

[Draft §9.2](https://www.ietf.org/archive/id/draft-ietf-moq-transport-23.html#section-9.2) defines a session `GOAWAY` with a new URI and timeout. The [original imquic parser](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/moq.c#L3925-L3933) also reads an older request ID. Only the 20 drain stages explicitly set `--imquic-legacy-goaway=true`. See `relay-options.txt` and `drain.status`. This switch defaults to off. When enabled, it appends the next server request ID only for a session drain to a peer that sends exactly one SETUP implementation hint of `imquic 0.0.3/alpha`. Request streams, ordinary clients and the draft codec remain unchanged.

Other stages compare subgroups with properties, datagrams and both WebTransport directions. For each media object they compare the group, subgroup, object ID, priority, length, property count, delivery mode and clock fragment. The four-worker checks exercise direct publication and pulls after namespace announcements. They require objects on two worker slots, an active cascade, a first-frame observation and four correct cache budgets in one snapshot. The CLI cases check missing tracks and six competing publishers. In the six-publisher cases the harness pauses the matching publisher after its announcement. It resumes that process once the other five have logged the request, before a fast response can cancel their streams. All six must record a request and only the matching source may send data. A reset alone does not count. See `owner.status` and `result.status`. The [delivery matrix](./protocol-matrix.md#live-delivery-evidence) lists the stage names. Preconfigured relays without local metrics are marked `external-unverified` and excluded from release evidence.

Three more cases run with both one and four workers. In `stale-late`, the subscriber waits 450 ms after an abrupt publisher loss before the replacement starts. In `wrong-first`, a different track in the same namespace rejects the request before the matching publisher joins. In `additional`, a second publisher announces after delivery starts. A snapshot taken at a fixed file length must contain at least two complete clock fragments before the second announcement and remain an exact prefix of the final output. The second publisher must see exactly one matching request while the first five subscriber objects still match the original sender. Four-worker stage names use the `multi-` prefix. `missing` and `multi-missing` each request a missing track twice. A zero wait requires error 16. A 700 ms wait requires error 2 after the deadline and no output file. See `expiry.status`.

### Default scheduler comparison

The original controller can report a GLib error or crash during startup or after printing the last TAP result. The following commands run the original build alone, compare all three configurations, or isolate one of the two changes.

```sh
IMQUIC_SCHEDULING=native moon run --deny-warn scripts/imquic_control.mbtx -- --record-pair
moon run --deny-warn scripts/imquic_control.mbtx -- --native-pair
moon run --deny-warn scripts/imquic_control.mbtx -- --compare-native-full
moon run --deny-warn scripts/imquic_control.mbtx -- --lifecycle-pair
moon run --deny-warn scripts/imquic_control.mbtx -- --library-pair
```

| Runner | Programs | Shared library | Evidence |
| --- | --- | --- | --- |
| `upstream` | Original controller, publisher and subscriber | Original | `versions.txt` |
| `lifecycle-patch` | [Controller](./interop/imquic-134ccba-endpoint-lifecycle.patch) and [media examples](./interop/imquic-134ccba-media-lifecycle.patch) with synchronized startup and teardown | Original | `companion.txt` |
| `loop-library` | The same three executables as `upstream`, checked by SHA-256 | [Endpoint lifecycle patch](./interop/imquic-134ccba-loop-lifecycle.patch) | `library.txt` |

The script builds changes in a temporary directory using the configured upstream build. It checks the actual library selected by the Linux loader. Each run uses the same relay, cases, deadlines and assertions. The library can synchronize endpoint shutdown only after the application calls it. The original controller can remove its callback state earlier. Use the corrected examples to address that application race.

Linux ARM64 runs each configuration twice under the inherited scheduler. Each round contains 26 stages, 19 control processes and 49 top-level TAP cases. On Linux x86-64, `--compare-native` tests the original and corrected controllers with the original library on shared and fresh relays, for 3 stages, 4 processes and 28 cases per round.

Every round must pass. In `_build/interop-native/`, the `summary.txt` field `reviewed` describes the completeness of the diagnostics. Even a known stack trace with `reviewed=true` fails the command if `passed=false`. A nonzero exit, GLib critical error, incomplete TAP, media mismatch, unhealthy relay or missing evidence blocks release. See [reproduction and stack traces](./interop/imquic-lifecycle.md).

In the release archive, `*-upstream/` and `arm64-batch/` contain the original x86-64 and ARM64 batch runs. Both architectures must pass both rounds strictly. The default-scheduler comparisons appear in `x86_64-native/` and `arm64-native/`. Start with each comparison's `summary.txt`. Each batch directory also includes `process.log` from 20 independent process scenarios using the same relay and CLI binaries.
