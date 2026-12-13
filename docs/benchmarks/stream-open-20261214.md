# Chrome camera stream recovery · 2026-12-14

English | [简体中文](./stream-open-20261214.zh-CN.md)

**At 20% loss, 12/12 calls passed playback checks and kept both directions below 350 ms draw P99.** The worst direction reached 348.9 ms. The baseline passed this joint check in 0/12 calls. These results apply to the tested `adaptive-idr` preset and SFU `keyframe` scheduling.

[Per-call CSV](./stream-open-chrome-20261214.csv) · [Meeting setup](../meeting-guide.md) · [Test procedure](../media-recovery.md)

## Paired calls

Each cell shows receiver 1 / receiver 2 in ms. All decoded video in these calls was 360p. Both runs in a pair used the same proxy seed. Packet timing and counts still differ.

| Baseline/selected | Seed | Seconds | Baseline P99 | Selected P99 | Selected match (%) | Selected within 350 ms (%) |
|---|---:|---:|---:|---:|---:|---:|
| tx1s11 / vx1s11 | 20261211 | 300 | 353.7 / 356.5 | 342.6 / 345.2 | 98.20 | 97.34 |
| tx1s15 / vx1s15 | 20261215 | 300 | 355.6 / 355.8 | 346.7 / 340.9 | 97.81 | 97.05 |
| tx1s17 / vx1s17 | 20261217 | 300 | 356.0 / 355.1 | 348.2 / 342.9 | 97.83 | 96.92 |
| tx2s11 / vx2s11 | 20261211 | 300 | 353.6 / 352.0 | 348.9 / 345.6 | 97.98 | 97.05 |
| tx2s15 / vx2s15 | 20261215 | 300 | 358.6 / 356.0 | 345.1 / 340.5 | 97.80 | 97.04 |
| tx2s17 / vx2s17 | 20261217 | 300 | 355.6 / 358.8 | 347.6 / 347.3 | 97.59 | 96.78 |
| steadyo12 / steadyv12 | 20261212 | 600 | 356.6 / 355.8 | 341.2 / 345.6 | 98.04 | 97.29 |
| steadyo14 / steadyv14 | 20261214 | 600 | 358.1 / 354.2 | 342.6 / 342.2 | 97.87 | 97.22 |
| steadyo16 / steadyv16 | 20261216 | 600 | 356.8 / 356.3 | 343.5 / 342.6 | 97.91 | 97.18 |
| soako21 / soakv21 | 20261221 | 1200 | 357.0 / 359.6 | 338.3 / 344.2 | 98.01 | 97.21 |
| soako25 / soakv25 | 20261225 | 1200 | 360.2 / 359.3 | 342.8 / 343.3 | 98.03 | 97.31 |
| soako27 / soakv27 | 20261227 | 1200 | 360.8 / 360.7 | 343.9 / 345.0 | 97.72 | 96.95 |

Both the 7% and 9% reductions met the target in all six 300 s comparisons. The 7% setting had higher median PSNR (49.55 vs 49.15 dB) and a shorter maximum draw gap (601.2 vs 668.0 ms). It then ran for another 90 minutes on six fresh seeds. Each call contributes one observation regardless of duration.

| Metric | Baseline → selected |
|---|---:|
| Draw P99 (ms) | 357.45 → 345.15 |
| Draw match (%) | 97.125 → 97.890 |
| Drawn within 350 ms (%) | 95.782 → 97.116 |
| Drawn fps | 21.64 → 22.25 |
| Video payload (kbps) | 171.15 → 166.40 |
| PSNR (dB) | 49.78 → 49.37 |
| SSIM | 0.99780 → 0.99741 |
| Audio match (%) | 76.330 → 76.265 |
| Audio queue P99 (ms) | 212.75 → 201.10 |
| Longest draw gap (ms) | 1174.7 → 872.2 |

P99 uses matched publish-to-draw intervals. Unmatched frames still count against match and on-time rates. Use the higher directional delay or gap and the lower directional rate or quality, then the median across calls. The longest draw gap is the maximum over all calls. No selected call had a one-second draw gap.

The baseline failed playback checks twice. Both calls remain in the table. The gaps were 1,174.7 and 1,033.4 ms. In the longest selected gap (872.2 ms in `soakv27`), all eight frames opened streams successfully. A 3,613-byte IDR opened in 0.3 ms and arrived after 1,057.3 ms. A newer IDR published 505.5 ms later was drawn first. Retrying failed opens cannot address this case.

## Why a stream failed to open

In a separate test cancelling stale camera streams, Chrome returned `NetworkError` with `Failed to create send stream.` The same QUIC session sent `STREAMS_BLOCKED` at the 29,568-stream limit. The next `MAX_STREAMS` arrived 20 ms after the first refusal and raised the limit to 29,632. This identifies credit exhaustion in that episode. The exception alone cannot identify the cause of every failure.

A live camera can use one spare unidirectional stream or retry opening once at higher priority before any bytes are written. It reuses the frame identity and SFrame ciphertext. A second failure requests an IDR for the current group. In a separate Chrome test with simulated refusals and no spare, 51/51 successfully reopened frames were drawn. In 51/51 double refusals the next publication was an IDR, at most 49.7 ms later.

With the spare enabled, all 104 simulated refusals used it. With an artificial 36-stream limit, 293 of 447 real reference refusals used a spare and one new open succeeded. All 153 failed retries requested an IDR. Of the 144 double refusals matched to sampled frames, the next publication was an IDR in 144 cases, at most 135.4 ms later. This 36-stream stress test on a modified server had a worst draw P99 of 350.2 ms, above target. The paired runs used the original 128-stream limit.

The selected client requests low-latency WebTransport sending. With one stream reserved, the bitrate controller uses 31 available slots. In `adaptive-idr`, at targets up to 220,800 bps, a window of 16 successful delta closes with at least two at 160 ms or more, one below 100 ms and one frame of at least 1,080 bytes reduces the target by 7% for 2.5 s. The hint expires after 500 ms without a successful close. This trades some image quality for latency. The 12 formal pairs recorded no video stream refusals. The P99 improvement measures the combined changes and cannot be attributed to retries alone.

## Lower loss checks

One 110 s pair per profile, seed 20261217. All passed playback checks. These calls are separate from the 20% result.

| Profile | Baseline P99 (ms) | Selected P99 (ms) | Baseline match (%) | Selected match (%) |
|---|---:|---:|---:|---:|
| loss1_rtt30 | 134.8 / 124.5 | 100.3 / 91.5 | 100.00 | 100.00 |
| loss5_rtt60_reord2 | 259.8 / 282.0 | 240.2 / 253.6 | 99.81 | 99.73 |
| loss10_rtt60_reord2 | 274.1 / 265.2 | 273.9 / 242.0 | 99.84 | 99.73 |

The 5% and 10% checks ran for 300 s on three more seeds per profile. Entries show call medians except for the share of decoded frames at 540p or higher. Resolution changed during these calls. PSNR compares sampled luma on a 320 × 180 grid.

| Loss | Client | P99 (ms) | Match (%) | Payload (kbps) | PSNR (dB) | ≥540p (%) |
|---|---:|---:|---:|---:|---:|---:|
| 5% | baseline | 272.4 | 99.77 | 309.4 | 42.67 | 44.46 |
| 5% | selected | 242.1 | 99.66 | 304.2 | 42.04 | 51.75 |
| 10% | baseline | 279.6 | 99.64 | 198.5 | 51.24 | 2.45 |
| 10% | selected | 262.5 | 99.67 | 181.2 | 50.17 | 3.29 |

## Reproduction

Local OrbStack Kubernetes on Linux arm64, one SFU pod per call, pinned MoonQUIC `f9c8184` and BBR. Google Chrome 159.0.8154.59 sent two synthetic 24 fps WebCodecs camera tracks over SFrame and WebTransport. Each direction had 20% random loss, 60 ms RTT, 8 ms jitter and 2% reordering. Up to six concurrent calls started 4.8 s apart, with a one-second receive tail. Use the same validation image and namespace with the baseline web client at `ffed764` and the selected web client. Give each run its own trace path.

```sh
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMAGE" \
  --quic-engine moonquic --quic-cc bbr --profile loss20_rtt60_reord2 \
  --netem-seed 20261211 --sample-seconds 300 --camera-resolution adaptive-ramp \
  --measure-quality --require-output --frame-trace "$OUT/frames.csv" \
  --repair-ms 100 --key-recovery idr --quic-media-policy keyframe
```
