# Chrome keyframe feedback under loss (2026-12-13)

[简体中文](./chrome-feedback-20261213.zh-CN.md) · [All calls](./chrome-feedback-20261213.csv) · [Timed events, compressed CSV](./chrome-feedback-events-20261213.csv.gz) · [Previous playout test](./chrome-playout-20261213.md) · [Setup](../performance.md) · [Follow-up study of control streams](./chrome-control-20261213.md)

**Both ten-minute calls at 20% loss passed playback. The longest draw gap was 776.0 ms.** The same two seeds previously peaked at 1,435.5 ms. Two clean runs cannot rule out future stalls. Both missed the stretch goals of draw P99 ≤ 400 ms and match ≥ 95%.

## Call results

| Loss · duration | Strict | Playback | Match % | Live fps | Video kbps | Draw P99 ms | Max video gap ms | Max audio gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% · 30 s · rotation | 3/3 | 3/3 | 99.30 | 23.63 | 662.8 | 347.0 | 347.0 | 141.9 |
| 10% · 30 s · rotation | 3/3 | 3/3 | 98.72 | 23.00 | 341.7 | 372.3 | 356.9 | 157.6 |
| 20% · 30 s · rotation | 3/3 | 3/3 | 94.55 | 20.83 | 204.3 | 380.5 | 721.1 | 224.8 |
| 20% · 30 s · ordinary | 30/30 | 30/30 | 94.31 | 20.71 | 204.5 | 406.9 | 863.6 | 341.0 |
| 20% · 600 s · 20261211 | 1/1 | 1/1 | 94.97 | 21.00 | 202.7 | 408.6 | 776.0 | 233.0 |
| 20% · 600 s · 20261213 | 1/1 | 1/1 | 94.49 | 20.91 | 203.1 | 401.8 | 729.6 | 244.0 |
| 20% · 30 s · final image | 3/3 | 3/3 | 94.54 | 20.63 | 205.7 | 392.4 | 894.4 | 292.7 |

Of 30 ordinary attempts, 29 passed on the first try. S2/20261215 hit a 15 s Chrome DevTools timeout joining the six-person precheck, before the impaired call. Those 29 samples had 411.5 ms median P99 and 94.36% match. The table includes one successful repeat with the same seed. All 60 endpoints in the 30 measured calls opened on their first try. The previous measured set had 415.7 ms P99 and 93.64% match. Pairing by suite position and seed, only 14/30 calls improved P99 and 18/30 improved match. This gives limited evidence of a consistent speedup. The 400 ms and 95% targets were met separately in 14 and 9 calls, and together in 6, up from 3 previously.

The ordinary calls, rotation checks and long calls used the updated receiver and SFU. A subsequent server patch kept earlier accepted requests deduplicated after a higher group was rejected and reset stale media on live publisher replacement. The final image repeats are separate. Neither condition was deliberately triggered in the two-tab loss runs. The QMUX regression and live publisher replacement tests cover them directly.

## Where the time went

| Leg · pairs · median / P99 / max (ms) | 20261211 | 20261213 |
| --- | ---: | ---: |
| Request → SFU | 196 · 41.90 / 490.5 / 514.1 | 197 · 42.60 / 1004.3 / 1178.0 |
| SFU → enqueue | 196 · 2.00 / 8.0 / 10.0 | 98 · 2.00 / 8.0 / 8.0 |
| Enqueue → publisher | 196 · 32.00 / 348.8 / 348.8 | 196 · 31.05 / 201.9 / 352.1 |
| Publisher → forced encode | 196 · 21.25 / 41.7 / 42.6 | 196 · 19.50 / 46.5 / 280.7 |
| Forced encode → publish | 199 · 4.20 / 23.3 / 30.2 | 198 · 4.30 / 23.8 / 24.2 |
| IDR publish → receipt | 750 · 324.20 / 679.8 / 835.1 | 754 · 322.05 / 668.1 / 945.2 |

In the two long calls all 393 browser requests reached the SFU. It enqueued 392 and publishers received 392. No dispatch rejection was logged. With seed 20261213, two requests for sender2 reached the SFU 1 ms apart. Only the first triggered an enqueue. Its browser request 39 at 190,103.6 ms matched SFU request 86 at 191,281.6 ms. During that 1,178 ms interval, IDR 128 arrived and the receiver drew 28 frames. The longest draw gap overlapping the interval was 336.3 ms. A slow control message can arrive after video has already recovered. The trace cannot separate browser scheduling from QUIC retransmission.

The clocks use epoch milliseconds relative to sample start. SFU timestamps have 1 ms resolution. Across the two long runs, the largest absolute host–Pod offset estimate from four checks near the start and end was 0.11 ms. Each check took the lowest round trip of 12 samples, with half-trip times up to 0.22 ms. Events include startup and the one-second tail. Counts can differ at the boundaries. Each row uses its own matched population. The sum of these percentiles does not give end-to-end latency.

- Each direction has independent sequence numbers. For ordered control legs we require equal counts and nonnegative intervals. We omit directions with Dynacast or pause/resume events from the enqueue-to-publisher leg. A browser `request_ok` only confirms local processing. SFU `enqueue` marks successful local dispatch after a flush attempt.
- Publisher request to forced encode uses isolated requests before the next encode. Forced encode to publish requires matching encode and IDR counts. The media leg joins unique group numbers within each publisher and includes periodic IDRs. Receipt is the browser's media callback, before decryption and drawing. Unmatched events remain in the CSV.

## Findings and changes

- In the previous 1,435.5 ms stall, delta 6 arrived about 8 ms before the IDR. Replaying the relative arrivals with a modeled playout clock exposed a 460 ms expiry about 28 ms before delta 3 arrived. The original trace lacked the exact playout deadline. The regression test now recovers the reference chain without painting stale frames. After delta 1 advances the decoder chain, still-valid frames buffered before the IDR get the active group's repair limit. The original arrival time, refresh deadline, 600 ms cap and 120 ms display cutoff still apply.
- An older allocator in the diagnostic image exposed a separate failure. With seed 20261215, 63 publishes from sender2 including three IDRs had no corresponding receipt. The first requested IDR was already published 101 ms into the sample. The first draw took 3,323 ms. The updated allocator recorded a pause in setup at −665.5 ms, a healthy tick at −564.5 ms and a resume at −456.5 ms. Budgets were 158,562, 940,864 and 836,323 bps. The longest measured video gap was 469.3 ms. Only the updated run captured the pause, so the earlier cause is inferred.
- The SFU now forwards keyframe requests to same-worker WebSocket QMUX publishers. In the cross-transport regression the publisher grants one outstanding update. After group 11 is sent, group 12 is rejected. Once credit returns, a duplicate 11 is suppressed and the next 12 succeeds. Live replacement also clears pending replays and the previous publisher's largest group while preserving the subscriber's stream count.
- Nine diagnostics used the older allocator. Three calls each tested the previous receiver (`base-res`), the updated receiver (`repair-res`) and higher WebTransport control priority on top (`ctrl-res`). The request-to-SFU medians were 39.7, 44.8 and 40.1 ms. This sample did not justify changing control priority. The 3,323 ms failure remains in `repair-res`. Repeating the previous ten-minute configuration at seed 20261211 produced an 886.2 ms maximum gap, illustrating run-to-run variation.

## Method and reproduction

LunaCast `1d3c108` plus local changes ran on OrbStack Kubernetes, Linux arm64. The SFU used [MoonQUIC `56f97a5`](https://github.com/websprit/moonquic/commit/56f97a539d1926e0298ceed78714ca038d4d569c) with BBR. Google Chrome 159.0.8154.58 on macOS selected its own congestion control. Two tabs exchanged synthetic 720p single-layer SFrame video and audio via WebTransport. Bidirectional random packet loss began at handshake, with 60 ms RTT, 8 ms jitter and 2% reordering. Concurrent runs shared the host. Identical seeds do not fix packet timing.

Sampling begins after both tabs decode two audio and two video frames. Published timestamps have one extra second to match draws. Each call contributes its lower match, live frame rate and published video payload bitrate, plus the higher matched publish-to-draw P99. Tables report medians and maximum gaps across both directions including sample boundaries. Playback requires at least 10 video draws and 25 PCM queue admissions per second for both live and matched counts, with all gaps under one second. Strict checks also cover first-attempt opening, encryption and end-to-end tests. Audio stops at queue admission. Image quality was not scored.

Ordinary suites R, S and T each ran seeds 20261210–20261214, then 20261209, 20261210 and 20261215–20261217. Guard calls added frame and group tracing and a separate key rotation fault before sampling. After dropping the first authenticated IDR of the new key, all 18 receivers drew a subsequent frame within 646.2 ms. The long calls and final image repeats enabled both traces. Log hashes identify each attempt. Reproduction requires a freshly built image and new CSV filenames.

```sh
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
  --quic-engine moonquic --quic-cc bbr --profile loss20_rtt60_reord2 \
  --netem-seed 20261211 --sample-seconds 600 --require-output \
  --frame-trace frames.csv --group-trace groups.csv
python3 scripts/summarize_chrome_groups.py groups.csv
python3 scripts/summarize_chrome_groups.py \
  docs/benchmarks/chrome-feedback-events-20261213.csv.gz --call long-20-600-20261211
```
