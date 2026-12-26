# LunaCast performance and benchmarks

English | [简体中文](./performance.zh-CN.md)

Use the native matrix for per-subscriber delivery and the Chrome measurements for playout. The two workloads have different clients, payloads and success criteria. CI measures forwarding and memory separately.

<a id="quic-engines"></a>

## Kubernetes and Chrome results

| Workload | Result | Evidence |
| --- | --- | --- |
| Chrome camera uplink at 20% loss | Both directions passed playback and stayed below 350 ms draw P99 in 12/12 calls. Median draw P99 was 357.45 → 345.15 ms and PSNR was 49.78 → 49.37 dB. | [Stream recovery](./benchmarks/stream-open-20261214.md) |
| Chrome adaptive keyframes, 20% loss | All three five-minute pairs passed playback checks. Early recovery rose from 18.4% to 25.3% and median draw P99 rose from 357.6 to 359.9 ms. Five ten-minute pairs had synchronized publication stalls and one pass per group. | [Keyframe parity, retries and feedback](./benchmarks/adaptive-idr-20261213.md) |
| Chrome reference recovery, 20% loss, five pairs of ten-minute calls | All five maximum draw gaps shrank. The worst fell from 824.2 to 721.0 ms. Median draw P99 went from 357.3 to 358.4 ms and keyframe count rose 4.0%. | [Adaptive reference recovery](./benchmarks/adaptive-reference-20261213.md) |
| Chrome uplink, 20% loss, ten pairs of ten-minute calls | The longest publication gap fell from 800.6 to 141.6 ms. Gaps of at least 320 ms fell from six to zero. Median draw P99 moved from 359.0 to 359.5 ms. | [Uplink stalls](./benchmarks/uplink-20261213.md) |
| Chrome, 20% loss, ten paired ten-minute calls | Selective sliding parity and longer low-rate GOPs raised median match from 97.36% to 97.72%. Draw P99 increased from 356.85 to 357.55 ms. No candidate call kept both directions below 350 ms. | [P0 and P1 trials](./benchmarks/p99-recovery-20261213.md) |
| Chrome, 20% loss, four modes × three ten-minute calls | All 12 passed. From fixed selective FETCH to adaptive FETCH, sliding FEC and revised BBR together, median draw P99 changed from 359.4 to 360.7 ms. The single worst gap fell from 997.6 to 772.5 ms, but two of three seeds had longer gaps. | [Sliding recovery](./benchmarks/sliding-recovery-20261213.md) |
| MoonQUIC `f9c8184`, 10 and 100 subscribers | All 140,000 objects arrived on the final build. At 20% loss and ten subscribers, median scheduled P99 improved from 616 to 606 ms while the worst subscriber’s median P99 increased from 645.5 to 675.5 ms. | [Native comparison](./benchmarks/sliding-recovery-20261213.md) |
| Four engines, BBR, SFrame and 10 subscribers | At 5%, 10% and 20% loss, MoonQUIC delivered 15,000/15,000 frames per profile. Median write-to-receipt P99 was 306, 411 and 579 ms. | [Native matrix](./benchmarks/media-quic-20261213.md) |
| Full matrix and RTT sweep | All frames arrived in 144/144 full cells and 64/64 sweep cells. The full matrix still recorded 24,144 deliveries at least one second after scheduled publication. | [Native matrix](./benchmarks/media-quic-20261213.md) |
| MoonQUIC `7a7e132`, 20% loss, 10 subscribers | Median receive throughput was 93.78 Mbps. Five of 15,000 frames arrived at least one second after scheduled publication. | [Native matrix](./benchmarks/media-quic-20261213.md) |
| Chrome, 20% loss, five paired 10-minute calls | With original FETCH and full recovery, both groups passed 5/5. Median draw P99 changed from 359.7 to 357.1 ms and the longest video gap from 736.1 to 610.4 ms. Full recovery cost 1.50 dB of median PSNR. | [Keyframe recovery](./benchmarks/keyframe-recovery-20261213.md) |
| Earlier Chrome controls, 20% loss, ten 10-minute calls per group | Ordinary adaptive video passed 10/10 and on-demand repair passed 9/10. Median draw P99 was 359.6 and 359.3 ms, median match 96.87% and 97.21%, and longest gap 797.5 and 1054.3 ms respectively. | [Reference recovery](./benchmarks/reference-recovery-20261213.md) |
| Chrome, 20% loss, experimental four-frame XOR | In a separate paired test, XOR passed 10/10 with 347.25 ms median draw P99 and a 943.4 ms longest gap. Median PSNR fell by 3.95 dB compared with the paired FETCH group. | [Reference recovery](./benchmarks/reference-recovery-20261213.md) |
| 2026-12-12 · Clean path, 100 subscribers sharing a host with Chrome and builds | All frames arrived. One worker delivered every frame within a second in 7/10 runs, six workers in 10/10. | [Concurrent fan-out](./benchmarks/quic-tail-20261212.md) |

The 2026-12-13 comparisons ran on local OrbStack Kubernetes (Linux arm64). The four-engine native tests and earlier browser runs shared the host with other jobs. The keyframe and sliding recovery long calls ran separately from native stress tests. Random loss applied in both directions from setup with 60 ms RTT, 8 ms jitter and 2% reordering. See the [media recovery runbook](./media-recovery.md) for trial flags, failure handling and timing data. The separate concurrent fan-out test dates from 2026-12-12.

## Forwarding and memory checks (2026-12-13)

[CI run 49037961413](https://github.com/websprit/LunaCast/actions/runs/49037961413) tested LunaCast `0d64133`. Phase 4 timed one in-process run of 3,000 objects of 4 KiB each, fanned out to 100 subscribers. The relay and Sans-I/O memory tests used 1,000 peers each. Phase 5 measured 100 live QUIC subscriptions.

| Runner | Fan-out P50 / P99 (µs) | Relay KiB/peer | Sans-I/O KiB/connection | Idle / active RSS (KiB) | Live QUIC KiB/connection |
| --- | ---: | ---: | ---: | ---: | ---: |
| Ubuntu | 99.804 / 340.420 | 6.02 | 16.89 | 13,500 / 19,480 | 59.80 |
| macOS 15 | 68.208 / 210.666 | 5.97 | 16.26 | 5,280 / 11,136 | 58.56 |

Phase 5 divides the increase in server RSS by the subscriber count. The Linux endpoint probes EVP at startup, so the idle measurement includes the provider load. Both jobs passed the 64 KiB limit. A separate test used one supervisor and four workers. After one worker was killed, 6/8 subscribers stayed connected. Both jobs recorded 198 objects and 18 port migrations.

Local OrbStack Kubernetes repeated Phase 5 four times with the same fix, measuring 50.88, 50.24, 50.24 and 50.72 KiB per connection. One separate 10-second Chrome SFrame call at 20% loss (MoonQUIC BBR, seed `20261210`) passed the output checks. The longest canvas gap was 559.2 ms and the longest audio enqueue gap was 198.9 ms. This short check is independent of the 30-second trials.

## Sustained load and component benchmarks (2026-12-12)

[Native trials](./benchmarks/moonquic-reference-20261212.csv) covers eight L2 runs (`long`) and 75 MoonQUIC cases (`reference`) on the local Linux arm64 cluster. These use separate configurations from the four-engine BBR matrix.

### MoonQUIC multi-worker sustained load

The L2 setup uses one publishing worker, five downstream workers, 100 subscribers and 10 Mbps SFrame. Five receiver processes handle 5% loss. Ten handle 8% and 10% loss. Each trial requires full delivery in under one second from scheduled publication. This topology differs from the single-worker test and the browser call.

| Loss | Seed | Received / expected | RX Mbps | P99 ms | Scheduled max ms | ≥1 s | UDP errors |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% | 20261210 | 300,000 / 300,000 | 994.7 | 320 | 592 | 0 | 170 |
| 5% | 20261211 | 300,000 / 300,000 | 993.0 | 321 | 690 | 0 | 1,566 |
| 5% | 20261213 | 300,000 / 300,000 | 994.0 | 319 | 637 | 0 | 273 |
| 5% | 20261230 | 500,000 / 500,000 | 996.6 | 321 | 667 | 0 | 780 |
| 8% | 20261210 | 300,000 / 300,000 | 993.0 | 395 | 982 | 0 | 169 |
| 8% | 20261230 | 300,000 / 300,000 | 992.8 | 366 | 773 | 0 | 152 |
| 10% | 20261210 | 300,000 / 300,000 | 993.8 | 393 | 710 | 0 | 0 |
| 10% | 20261230 | 300,000 / 300,000 | 990.9 | 395 | 732 | 0 | 0 |

All eight trials met the gate. The 60-second runs sent 3,000 frames per receiver and the 100-second run sent 5,000. All 2,600,000 frames arrived. P99 starts at the write. The maximum includes publisher backlog. UDP errors span the Pod network namespace.

### Node cache budget

Each worker owns a `RelayEngine` with a default 64 MiB group cache. Four workers have a combined 256 MiB limit. Allow additional memory for network buffers, queues, indexes and the runtime. Use `--workers=4 --node-cache-mib=64` for a 64 MiB node budget and 16 MiB per worker. `LUNACAST_NODE_CACHE_MIB` accepts 0 through 1048576. Zero keeps the per-worker default. The supervisor passes the node budget to each worker, which computes its share in bytes. The lowest worker slots each receive one remainder byte.

Check `lunacast_cache_bytes_used` and `lunacast_cache_cap_bytes` by `worker_slot` on one node admin endpoint. Once all worker samples arrive, sum each slot once. The 54,000-frame synthetic workload measures cache reclamation. Use a separate wall-clock soak to measure sustained operation.

### Memory per live subscriber

Run `./scripts/bench_phase5_cluster.sh` with the default 100 subscribers. The script measures the server's idle RSS after readiness and its active RSS after a publisher delivers an object to all subscribers. It divides the difference by 100, including the publisher and shared costs in the numerator. CI requires every delivery and a result below 64 KiB per subscriber. The measurement varies with the workload and the operating system.

The workload must be alive when `RSS_CLIENTS_READY` appears and through the active sample. An absent marker, early exit, negative delta or partial delivery fails the check. The fault run has separate thresholds. It waits for group 10, checks the role and slot of the target process, verifies that SIGKILL succeeded and confirms exit before resuming delivery. It requires 6 of 8 subscribers, 180 objects and 18 port migrations at minimum.

Subscription-only connections defer the receive alias table until a low publisher alias is accepted. The protocol session allocates its inbound media table on the first live stream, its discard history on the first discard and its request ID bitmap on the first gap. A two-way conference can use all four structures.

### Other project benchmarks

The 75 MoonQUIC reference cases include the default quick matrix (12), full matrix (36), sweep (16) and eleven individual tests. The three matrices delivered every frame. Six single-subscriber BBR trials at 5% loss delivered 3,000/3,000 frames with no scheduled delay reaching one second. The 500 ms object delivery timeout case received 59/100 frames. That deadline does not bound end-to-end delay.

| Benchmark | Measurement |
| --- | --- |
| Encrypted UDP loopback | 32 MiB × 3, median 411.40 Mbps, range 342.56–492.88 Mbps |
| In-process relay | 4 KiB payloads, 3,000 rounds × 3, P99 medians for 100 / 500 / 1,000 subscribers were 205 / 1,720 / 3,998 µs |
| Cache churn | 54,000 synthetic frames, peak 66,947,136 bytes below 64 MiB, zero bytes after the separate 3-second teardown test |
| SFU tick | 6 / 16 / 32 / 64 participants, means 28.57 / 206.00 / 900.37 / 3,850 µs |
| SFrame | 100 frames of 80 / 1,200 / 25,000 bytes took 0.205 / 1.12 / 20.46 ms in release mode |
| Worker scaling | Cross-Pod runs delivered 320/320 frames with 1, 2, 4 (eBPF) and 8 workers and after each multi-worker replacement. |
| Rate control | 5,120 bytes took 0.052 s uncapped and 1.343 s at 4,000 bps with a 4 KiB burst. The delay check passed. The limited run reported out-of-order output |
| Wasm-GC SDK | 282,402 bytes |

## Reading the network measurements

By default, `scripts/bench_netem_matrix.sh` starts a fresh single-worker relay for each cell and a separate UDP proxy for impaired cells. Up to eight subscriptions connect concurrently. Media starts only after the publisher and every subscriber receive confirmation. The publisher sends one independent keyframe every 20 ms, with 5,000 or 25,000 payload bytes at 2 or 10 Mbps, excluding protocol and SFrame overhead. The default is 20 frames with up to 8 seconds for trailing deliveries.

In SFrame benchmarks, the publisher derives its key from the passphrase. Subscribers reuse the precomputed initial key of the public test room. Each receiver authenticates each frame and maintains its own replay window. This reduces setup time before publishing and leaves production SDK key derivation unchanged.

Use `NETEM_FRAMES` (1–5,000) for longer tests. `NETEM_CC` selects the native client controller, with NewReno as the default. The server inherits an explicitly supplied `NETEM_CC` unless `NETEM_SERVER_CC` overrides it. With neither set, the server uses the engine default. The JSON field `quic_cc` records the publisher controller. The Chrome option `--quic-cc` applies only to the server.

With `NETEM_SHARDS=5`, one publisher process and five receiver processes share the same host clock at millisecond resolution. Each receiver process handles 20 of 100 subscriptions. With `NETEM_SPLIT_RELAY=1`, one ingress worker feeds five subscriber workers over L2. Each worker uses a separate impairment proxy seeded with `SEED + slot`. Nearby base seeds reuse some proxy seeds. Each cold run starts measurement once all subscriptions are confirmed. It includes the first frame and recovery, and excludes handshakes from `elapsed_ms`.

Sharded runs require complete delivery and disallow expiry drops. Receivers timestamp each frame after authentication and payload validation. JSON includes the slowest subscriber P99, 100-frame windows and a count of samples taking at least 1,000 ms from scheduled publication to receipt. Set `REQUIRE_SUBSECOND=1` to fail on any such sample, or `FANOUT_REQUIRE_SUBSECOND=1` in the local K8s verification script. Choose a fresh `NETEM_REPORT_DIR` to retain per-frame CSV files and relay metrics.

The default `NETEM_WINDOW=auto` selects `span` for NewReno and `bytes` for BBR. Force `span` to limit the stream sequence span adaptively, `bytes` to check active streams, unacknowledged bytes and bytes waiting for first transmission, or 1 to 24 for a fixed span. `NETEM_DELIVERY_MS=0` requests no additional deadline. Values from 1 to 60,000 let the relay discard expired objects. This bounds time queued at the relay and provides no end-to-end latency guarantee.

`publish_ms` includes pacing and waiting, `blocked_ms` counts only time waiting for stream admission and `offered_mbps` measures payload writes at the publisher. Both latency measures end at receipt. `e2e_p99_ms` starts at actual submission to the client. `scheduled_p99_ms` starts at the planned frame time at 50 fps and includes publisher backlog. Both cover only delivered objects, so check delivery alongside latency. `transport` samples the window, bytes in flight, pacing and RTT once per admission. `pto_events` counts probe timeouts. It cannot determine retransmission counts.

The publisher tracks queued and unacknowledged data separately, informed by [MsQuic's send buffer design](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/send_buffer.c). `pending_before_write_max` includes acknowledged holes in the stream sequence. `active_before_write_max` counts streams with unacknowledged data only. `pending_bytes_before_write_max` includes sent and unsent stream data, while `queued_bytes_before_write_max` counts only bytes awaiting first transmission. Both include MOQT headers. `byte_limit_mean` and `queue_limit_mean` are mean pre-write thresholds, so avoid comparing them directly with peaks. MoonQUIC enforces congestion control and pacing on transmission.

Each cell samples `/metrics` once at the end. `objects_in` and `objects_fanned_out` count ingress and first-piece admissions to subscriber pacers. Only complete objects at the receiver count toward delivery. `pacer_drops_by_reason` separates `budget`, `ttl` and `stale_group` and may count several chunks of a single frame. `metrics_status` is `ok`, `partial` or `unavailable`, with `null` for missing values. Set `REQUIRE_FULL_DELIVERY=1` for a nonzero exit if any cell falls short of full delivery. The requested JSON report is still written.

## Tuning and interpreting capacity

- **Relay workers.** Compare one worker with L2 forwarding under the expected concurrent load. Include the CPU time and RSS of every worker. The [architecture guide](./architecture.md) describes CID routing, pure and eBPF dispatch, and queue limits.
- **Host scheduling.** Check CPU throttling, UDP receive errors and pacer drops alongside the slowest subscriber. Validate CPU requests, quotas, host networking and [UDP buffers](../deploy/systemd/99-lunacast-udp.conf) on the target host.
- **SFU.** The scheduling benchmark measures demand collection, allocation and switching decisions in all-to-all rooms with one camera per participant. Use `lunacast_sfu_tick_duration_ms` and `lunacast_sfu_tick_overruns_total` to check the 100 ms budget.
- **Browser output.** Compare matched frame rate and maximum canvas gaps alongside P99. A decoded reference frame can restore the picture without a draw. Audio timing ends when PCM enters the playback queue. Device playback latency remains unmeasured.

<a id="local-k8s"></a>

## Local Kubernetes verification

Run `./scripts/verify_local_k8s.sh` with OrbStack Kubernetes, Docker, kubectl, Helm, the Prometheus Operator CRDs, MoonBit, Python 3, OpenSSL and Google Chrome installed. Set `IMQUIC_EXAMPLES_DIR` to the built imquic examples directory to include independent clients. The script pins the Docker and Kubernetes contexts to `orbstack`, builds the `validation` target, writes logs and JSON to `RESULTS_DIR` (a temporary directory by default) and deletes its test namespace on exit.

- Tests inside a Linux Pod cover both compilation targets, the SDKs, CLI, recorder, RTMP, simulated failures and benchmarks. Separate Pods exercise Redis, etcd, gossip, mTLS forwarding and worker restarts. A fresh subscription after a restart checks recovery. The eBPF test uses UID 0 with `BPF` and `NET_ADMIN` capabilities and disables fallback.
- Both Helm workload kinds receive server-side dry runs. For live tests, the fixture removes host networking and host ports and probes loopback inside each container. Promtool checks both rule sets and evaluates synthetic series.
- Chrome runs headless on the Mac against a Pod. The six participants are six pages using synthetic media. The test checks decoded audio and video, Simulcast publication, screen sharing, SFrame, key rotation, native WSS, WebTransport, TLS reload and draining.
- To repeat the short Chrome check with a local validation image, run this on the host. Set `NS` to an existing test namespace and `IMG` to the local validation image tag.

```sh
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
  --quic-engine moonquic --quic-cc bbr --profile loss20_rtt60_reord2 \
  --netem-seed 20261210 --sample-seconds 10 --require-output
```

Use `--sample-seconds 600` for a ten-minute call. Add `--frame-trace frames.csv` to match the two tabs by video timestamp. Choose a new file. Times are milliseconds from sample start with a one-second tail. Each publish call gets a row, with missing stages left blank. `queued` and `in_flight` precede admission. `admitted` records SDK acceptance. `written_ms` and `closed_ms` measure local WebTransport completions and cannot establish remote receipt. Once both tabs finish sampling, the CSV survives a failed playback check.

Add `--group-trace groups.csv` to record keyframe feedback across the receiving tab, local SFU Pod and publishing tab. Use a second new file if also tracing frames. Run `python3 scripts/summarize_chrome_groups.py groups.csv` for per-stage timings. The trace includes setup and teardown events. Negative times precede the sample. Cross-machine measurements require synchronized clocks. A local `request_ok` indicates browser processing only.

Add `--trace-quic` alongside `--group-trace` for a breakdown of Chrome’s first send, repeated sends and detected packet losses. The benchmark parses the temporary Chrome NetLog locally and deletes it with the test directory. The group CSV contains only relative times, fixed sender labels, event types and numeric values. Each QUIC event tracks the last byte of a request. The [control stream study](./benchmarks/chrome-control-20261213.md) describes the clock precision and matching rules.

<a id="reproduce-benchmarks"></a>

## Reproducing individual benchmarks

Run from the repository root with fresh output paths. Use the [four-engine commands](./benchmarks/media-quic-20261213.md) for the full BBR comparison. The commands below also cover the default controller and the L2 tests. Run browser examples on the host.

```bash
# 1. Single-core encrypted UDP loopback throughput
./scripts/bench_phase2_udp.sh

# 2. Relay 1-to-100 fan-out latency, cache churn and memory
./scripts/bench_phase4_relay.sh

# 3. Multi-worker cluster cascade & migration benchmark
./scripts/bench_phase5_cluster.sh

# 4. Headless Chrome WebTransport + WSS meeting E2E
./examples/04_browser_meeting_demo.sh --e2e

# 5. Measure Wasm-GC SDK binary size
./scripts/build_web_wasm.sh

# 6. Quick smoke, full 36-cell matrix and 16-cell loss and RTT sweep
QUICK=1 ./scripts/bench_netem_matrix.sh
OUT_JSON=netem.json ./scripts/bench_netem_matrix.sh
SWEEP=1 OUT_JSON=sweep.json ./scripts/bench_netem_matrix.sh
PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=cell.json ./scripts/bench_netem_matrix.sh
NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=long.json ./scripts/bench_netem_matrix.sh
NETEM_CC=bbr NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr.json ./scripts/bench_netem_matrix.sh
for seed in 20261209 20261210 20261211 20261212 20261213 20261214; do
  SEED="$seed" NETEM_CC=bbr NETEM_FRAMES=500 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON="bbr-$seed.json" ./scripts/bench_netem_matrix.sh
done
NETEM_CC=bbr NETEM_FRAMES=1000 SEED=20261211 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr-long.json ./scripts/bench_netem_matrix.sh
NETEM_CC=bbr NETEM_FRAMES=20 SEED=20261209 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr-fanout.json ./scripts/bench_netem_matrix.sh
for seed in 20261210 20261211 20261213; do
  SEED="$seed" NETEM_CC=bbr NETEM_FRAMES=3000 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=1 \
    NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 REQUIRE_SUBSECOND=1 NETEM_REPORT_DIR="long-$seed" \
    OUT_JSON="long-$seed.json" ./scripts/bench_netem_matrix.sh
done
NETEM_CC=bbr NETEM_FRAMES=5000 SEED=20261230 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 REQUIRE_SUBSECOND=1 NETEM_REPORT_DIR=long-20261230 OUT_JSON=long-20261230.json ./scripts/bench_netem_matrix.sh
for loss in 8 10; do
  for seed in 20261210 20261230; do
    label="bbr-sframe-loss$loss-$seed"
    SEED="$seed" NETEM_CC=bbr PROFILE="loss${loss}_rtt60_reord2" NETEM_FRAMES=3000 SUBS=100 MBPS=10 SFRAME=1 \
      NETEM_SHARDS=10 NETEM_SPLIT_RELAY=1 NETEM_RECEIVERS_PER_RELAY=2 REQUIRE_SUBSECOND=1 \
      NETEM_REPORT_DIR="$label" OUT_JSON="$label.json" ./scripts/bench_netem_matrix.sh
  done
done
NETEM_WINDOW=24 NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=fixed.json ./scripts/bench_netem_matrix.sh
NETEM_DELIVERY_MS=500 NETEM_FRAMES=100 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=live.json ./scripts/bench_netem_matrix.sh

# 7. In-process fan-out, SFU scheduling and multi-process delivery
moon build --release --target native bench/phase4_relay_bench
for trial in 1 2 3; do
  for n in 100 500 1000; do
    _build/native/release/build/websprit/lunacast/bench/phase4_relay_bench/phase4_relay_bench.exe latency "$n"
  done
done
moon bench --target native server/sfu_schedule_wbtest.mbt
./scripts/bench_worker_scale.sh
moon bench --release --target native sframe

# 8. Requires redis-server on PATH. Optionally set LUNACAST_REDIS_SOAK to 30m, 1h, 6h or 24h
LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
```
