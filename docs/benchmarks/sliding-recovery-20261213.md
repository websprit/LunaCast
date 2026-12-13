# SFU scheduling, adaptive FETCH and sliding parity · 2026-12-13

English | [简体中文](./sliding-recovery-20261213.zh-CN.md)

**All twelve 10-minute calls passed. The combined build shortened the single worst video gap from 997.6 to 772.5 ms, but median draw P99 increased from 359.4 to 360.7 ms.** Two of the three seeds had longer gaps. We keep both new meeting modes opt-in. The results do not meet a sustained 350 ms P99 target.

[Chrome calls](./sliding-chrome-20261213.csv) · [Direction counts](./sliding-directions-20261213.csv) · [One-to-three recovery](./sliding-fanout-20261213.csv) · [Native trials](./sliding-native-20261213.csv) · [Runbook](../media-recovery.md)

## 1. Locating the bottleneck

Local OrbStack Kubernetes on Linux arm64 served Chrome 159.0.8154.58 on the host. Two SFrame peers used WebTransport with synthetic 720p video at 24 fps, adaptive 360p start, server BBR, 20% loss in each direction, 60 ms RTT, 8 ms jitter and 2% reordering. Chrome controls the uplink. The server controls downlink scheduling. For each 75 s probe we traced media, groups and packets with `--key-recovery full --repair-ms 100`. A and B denote seeds 20261217 and 20261218. Four policies ran in order for A and reverse order for B. Calls within a series overlapped, staggered by 3.6 s. Results use the worse receiving direction per call. The same seed does not guarantee identical packet timing.

| Policy | Initial draw P99 A / B (ms) | Initial maximum gap A / B (ms) | Final draw P99 A / B (ms) | Final maximum gap A / B (ms) |
| --- | ---: | ---: | ---: | ---: |
| `off` | 372.5 / 352.1 | 580.5 / 796.5 | 354.6 / 361.4 | 433.3 / 483.4 |
| `priority` | 363.7 / 359.9 | 555.2 / 466.0 | 366.6 / 350.4 | 519.0 / 463.4 |
| `expire` | 357.0 / 365.1 | 459.4 / 801.1 | 353.7 / 351.3 | 429.1 / 476.5 |
| `both` | 364.7 / 365.6 | 541.0 / 484.6 | 355.6 / 349.0 | 630.3 / 408.7 |

Of 26,812 published frames on `7a88fae`, 26,810 had complete original paths and 26,005 drew. Of the 388 draws over 350 ms, 173 had already arrived by 350 ms and 19 were late repairs. The longest segment of the other 196 originals was the uplink in 145 cases (133 with repeated bytes), the downlink in 51 (all with repeats) and SFU processing in zero. The largest segment is a diagnostic signal. It cannot establish a single cause. An early arrival may still wait on a reference or a display deadline. Four expiry events occurred, with two originals still arriving.

| Trace series | Publish → SFU last input P99 ms | SFU last input → last output P99 ms | First output → first QUIC packet P99 ms | Last output → original P99 ms | Draws >350 ms / drawn | Uplink / SFU / downlink | Already arrived / late repair |
| --- | ---: | ---: | ---: | ---: | ---: | --- | --- |
| `route` | 331.7 | 19.0 | 1.0 | 252.4 | 388 / 26,005 | 145 / 0 / 51 | 173 / 19 |
| `ret` | 307.8 | 12.0 | 1.0 | 226.6 | 290 / 26,360 | 109 / 0 / 32 | 127 / 22 |
| `confirm` | 299.5 | 12.0 | 1.0 | 228.2 | 288 / 26,478 | 107 / 0 / 43 | 119 / 19 |

P99 here pools all complete timestamps for each segment across the eight calls, using nearest rank. Different segments can have different populations. The percentiles do not add. A packet construction time does not establish receipt. Before changing the fork, 1,264 / 328 / 70 non-keyframes with two / three / four downlink repeats had median first-to-last packet spans of 160 / 238 / 304 ms. That motivated targeting short retries and the repeated time penalty. The uplink also varied across series. Only the server used the modified BBR in Chrome calls. No policy consistently won on draw P99 and maximum gap. The default stays `off`.

The final series measured median spans of 154 / 223 / 289 ms for 1,329 / 339 / 77 such frames. Pooled publish-to-draw P99 was 359.8 ms before and 352.5 ms after, compared with 364.2 ms and 354.15 ms for the median of the eight worse-direction P99s. Only one final call finished below 350 ms in both directions. This is a before-and-after observation, with uplink and host timing as confounders.

## 2. Receiver and sender experiments

Two 65 s pilots per mode with the original fork (`modeA/B`, seeds 20261217/18, policy off) tested 100 ms fixed, 80 ms fixed, adaptive timing and adaptive timing plus sliding FEC, respectively. Draw P99 was 357.6/359.1, 354.9/358.2, 350.5/360.8 and 357.8/359.2 ms. All eight passed. The sliding pilots authenticated 164 reconstructions and drew 153 before original receipt. The counts include warmup. The pilots preceded the final replay and subscription checks.

### Fault injection

- The one-to-three Chrome calls held P5 for about 843 ms before upload and delayed the upstream reply by at least 60 ms. Each mode ran three times with priority on. All six calls recorded one publisher lookup, two joins and three replies. Across nine viewers per mode, median request time was 147.4 ms with fixed timing and 138.9 ms with adaptive timing. Median decode time was 220.4 and 209.1 ms. The worst decoder took 221.7 and 221.9 ms, respectively. This checks coalescing over a direct connection. The local image build overlapped these checks.
- `warm0–7` and `post0–7` cover the original and final fork respectively. All 16 passed. In the final set, both publisher and subscriber P5 holds triggered two successful repairs per call. The sliding preset recovered the held keyframes with one and two missing fragments. Runs 4–7 cover 5% loss, 10% loss, a 120 ms outage and a 384 kbit/s dip. They recovered 185 deltas and drew 176 before the originals. These checks overlapped validation jobs and are excluded from the timing comparison.

## 3. Transport changes and long calls

The fork [`f9c8184`](https://github.com/websprit/moonquic/commit/f9c81842af529d0b64027c311967de975190497e) uses a ten-sample guard to age stale BBR peaks only under sustained load and loss. It settles pacing credit before rate changes and schedules small retries by their own size when the next stream is known. STREAM retries under learned reordering retain the packet threshold and require a later ACK for time-based loss detection, without repeating the optional timing margin. See [BBR recovery and pacing](../quic-engines.md). The intermediate `ret` traces preceded the FIN and early-data replay fixes. The final `confirm` traces include those fixes.

### Three seeds, four modes per seed

The twelve calls overlapped, staggered by 4.8 s, with order rotated by one mode per seed. Native stress and compilation ran separately. Each call used a 600 s sample, the same loss profile as the packet traces, `--repair-ms 100`, policy `off`, quality and frame tracing. The last digit of each label identifies the seed. The matched percentage, live fps, video rate and PSNR use the lower of two directions. P99 and gaps use the higher. Each column is the median of three calls except for the single largest gap.

| Label | Server | Recovery | Matched % | Live fps | kbps | Draw P99 ms | Median max gap ms | Largest gap ms | PSNR dB |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `old` | `7a88fae` | `full` | 97.21 | 21.75 | 172.1 | 359.4 | 613.1 | 997.6 | 49.68 |
| `timed` | `7a88fae` | `adaptive` | 97.14 | 21.80 | 172.9 | 357.9 | 845.2 | 889.5 | 49.73 |
| `slide` | `7a88fae` | `sliding` | 97.04 | 21.57 | 170.2 | 359.9 | 740.8 | 942.3 | 49.37 |
| `next` | `f9c8184` | `sliding` | 96.98 | 21.58 | 170.4 | 360.7 | 745.8 | 772.5 | 49.44 |

| Seed | `old` P99 / gap ms | `timed` P99 / gap ms | `slide` P99 / gap ms | `next` P99 / gap ms |
| --- | ---: | ---: | ---: | ---: |
| 20261216 | 359.6 / 997.6 | 356.0 / 785.7 | 359.9 / 942.3 | 360.7 / 772.5 |
| 20261217 | 359.4 / 613.1 | 357.9 / 889.5 | 361.4 / 675.8 | 364.2 / 745.8 |
| 20261218 | 358.6 / 548.8 | 360.7 / 845.2 | 356.9 / 740.8 | 358.1 / 630.8 |

- **Adaptive timing.** The fixed control recovered 332 objects from 2,886 FETCH requests. Adaptive timing alone recovered 295 from 2,926, with 482 early and 1,893 deferred requests. Its median P99 improved by 1.5 ms but its median maximum gap increased by 232.1 ms. A faster targeted recovery did not translate into a consistent gain under random loss.
- **Sliding parity.** The combined group issued 2,602 FETCH requests, recovered 238 via FETCH and sent 4,372 sliding parity events, including 1,987 overlapping second windows. Of 2,492 authenticated sliding repairs, 2,363 decoded and 2,336 drew before the original. No sliding validation errors occurred. Peak per-sender sliding overhead was 7.9958% of admitted camera ciphertext. Keyframe parity and FETCH have separate budgets. Sliding counters include warmup, whereas request counts use the sampling window.
- **Remaining delay.** The [frame counts](./sliding-frames-20261213.csv) for `next` show 77,985 draws and 1,076 over 350 ms. Of those, 425 arrived within 350 ms. The worst gap in `next6` spanned ten publications in the affected direction, six received and one decoded before drawing resumed. In `next7`, none of the five frames published during the 745.8 ms gap arrived before it ended. These cases warrant separate investigation of publisher stalls and reference dependencies. Missing frames cannot contribute a draw latency, so check matching and gaps alongside P99.

## Reliable native delivery

[All 30 attempts](./sliding-native-20261213.csv) used MoonQUIC BBR clients and servers with SFrame. Each subscriber expected 500 × 25,000-byte objects at 50 fps (10 Mbps). This is a ten-second source with drain time. Ten subscribers used two receiver processes and three relay workers. One hundred used ten receiver processes and six workers. Chrome was idle. Values below are medians of individual runs except for maximum latency, frame counts and UDP errors. Throughput counts payload over elapsed time including drain. Write P99 starts at actual publication. Scheduled P99 includes publisher delay. The worst peer column uses each run’s highest per-subscriber scheduled P99.

| Subscribers | Loss | Pin | Received / expected | Mbps | Write P99 ms | Scheduled P99 ms | Worst peer ms | Max ms | ≥1 s | UDP receive buffer errors |
| ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 10 | 5% | `7a88fae` | 10,000 / 10,000 | 97.81 | 318 | 451 | 512 | 650 | 0 | 0 |
| 10 | 5% | `f9c8184` | 10,000 / 10,000 | 97.15 | 299 | 407 | 438 | 589 | 0 | 0 |
| 10 | 10% | `7a88fae` | 10,000 / 10,000 | 95.90 | 379.5 | 448.5 | 467.5 | 615 | 0 | 0 |
| 10 | 10% | `f9c8184` | 10,000 / 10,000 | 96.59 | 374 | 453 | 485 | 615 | 0 | 0 |
| 10 | 20% | `7a88fae` | 20,000 / 20,000 | 94.37 | 531.5 | 616 | 645.5 | 991 | 0 | 0 |
| 10 | 20% | `f9c8184` | 20,000 / 20,000 | 95.60 | 517.5 | 606 | 675.5 | 866 | 0 | 0 |
| 100 | 10% | `7a88fae` | 100,000 / 100,000 | 958.27 | 371.5 | 467 | 539.5 | 704 | 0 | 5 |
| 100 | 10% | `f9c8184` | 100,000 / 100,000 | 955.85 | 379 | 452 | 509 | 670 | 0 | 176 |

The 20% runs improved median aggregate P99 and throughput, while the worst peer’s median P99 increased by 30 ms. At 100 subscribers the scheduled P99 improved by 15 ms. One seed recorded 176 kernel receive buffer errors on the new build and five on the control. Both delivered all objects. These short trials do not establish sustained capacity.

- **Matched runs.** Use one attempt per seed and build. Controls end in `web`, final trials in `wm`. Run seeds 20261217 and 20261218 for every cell and add 20261219 and 20261220 for 20% loss. The extra controls for those seeds start with `rep`. The ten-subscriber controls ran before the final series. The 100-subscriber runs alternated build order.
- **One timeout.** An intermediate build (`mq2`, new fork with the previous 20 KiB stream watermark) timed out at 20% on seed 20261218. Logs show 4,995/5,000 receipts. All five viewers on one worker lacked group 35. The worker counted ten budget drops and five stale-group drops, with no UDP receive buffer errors. Missing benchmark fields stay blank in the CSV. That same build passed a repeat, so this is evidence of pressure, not proof of a unique cause. The repeat control and one other intermediate attempt each had one sample of at least a second.
- **Bounded change.** On high-throughput MoonQUIC BBR relays, the per-stream write watermark now fits a fragmented 25 KB object before the next ACK. The 128 KiB per-peer queue cap, deadlines and SFU watermark are unchanged. All eight final ten-subscriber cases and both 100-subscriber cases passed. The table compares the combined builds, including the native client wakeup and relay watermark.

## Reproduction

Start with the [media recovery runbook](../media-recovery.md). For the original control server, build LunaCast `c804421` with submodule `7a88fae`. Use the current browser code for all long calls, changing only the server image and the mode. Keep separate labels, logs and exit statuses. Chrome calls require both directions to output audio and video. Run the native command separately in a validation Pod. For 100 subscribers set `SUBS=100 NETEM_SHARDS=10 NETEM_RECEIVERS_PER_RELAY=2`.

```sh
media_trial confirmA1 loss20_rtt60_reord2 20261217 --camera-resolution adaptive-ramp \
  --sample-seconds 75 --measure-quality --repair-ms 100 --key-recovery full \
  --quic-media-policy priority --trace-quic --group-trace "$OUT/confirmA1.groups.csv" \
  --media-trace "$OUT/confirmA1.media.csv" --frame-trace "$OUT/confirmA1.csv"
python3 scripts/summarize_chrome_media.py --directions "$OUT"/*.media.csv
media_trial next7 loss20_rtt60_reord2 20261217 --camera-resolution adaptive-ramp \
  --sample-seconds 600 --measure-quality --repair-ms 100 --key-recovery sliding \
  --frame-trace "$OUT/next7.csv"
python3 scripts/summarize_chrome_trials.py --csv "$OUT/trials.csv" "$OUT"/*.log
```

```sh
SKIP_BUILD=1 NETEM_CC=bbr PROFILE=loss20_rtt60_reord2 NETEM_FRAMES=500 \
  SEED=20261218 SUBS=10 MBPS=10 SFRAME=1 NETEM_SHARDS=2 NETEM_SPLIT_RELAY=1 \
  REQUIRE_FULL_DELIVERY=1 OUT_JSON=/tmp/native.json ./scripts/bench_netem_matrix.sh
```
