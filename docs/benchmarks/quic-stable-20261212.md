# Chrome handshake and video recovery under 20% loss (2026-12-12)

[简体中文](./quic-stable-20261212.zh-CN.md) · [Chrome calls](./quic-stable-chrome-20261212.csv) · [Opening attempts](./quic-stable-handshakes-20261212.csv) · [Native runs](./quic-stable-native-20261212.csv) · [Previous build](./quic-continuity-20261212.md)

**At 20% loss the median weaker-direction draw match rose from 79.52% to 95.61% in 30-second calls.** All 15 calls passed the audio and video output gates. The lowest of 30 directions matched 93.48%. Every decoded frame was 1280×720. Live draws rose from 18.51 to 21.06 fps while publication fell from 23.38 to 22.03 fps. Draw P99 increased from 488.4 to 531.7 ms.

## WebTransport openings

Each batch launched four independent pinned WebTransport connections through the impaired UDP proxy. The timer starts after certificate lookup and ends at transport readiness, before MOQT SETUP. The direct test uses one browser constructor. The SDK uses one eight-second budget including retries. Latencies cover successful connections only, with the median and nearest-rank P95 and P99 in milliseconds.

| Probe | MoonQUIC | First try | Eventually ready | Median | P95 | P99 | Max |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Direct | `fa5c895` | 125/128 | 125/128 | 682 | 2240 | 2548 | 3307 |
| Direct | `219a78b` | 127/128 | 127/128 | 586 | 1922 | 2790 | 4882 |
| SDK | `fa5c895` | 254/256 | 254/256 | 886 | 2558 | 4912 | 5569 |
| SDK | `219a78b` | 256/256 | 256/256 | 552.5 | 1969 | 3230 | 3674 |
| SDK after calls | `219a78b` | 126/128 | 128/128 | 618.5 | 2792 | 4325 | 5028 |

The standalone probes used seeds 20261210–11 for direct and 20261210–13 for SDK, with 16 batches per seed. The direct test still had a timeout and its P99 increased. The two earlier SDK failures took 8002 and 8003 ms. The separate post-call test followed the 60-second development calls with seeds 20261212 and 20261215. Two sessions took a second attempt, finishing in 4325 and 5028 ms. The CSV also retains a preliminary RTT-only server variant (126/128). These small samples do not establish a guaranteed success rate.

MoonQUIC records CRYPTO send times and processes the ACK accompanying Finished before retiring the flight. Only an authenticated Handshake ACK on a validated connection can initialize an unsampled application RTT. A fresh packet repeating an accepted ClientHello range can carry a single ServerHello retransmission on the owed ACK, subject to path, packet size and amplification limits. The browser reserves the final 3.2 seconds for a second opening if a forced, pinned WebTransport connection stalls for 4.8 seconds. It closes the first connection and reuses the pin before any MOQT write. Automatic WSS fallback keeps its existing budget.

## Encrypted video calls

Local OrbStack Kubernetes on Linux ARM64 ran a single MoonQUIC BBR worker per Pod. Chrome 159.0.8154.58 sent bidirectional SFrame media using a test camera and microphone. The UDP proxy applied the listed loss, 60 ms RTT, 8 ms jitter and 2% reordering in both directions from handshake onward. Independent Pods shared the host. Packet timing changes the realized losses even with identical seeds.

| Loss | Seconds | Strict pass | Output pass | Draw match | Live fps | Video kbps | Draw P99 ms | Max draw gap ms | Max audio gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% | 10 | 3/3 | 3/3 | 97.90% | 22.87 | 640.8 | 404.7 | 393.5 | 140.3 |
| 5% | 30 | 1/1 | 1/1 | 98.88% | 23.53 | 459.1 | 346.3 | 358.8 | 140.1 |
| 10% | 30 | 1/1 | 1/1 | 98.59% | 23.33 | 288.5 | 392.2 | 400.3 | 168.4 |
| 20% | 30 | 14/15 | 15/15 | 95.61% | 21.06 | 251.6 | 531.7 | 825.3 | 272.1 |
| 20% | 60 | 2/2 | 2/2 | 98.40% | 21.96 | 252.2 | 529.2 | 571.6 | 258.2 |

The draw match rate divides unique timestamp-matched canvas draws by published frames, with one second to match in-flight frames. Live fps excludes that tail. Each call contributes the lower directional rate, fps and video payload bitrate, and the higher matched draw P99. The table reports medians over sampled calls and worst gaps across all directions including window boundaries. Both live and matched counts must reach 10 video draws and 25 audio queue admissions per second on average. Every gap must be shorter than one second. Audio queue admission does not measure speaker output.

Of 30 participants, 29 opened on their first try and all joined. Strict single-opening passes improved from 13/15 to 14/15. In repeat20 seed 20261210, sender2 saw a rejection after 4463.4 ms. The second opening took 642.2 ms, with 5153.8 ms total join time and zero authentication errors. The original log field `correct_path` checks for exactly one opening to the expected endpoint, so a retry also returns false. Subsequent logs separate `single_expected_open` from `unexpected_endpoint`. This call counts as a strict failure and both directions remain in the statistics. The longest video gap fell from 870.6 to 825.3 ms and the longest audio queue gap from 386.4 to 272.1 ms.

An earlier candidate with an 18-frame refresh interval reached 94.74% but produced two one-second stalls in 15 calls and one more in two 60-second calls. The final sender uses a 12-frame interval, up to 16 at a quarter bitrate or less, with a refresh on the first submitted frame after 625 ms. At that low rate with at least 13 of 32 slots occupied, it skips raw captures less than 60 ms apart. Explicit refresh requests bypass this spacing while the hard queue pause still applies.

The receiver can hold up to 16 authenticated, scheduled frames within 512 KiB. It adds remaining playout headroom to the 320 ms repair window, capped at 460 ms. IDR arrival cannot restart that timer. A decoder can accept the missing reference plus 16 successors. The WebTransport and automatic meeting modes increase the clock margin from 120 to 260 ms. Forced WSS stays at 60 ms. Available frames still draw immediately. References over 120 ms late against the schedule remain hidden and expire after 480 ms. More frames can qualify for display at the cost of higher measured latency. At 5% loss the 10-second draw match fell from 98.33% to 97.90% and draw P99 rose from 332.8 to 404.7 ms. Subjective image quality was not measured.

## Native regression and reproduction

Three 20% loss trials with 10 subscribers delivered 15,000/15,000 encrypted frames, with median goodput 95.5 Mbps, median write-to-receipt P99 574.0 ms and maximum scheduled latency 945.6 ms. One subscriber retried setup. In three clean 100-subscriber trials all 37,500 frames arrived, but one trial overlapping Chrome workloads recorded 12,300 frames at or above one second, a 2567 ms maximum and 616.7 Mbps. Five additional runs with Chrome tests stopped and the benchmark binary rebuilt passed the strict subsecond gate for 62,500/62,500 frames, with 995.2 Mbps median and 103 ms maximum. The cause of the outlier remains unresolved.

Use the [local build procedure](./quic-loss-20261212.md#reproduction) with `vendor/moonquic` at `219a78b`. The normal suite includes WebTransport echo, MOQT, browser SDK, mixed meetings and certificate reload. Omit the optional final argument for ordinary call measurements. With it, the same proxy also handles 64 independent SDK openings after the call.

```sh
python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE \
  --image lunacast:validation-all --quic-engine moonquic --quic-cc bbr \
  --profile loss20_rtt60_reord2 --netem-seed 20261210 --sample-seconds 30 \
  --require-output --handshake-batches 16
```

The 30-second 20% suites final20 and repeat20 each use 20261210–14. other20 uses 20261209, 10, 15, 16 and 17. finalLong uses 20261212 and 15. mild uses 20261209–11 at 5% for 10 seconds and 20261212 at 5% and 10% for 30 seconds. Each CSV direction identifies the receiving tab. Its paired source supplies publication counters.
