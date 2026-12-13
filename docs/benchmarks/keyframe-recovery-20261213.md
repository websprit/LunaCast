# Chrome keyframe recovery measurements · 2026-12-13

[简体中文](./keyframe-recovery-20261213.zh-CN.md) · [Trial metrics](./keyframe-chrome-20261213.csv) · [Frame counts](./keyframe-frames-20261213.csv) · [Runbook](../media-recovery.md)

**At 20% loss in each direction, four of five pairs had a shorter longest video gap and three had a lower draw P99.** Original FETCH and full recovery each passed 5/5 calls. Neither group saw a one-second stall or a draw P99 below 350 ms. Full recovery cost about 1.50 dB of median PSNR. Ordinary meeting defaults stay unchanged. To try full recovery, select `adaptive-repair` with SFrame and WebTransport at both ends.

## Five pairs of ten-minute calls

Both arms used the same image and `--repair-ms 100`. The `before4–8` controls used `--key-recovery off` to retain original FETCH. The `after4–8` calls used `full` for selective FETCH, dynamic keyframe budgeting and shard parity. Both kept optional SFU downlink scheduling off. The [1054.3 ms stall](./reference-recovery-20261213.md) came from a separate campaign. The control here did not reproduce it. Longer runs or different networks could still see one-second stalls.

| Group | Draw match % | Live FPS | Video kbps | Draw P99 ms | Median longest gap ms | Longest gap across calls ms | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Original FETCH | 97.23 | 21.87 | 178.1 | 359.7 | 643.6 | 736.1 | 51.55 | 0.9986 |
| Full recovery | 97.16 | 21.82 | 172.5 | 357.1 | 583.4 | 610.4 | 50.05 | 0.9980 |

Each call uses the higher P99 and gap and the lower match, FPS, payload bitrate and quality of its two directions. The table reports medians across five calls except for the longest gap across calls. Draw latency measures publication to canvas draw. A video gap measures time without a new draw. Both groups decoded at 360p, with 11,650 and 11,625 quality samples respectively, compared on a 320 × 180 grid.

| Seed | Original P99 ms | Full P99 ms | Original max gap ms | Full max gap ms | Keyframes drawn before original receipt |
| --- | ---: | ---: | ---: | ---: | ---: |
| 20261215 | 359.7 | 360.5 | 725.3 | 577.8 | 110 |
| 20261216 | 358.0 | 357.1 | 639.7 | 610.4 | 90 |
| 20261217 | 361.5 | 356.2 | 643.6 | 605.7 | 118 |
| 20261218 | 361.6 | 356.9 | 580.8 | 583.4 | 87 |
| 20261219 | 354.8 | 357.7 | 736.1 | 550.9 | 108 |

### Observations for the three changes

- **Keyframe parity** authenticated 560 recovered keyframes in the full recovery sampling windows. Of these, 530 decoded and 513 drew before original receipt. The median of per-call median draw leads was 48.9 ms and the largest lead was 319.3 ms. Including warm-up, the median parity payload share was 2.95%. The highest sender share was 3.07%, below the 8% limit.
- **Send pressure and bitrate** affected 464 control and 484 full recovery keyframes with at least 11 writes outstanding at publication. Their mean ciphertext size fell 17.7% from 4,033 to 3,318 bytes. Across all keyframes the mean fell from 4,043 to 3,595 bytes. In full recovery, 2,160 of 3,267 keyframe decisions temporarily lowered the target rate, including warm-up.
- **Selective FETCH** reduced requests by 17.6% from 5,842 to 4,811 with 4,282 cancellations. Repair copies submitted to the decoder also fell from 621 to 524. Median received repair payload as a share of video ciphertext fell from 4.13% to 0.35%. This excludes bytes in flight on canceled requests, so it cannot establish wire bandwidth savings.

Frame counts match sender and presentation timestamp and require a recorded original receipt to count an early draw. Keyframe fields start with `key_` and `key_busy` counts frames published with `in_flight >= 11`. Trial parity counts cover the whole call and charge Base64 and JSON. FETCH counters use snapshot differences, so a request and response may cross sample boundaries. The two payload shares use different windows. The long calls tested all three changes together and cannot isolate each effect.

Local OrbStack Kubernetes ran Linux arm64 with MoonQUIC `7a88fae` and BBR on the server. Chrome 159.0.8154.58 used a synthetic 720p 24 fps camera with an adaptive 360p start. Independent impairments in each direction used 20% loss, a 60 ms RTT, 8 ms jitter and 2% reordering. Long calls ran separately from native stress tests. Strict checks include first-attempt connection, two-way audio and video output, gaps below one second and valid experiment counters.

## Controlled recovery checks

Each two-way call used 1% loss, a 30 ms RTT, a 22 s sample and SFU `priority`. The first two tests delayed the ciphertext tail of one keyframe per sender for 843 ms before writing it to WebTransport. Both directions checked authentication, decoding, drawing, tail release, original receipt and deduplication for the same presentation timestamp.

| Trial | Injection | Result |
| --- | --- | --- |
| check0 | Last keyframe shard | The two receivers drew 768.3 and 784.1 ms early |
| check1 | Last two keyframe shards | The two receivers drew 790.5 and 793.0 ms early |
| check2 | P5 held at the publisher | Both requests went upstream, reached the decoder and suppressed late originals |
| check3 | P5 held at the subscriber | Both requests hit the SFU cache, reached the decoder and suppressed late originals |

Lead time is relative to the sender releasing the tail. The original ciphertext travels on one ordered stream. The browser can read only a contiguous prefix. When an earlier gap hides more than two shards the receiver still needs the original or a refresh. These injections cannot predict P99 under random loss.

In a direct one-to-three call, the publisher held P5 for 843.9 ms and delayed the upstream response by another 62.6 ms. The SFU forwarded one request, coalesced two and sent three replies. The three Chrome receivers decoded P5 at 220.9, 221.1 and 221.1 ms, drew P6 at 221.6, 222.2 and 222.1 ms and suppressed the originals at 848.3–848.4 ms.

## Short network checks

Each profile ran once with full recovery, seed 20261217 and a 35 s sample. All passed. Some short trials shared the host with builds and cluster validation.

| Trial | Bidirectional impairment | SFU policy | Draw match % | Draw P99 ms | Longest video gap ms |
| --- | --- | --- | ---: | ---: | ---: |
| net0 | 5% loss | both | 99.76 | 255.8 | 226.5 |
| net1 | 10% loss | priority | 99.27 | 323.0 | 328.3 |
| net2 | 5% loss with a 120 ms outage every 5 s | both | 99.12 | 299.4 | 367.6 |
| net3 | 5% loss with 3 s at 384 kbps every 10 s | priority | 99.13 | 321.6 | 343.0 |

The trial table retains development runs. With 20% loss, `pilot0–3` tested the original FETCH, selective FETCH, adaptive budgeting and shard parity in sequence for 55 s each. The rows `hold1–2`, `confirm0–3`, `repeat2` and `profile0–3` cover intermediate injections and short checks. Two early failures, `confirm2` and `profile3`, received video without audio during warm-up and never reached sampling. One side of `profile2` received no parity. A regression test reproduced a catalog continuation being mistaken for a new stream header during an outstanding subscription. The affected scenarios passed after the fix. The original logs lack fragment traces, so a common cause for the three failures remains unconfirmed.

## Reproduction

Prepare the local cluster, image and `media_trial` function in the [runbook](../media-recovery.md). Long calls shared a host, starting 5.2 s apart in alternating order by seed, with up to ten simultaneous two-way calls. The seed controls the proxy's pseudorandom sequence. Encoding, requests and packet order can vary. These commands reproduce a pair. Replace the seed and labels for the other pairs.

```sh
media_trial before6 loss20_rtt60_reord2 20261217 --sample-seconds 600 \
  --camera-resolution adaptive-ramp --measure-quality --repair-ms 100 --key-recovery off \
  --frame-trace "$OUT/before6.csv" &
sleep 5.2
media_trial after6 loss20_rtt60_reord2 20261217 --sample-seconds 600 \
  --camera-resolution adaptive-ramp --measure-quality --repair-ms 100 --key-recovery full \
  --frame-trace "$OUT/after6.csv" &
wait
python3 scripts/summarize_chrome_trials.py --csv "$OUT/pair.csv" "$OUT/before6.log" "$OUT/after6.log"
python3 scripts/summarize_chrome_media.py --frames "$OUT/after6.csv"
```
