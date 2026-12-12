# Single-worker fan-out and recovery under loss (2026-12-12)

[简体中文](./quic-fanout-20261212.zh-CN.md) · [Native CSV](./quic-fanout-20261212.csv) · [Chrome CSV](./quic-fanout-chrome-20261212.csv) · [Baseline](./quic-loss-20261212.md) · [Implementation and build](../quic-engines.md)

**One worker met the throughput target.** Median MoonQUIC receive throughput rose from 387.6 to 994.8 Mbps with 100 subscribers on a clean path. At 10% and 20% loss, native setup succeeded in 24/24 main trials, up from 18/24. Chrome still had occasional gaps above one second at 20% loss.

## Throughput and sustained load with 100 subscribers

Local OrbStack Kubernetes on ARM64 Linux with 16 logical CPUs. One relay worker served 100 independent QUIC connections across five receiver processes. Each received 10 Mbps at 50 fps with 25,000 payload bytes per frame over reliable streams with SFrame. Seeds were 20261209–20261211. Receive throughput includes drain time. P99, throughput and process CPU are medians of three trials. The last column sums frames taking at least a second from scheduled publication.

| Engine or configuration | Frames per receiver | Full runs | RX Mbps | P99 ms | CPU ms | ≥1 s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC baseline | 125 | 3/3 | 387.6 | 4580 | 6470 | 35545 |
| MoonQUIC without EVP | 125 | 3/3 | 479.6 | 3343 | 5180 | 34024 |
| MoonQUIC | 125 | 3/3 | 994.8 | 81 | 1900 | 0 |
| MsQuic | 125 | 3/3 | 993.3 | 50 | 1190 | 0 |
| quiche | 125 | 3/3 | 994.4 | 35 | 1040 | 0 |
| picoquic | 125 | 3/3 | 990.9 | 45 | 1220 | 0 |
| MoonQUIC | 500 | 3/3 | 993.0 | 102 | 7160 | 108 |

The Linux server reuses separate OpenSSL 3 packet contexts and batches up to 16 UDP sends. Disabling EVP retains the UDP and scheduler changes. The first build reached 994.8 and 525.4 Mbps with EVP enabled and disabled respectively. The table uses the repeat after hardening error handling. Separate Pods shared the host and suites overlapped. Scheduling varied across runs. The 1 Gbps offered load limits peak comparisons.

The first 60-second run with 3,000 frames per subscriber timed out under overlapping load. It recorded 26 UDP buffer errors and queue drops. Delivery was unknown. A sampled diagnostic run delivered 300,000 frames. After the other native suites ended, three repeats including the original seed delivered 900,000/900,000 frames at a median 999.8 Mbps with a maximum 162 ms from scheduled send. These repeats do not establish a single cause for the initial timeout.

## Native comparison under loss

Three trials per engine and loss rate, with 500 frames per receiver and ten receivers per trial. The two-way proxy applies loss, 60 ms RTT, 8 ms jitter and 2% reordering from handshake onward. Only the server engine changes. Each uses its BBR implementation, with MoonQUIC BBR clients. Receivers wait up to eight extra seconds. Delivery counts verified frames. P99 measures actual write to receipt for delivered frames. The CSV retains failures, missing frames and verification rejections.

| Engine | Loss | Full / started / runs | Received / expected | Delivery | RX Mbps | P99 ms | Worst subscriber P99 ms | ≥1 s | Verification rejects |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 5% | 3/3/3 | 15000/15000 | 100.00% | 97.3 | 307 | 347 | 0 | 0 |
| MsQuic | 5% | 2/3/3 | 14998/15000 | 99.99% | 91.5 | 1617 | 2273 | 1840 | 2 |
| quiche | 5% | 3/3/3 | 15000/15000 | 100.00% | 96.5 | 803 | 1144 | 67 | 0 |
| picoquic | 5% | 3/3/3 | 15000/15000 | 100.00% | 97.2 | 339 | 591 | 0 | 0 |
| MoonQUIC | 10% | 3/3/3 | 15000/15000 | 100.00% | 96.7 | 388 | 441 | 0 | 0 |
| MsQuic | 10% | 0/3/3 | 14471/15000 | 96.47% | 53.7 | 4117 | 4698 | 12565 | 362 |
| quiche | 10% | 1/3/3 | 14869/15000 | 99.13% | 55.4 | 6812 | 8786 | 10066 | 0 |
| picoquic | 10% | 3/3/3 | 15000/15000 | 100.00% | 96.6 | 477 | 1064 | 13 | 0 |
| MoonQUIC | 20% | 3/3/3 | 15000/15000 | 100.00% | 94.7 | 545 | 583 | 0 | 0 |
| MsQuic | 20% | 0/3/3 | 12636/15000 | 84.24% | 47.3 | 8038 | 8830 | 12533 | 437 |
| quiche | 20% | 0/3/3 | 4649/15000 | 30.99% | 17.1 | 14993 | 15693 | 3502 | 0 |
| picoquic | 20% | 0/3/3 | 3671/15000 | 24.47% | 12.6 | 11234 | 12245 | 2573 | 0 |

All 36 trials completed publication and subscription setup. Of these, 21 delivered every frame. At 10% and 20% loss there were 16 Initial restarts before handshake keys and one full subscriber reconnect. Restarts require a stalled early handshake with a mirrored original connection ID and are capped at three per connection. A pending control exchange can trigger up to two QUIC PINGs without replaying MOQT requests. The default setup wait changed from 80 to 200 steps with a 1.6-second monotonic bound. The benchmark kept its explicit step budgets and publication and subscription deadlines.

At 20% loss three more seeds, 20261212–20261214, brought setup success to 23/24 across the two groups, up from 18/24. One MsQuic trial lacked a subscription acknowledgement. MoonQUIC delivered all 30,000 frames across six trials with none reaching one second. Four separate 20% tests after error handling changes delivered 19,998/20,000 frames. One trial missed two frames. The verified and repeat groups report these independently.

## Chrome two-way playback

Google Chrome 159 used WebTransport and SFrame. Sampling ran for ten seconds after both peers started decoding, with a one-second tail. Each side needed an average of at least 25 audio enqueues and ten canvas draws per second over the sample, with every output gap below one second. Enqueues cannot verify speaker output. For each trial we used the higher directional P99, lower draw match rate and lower published video bitrate, then took medians across trials. Maximum gaps span both directions and all trials.

| Engine | Loss | Passed / runs | Video kbps | Audio P99 ms | Draw P99 ms | Draw match | Max draw gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 5% | 3/3 | 614.4 | 155.3 | 289.2 | 89.50% | 563.7 |
| MsQuic | 5% | 3/3 | 669.6 | 156.3 | 321.6 | 91.60% | 617.0 |
| quiche | 5% | 3/3 | 596.1 | 155.4 | 314.8 | 91.18% | 545.4 |
| picoquic | 5% | 3/3 | 587.0 | 169.8 | 320.1 | 92.02% | 599.6 |
| MoonQUIC | 10% | 3/3 | 313.0 | 179.5 | 342.8 | 86.97% | 537.3 |
| MsQuic | 10% | 3/3 | 350.7 | 171.9 | 360.1 | 86.55% | 493.7 |
| quiche | 10% | 3/3 | 348.1 | 181.0 | 394.6 | 81.59% | 724.8 |
| picoquic | 10% | 3/3 | 478.1 | 181.3 | 367.3 | 87.39% | 616.1 |
| MoonQUIC | 20% | 2/3 | 259.5 | 241.7 | 676.4 | 70.62% | 1152.3 |
| MsQuic | 20% | 3/3 | 283.1 | 222.3 | 508.8 | 67.51% | 637.3 |
| quiche | 20% | 2/3 | 287.6 | 227.5 | 571.4 | 52.10% | 1046.4 |
| picoquic | 20% | 2/3 | 282.8 | 252.7 | 534.6 | 71.88% | 1035.5 |

At 20% loss all engines combined improved from 0/12 to 9/12. MoonQUIC draw matching rose from 9.66% to 70.62%, and draw P99 fell from 4,102.1 to 676.4 ms. One baseline trial never started sampling. P99 covers matched frames only. At 5% loss MoonQUIC draw matching fell from 96.22% to 89.50%. The camera reduces bitrate and skips encoding under severe pressure. Perceptual quality was not measured.

The sender adapts bitrate to outstanding WebTransport streams, reserves room for audio and requests a keyframe after a pause over 320 ms. The receiver checks age again after decryption and reordering. Frames beyond the display budget may repair decoding within the 480 ms reference budget. Timing uses the local SDK schedule, which cannot identify every keyframe already stale in transit.

A separate 30-second call at 20% loss with seed 20261212 had a 2,038.3 ms video gap. On the later build 3/3 short repeats passed. The 30-second repeat had a maximum 1,660.3 ms gap. The table retains the original three trials. The CSV separates longer calls and repeats.

When WebTransport is required with a certificate pin, an early network failure permits one retry within the original deadline. Certificate verification still applies and MOQT SETUP has yet to be sent. All three 30-second calls after this change reached media. The strict output check passed in 0/3. The longest gap between video draws was 4,969.2 ms and between audio enqueues was 3,630.2 ms. All five 30-second calls missed the threshold.

In the worst trial (seed 20261210, sender1), the longest gap in decoder output was 4,970.2 ms, close to the draw gap. That direction received 53 keyframes and decoded 49. Matched draw P99 alone (586 ms) misses the stall. The aggregates cannot isolate how much delay came from sender backlog, network recovery or waiting for reference frames.

A separate copy lowered the camera bitrate floor from 1/8 to 1/16 of the target. Only one of three 30-second calls at 20% loss passed, with a maximum draw gap of 2,857.1 ms across the trials. We retained the original floor and excluded these experiments from the main results.

## Full suites and reproduction

| Suite | Workload | MoonQUIC | MsQuic | quiche | picoquic |
| --- | ---: | ---: | ---: | ---: | ---: |
| full | 1/10/100 subscribers × 2/10 Mbps × 0/1/5% × SFrame on/off | 36/36 | 35/36 | 36/36 | 36/36 |
| sweep | 0/1/3/5% × 10/50/100/200 ms RTT | 16/16 | 16/16 | 16/16 | 16/16 |
| classic | Default CC and BBR, 125 frames | 15/18 | 15/18 | 15/18 | 15/18 |
| single | One subscriber at 5/10/20%, 500 frames | 3/3 | 2/3 | 2/3 | 2/3 |

The native CSV contains 378 records. The main, confirm, single, full, sweep, classic, firstscale and firstsoftware suites used the first server build. The scale, software, sustained, prof60, verified and repeat suites used the later build, which distinguishes EVP execution errors from authentication rejections. The benchmark client binary was identical. Sharded runs leave unreported restart counts blank.

Counts show full deliveries over attempts. The full matrix delivered all frames in 143/144 cells. One MsQuic cell received 1,977/2,000 frames. All 64 sweep cells completed. Rebuild the server and benchmarks using the [baseline reproduction steps](./quic-loss-20261212.md#reproduction). The following commands cover fan-out and Chrome.

```sh
NETEM_ENGINE=moonquic NETEM_SERVER_CC=bbr NETEM_CC=bbr PROFILE=clean SUBS=100 \
  MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_FRAMES=125 SEED=20261209 \
  REQUIRE_FULL_DELIVERY=1 OUT_JSON=/tmp/fanout.json ./scripts/bench_netem_matrix.sh

python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE \
  --image lunacast:validation-all --quic-engine moonquic --quic-cc bbr \
  --profile loss20_rtt60_reord2 --netem-seed 20261209 --sample-seconds 10 --require-output
```
