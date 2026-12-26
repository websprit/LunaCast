# Building and testing LunaCast

English | [简体中文](./build-and-interop.zh-CN.md)

## Build and verify the server

Start in a recursive Git checkout. Use the [MoonBit toolchain](https://www.moonbitlang.com/download/), a native C compiler and `nm`. The default server links the five driver stubs listed in [driver/moon.pkg](../driver/moon.pkg). The portable build omits them, uses the pinned MoonQUIC submodule and leaves the source tree unchanged.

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

The chart's registry names are configurable defaults. Anonymous access to those tags is not guaranteed. Build the images locally or use a registry your nodes can reach. The examples use the chart's `v0.2.3` tag and UID/GID 10001. The Helm command renders YAML locally and enables both optional workloads for inspection.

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

For a deployment, load all required images on the nodes or set each `repository` and `tag` to an available build. Configure credentials, trusted certificates, persistent storage and a reachable relay address before enabling the recorder or gateway. See [deployment prerequisites](../deploy/README.md). A standalone validation image runs the repository checks without a cluster or source mount. Look for `VALIDATION_POD_OK`.

```sh
docker build --target validation -t lunacast-validation:local .
docker run --rm lunacast-validation:local bash scripts/test_validation_pod.sh
```

## Independent MOQT interoperability

The following revisions were exercised in an isolated Debian 12 ARM64 environment. Install MoonBit and the following build dependencies in the test environment.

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

The default command launches a fresh imquic process per control case, seven on raw QUIC and seven on WebTransport. `--continuous` runs all seven on each transport in a single process per transport to exercise teardown between cases. Both commands also check subgroup and datagram forwarding, WebTransport-to-QUIC bridging and a four-worker cascade. They use development certificates and synthetic data on loopback. The external tools disable certificate verification for this local test.

Each process writes `.tap`, `.stderr` and `.status` under `_build/interop/<timestamp>-<mode>/`. The status records the exit code, TAP result and final verdict. A nonzero exit, timeout, missing or unexpected case, failed subtest or `GLib-CRITICAL` fails the run. The script does not retry.

Use a clean recursive checkout and the dependency layout above. After setting `IMQUIC_EXAMPLES_DIR`, run `moon run --deny-warn scripts/imquic_control.mbtx -- --record`. The recorder uses loopback relays and saves raw output, media logs, exit codes and `versions.txt` under `_build/interop/<timestamp>-<runner>/`. It records the revisions of LunaCast, MoonQUIC, imquic, picoquic and picotls, the Git blob ID of the controller source, compiler and platform. Rebuild and record separately before and after changing the external runner. Both modes run even when the first fails. Either failure makes the command fail.

### Optional imquic test runner adjustment

With imquic `134ccba` on Linux ARM64, the control program sometimes logged a GLib timer error and exited with code 139 during continuous runs. To reproduce the comparison, keep the original results, then run the commands below from the LunaCast root in the same shell. Use a disposable imquic checkout. The [patch](./interop/imquic-134ccba-endpoint-lifecycle.patch) starts the first endpoint on the imquic callback thread and requests a graceful close before removing each client. It changes only the external control test. The imquic library, media tools, assertions, timeouts, case order and LunaCast binaries stay unchanged.

```sh
test "$(git -C "$LAB/imquic" rev-parse HEAD)" = 134ccba28182456d3a2ee999b3b73733da76f2cb &&
  test "$(git -C "$LAB/imquic" hash-object examples/moq-interop-test.c)" = e2af88b985e3d0e7542570b565f0907426fab3f5 &&
  git -C "$LAB/imquic" apply --unidiff-zero "$PWD/docs/interop/imquic-134ccba-endpoint-lifecycle.patch" &&
  test "$(git -C "$LAB/imquic" hash-object examples/moq-interop-test.c)" = 70e7b6b1d43c1bf2baa74cdd35e28ed83f8b0331 &&
  make -C "$LAB/imquic/examples" -j4 &&
  ./scripts/interop_phase5_imquic.sh &&
  ./scripts/interop_phase5_imquic.sh --continuous
```

Record the original and adjusted runs separately. To return to the original runner, reverse the patch with `git -C "$LAB/imquic" apply --unidiff-zero -R "$PWD/docs/interop/imquic-134ccba-endpoint-lifecycle.patch"` and rebuild the examples.
