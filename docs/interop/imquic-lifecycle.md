# Reproducing the imquic endpoint race

English | [简体中文](./imquic-lifecycle.zh-CN.md)

Use the [build guide](../build-and-interop.md) to prepare native Linux ARM64 and `IMQUIC_EXAMPLES_DIR`. The pinned upstream commit is `134ccba28182456d3a2ee999b3b73733da76f2cb`. Run the following in a Bash subshell from the repository root with free local ports and a private temporary log directory. Keep `SCHED_OTHER`, priority 0, default affinity and default timer slack. Certificate verification is disabled for the loopback development certificate only.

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

Use `RELAY_URL=moqt://127.0.0.1:4433` for Raw QUIC. To narrow the run to one case, set `export TESTCASE=setup-only` before the loop. Keep each exit status, stderr and full TAP. This loop is diagnostic. The strict continuous check also validates the order of seven cases, nested assertions, subscription outcomes and relay health. Short runs can all pass.

## Two independent WebTransport crashes

The original controller terminated with `SIGSEGV` after 5 and 2 completed cases respectively. The two offline backtraces share these frames, with process addresses and thread IDs removed.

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

[Timer creation](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/loop.c#L179-L185) attaches a source to the loop and drops the creator's reference. [Rescheduling](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/quic.c#L254-L260) destroys the previous source. Both endpoint startup and event callbacks can reschedule it. A separate race occurs at teardown when the main thread releases a client with callbacks still in flight. These traces locate only the two WebTransport samples. A signal without a trace or a matching diagnostic, a timeout or any unknown assertion requires separate investigation.

A separate original Raw QUIC run of `subscribe-before-announce` exited 139 after the single case passed. The top frame was `imquic_moq_interop_publish_namespace_accepted` at `moq-interop-test.c:602`, called from `imquic_moq_parse_request_ok` at `moq.c:2693`. The exit code alone cannot identify a frame.

In an isolated Linux test environment where `core_pattern` is `core` or `core.%p`, install GDB and util-linux and set `IMQUIC_NATIVE_BACKTRACE=1` on the comparison command. The script sets a 128 MiB dump limit only on controller processes, reads any dump offline, saves only matching function and line identifiers and deletes the temporary directory. A signal without identifying evidence still fails when the system cannot supply a trace.

The [controller patch](./imquic-134ccba-endpoint-lifecycle.patch) moves startup, callback detachment and release onto the loop. Both original media demos have also reported the `g_source_destroy` reference-count assertion at startup. In a temporary directory, `--compare-native-full` also builds [corrected media demos](./imquic-134ccba-media-lifecycle.patch) that hold a connection reference while closing and start and release endpoints on the loop. The original checkout and binaries stay untouched. Both sets use the same library, cases, deadlines and assertions. Compare digests in `versions.txt` and `companion.txt`. A successful patched run establishes only that configuration’s result. Keep core files and environment variables out of public records.

A subscriber once logged `Connection closed` after `Bye!` during a four-worker WebTransport run. In the pinned source, [`imquic_deinit`](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/imquic.c#L65-L71) frees protocol state without joining the event loop. The two comparison media programs call the [loop shutdown function](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/src/loop.c#L149-L154) from the application thread after the final endpoint is released. The function is internal to this revision. The comparison still loads the unmodified library. A callback after the final log line fails the check.

## Library-only comparison

The [library patch](./imquic-134ccba-loop-lifecycle.patch) attaches sockets and starts QUIC on the owning [GLib context](https://docs.gtk.org/glib/method.MainContext.invoke.html). On shutdown it detaches the socket on that context, waits for dispatch to finish and joins the loop before the application frees protocol state. It also checks for shutdown before new connection, session-ready and namespace-accepted notifications. The original controller, publisher and subscriber executables are reused byte for byte.

The [original controller](https://github.com/meetecho/imquic/blob/134ccba28182456d3a2ee999b3b73733da76f2cb/examples/moq-interop-test.c#L94-L102) removes a connection from its own table before calling `imquic_shutdown_endpoint`. A library cannot protect that earlier removal. On Debian ARM64 a separate run of `subscribe-before-announce` printed a successful TAP result and then hit `moq-interop-test.c:602` even with the library change. The controller patch above retires its callback state on the owner thread before releasing it. Keep this distinction when diagnosing a failure.

Run `moon run --deny-warn scripts/imquic_control.mbtx -- --library-pair` for two full rounds with the library change, or `--compare-native-full` to include the original and the corrected examples as independent runs. Compare program and library hashes in `versions.txt`, `companion.txt` and `library.txt`. The release check requires every group to pass both rounds. A recognized stack trace does not waive any failure.
