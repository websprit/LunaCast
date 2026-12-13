# Chrome camera pacing and playout (2026-12-13)

[简体中文](./chrome-playout-20261213.zh-CN.md) · [All 223 attempts](./chrome-playout-20261213.csv) · [Three stall traces](./chrome-playout-gaps-20261213.csv) · [Previous recovery tests](./quic-recovery-20261213.md) · [Performance guide](../performance.md) · [Latest feedback test](./chrome-feedback-20261213.md)

**At 20% loss, 28/30 ordinary calls passed on the first attempt.** Two did not reach sampling. M1/20261213 timed out waiting for the second meeting page. Both endpoints in N1/20261212 connected on the first try. One endpoint received 993 audio frames but zero video frames while the peer submitted six IDRs. Both failures remain in the CSV. Both repeats used the original seeds and passed. The cause of the two initial timeouts remains unresolved. The 28 initial samples and the full set of 30 including reruns produced the same median P99 and match rate. The table and paired comparison use all 30 measured samples.

**With 20% loss, the median of the slower direction’s draw P99 fell from 456.5 to 415.7 ms. Median draw match changed from 93.13% to 93.64%.** 10/30 ordinary calls reached P99 ≤ 400 ms and 5/30 had at least 95% match. Only 3/30 passed the strict test and reached both targets. The previous build passed the strict test in all 30 calls and met both targets in 0/30 calls.

**One of the two ten-minute calls had a video stall of at least one second.** With seed 20261213 the longest gap fell from 878.3 ms on the previous build to 722.3 ms. Seed 20261211 failed the playback check with a 1,435.5 ms gap at 521.756 s. Both calls missed the P99 and match targets.

## Results for the updated client

| Loss · duration | Strict | Playback | Match % | Live fps | Video kbps | Draw P99 ms | Max video gap ms | Max audio gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% · 30 s | 3/3 | 3/3 | 99.30 | 23.43 | 467.2 | 333.6 | 366.5 | 157.3 |
| 10% · 30 s | 3/3 | 3/3 | 98.16 | 22.86 | 302.1 | 380.2 | 385.3 | 157.4 |
| 20% · 30 s (measured) | 30/30 | 30/30 | 93.64 | 20.63 | 206.2 | 415.7 | 895.0 | 253.8 |
| 20% · 600 s · 20261213 | 1/1 | 1/1 | 94.80 | 20.97 | 202.7 | 410.0 | 722.3 | 312.9 |
| 20% · 600 s · 20261211 | 0/1 | 0/1 | 94.86 | 20.91 | 204.4 | 416.0 | 1435.5 | 242.8 |
| 20% · 30 s (traced) | 3/3 | 3/3 | 92.26 | 20.39 | 208.7 | 423.0 | 680.8 | 218.1 |

The 30 measured calls opened 60/60 endpoints on the first try. Pairing by suite position and seed, 25/30 calls had a lower P99 and 18/30 had a higher match than the previous build. Its lower-direction payload rate changed from 252.0 to 206.2 kbps and live draws from 20.55 to 20.63 fps. The source stayed at 720p. Image quality was not scored. The previous ten-minute maximum video gap was 878.3 ms (seed 20261213). Two long calls cannot establish a bound on future stalls.

### Frame trace of the failed long call

With seed 20261211, both directions together received all 26,535 frames and drew 25,200. During the longest gap, the publisher feeding sender2 sent 29 frames. No writes queued. Peak active writes reached 14, below the threshold of 17 for the short refresh. Two IDRs were published 1,032.4 and 1,074.3 ms into the gap. The second arrived first and was drawn at 1,435.5 ms. The trace cannot distinguish the time spent carrying the request, forwarding it and handling it at the publisher.

The [stall traces](./chrome-playout-gaps-20261213.csv) use the last draw before each gap as time zero. They include frames published in the affected direction from one second before the gap through 250 ms after recovery. Negative offsets precede the gap. Blank fields indicate unobserved stages. The next measurement should correlate the subscriber request, SFU forwarding, publisher receipt and encode times.

## What changed

The previous ten-minute trace had 1,938 IDRs among 26,310 published frames. Median sizes were 6,737 bytes per IDR and 971 per delta. Of 948 undrawn frames received more than 400 ms after publication, 642 were IDRs or one of the next three frames. The updated trace for the same seed (20261213) had 750 IDRs in 26,575 frames and 332 of 640 such late, undrawn frames near an IDR.

- At low bitrate, the camera waits at least 60 ms before the first delta. It requests periodic IDRs at 48 frames or 2 s. A large IDR before a rate cut or the first IDR with a new SFrame key keeps one short interval. A capture rate below 16 fps or a critical backlog (at least 17 of 32 slots in use) brings the interval back to 625 ms on the next admitted capture. Requests can still force an earlier IDR.
- Two pending scheduled frames under the current key arm a refresh for 320 ms after the last visible submission or IDR. Repair can still win and cancel the timer. A hidden delta no longer resets the 320 ms timer. Feedback stays limited to once per track per 400 ms. Authenticated, scheduled frames in the active group can wait up to 600 ms, capped at 480 ms past presentation. The 120 ms display cutoff for deltas is unchanged.

## Ten-minute frame trace (20261213)

| Receiver | Published | Admitted | Received | Drawn | Peak queued | Peak active | Publish to write | Publish to receipt | Receipt to decoder input | Input to draw | Publish to draw |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| sender1 | 13302 | 13302 | 13302 | 12656 | 0 | 24 | 0.5 | 511.9 | 283.4 | 8.9 | 410.0 |
| sender2 | 13273 | 13273 | 13273 | 12583 | 0 | 23 | 0.4 | 532.4 | 284.6 | 9.7 | 407.9 |

Times are nearest-rank P99 in ms for frames with both timestamps. Each column uses its own sample. Individual percentiles cannot be added. The receiver names are Chrome tab labels.

One separate 30 s trace from the J–L stage at 20% loss (20261213, sender2) received all 630 frames but decoded 594 and drew 552 (87.62%). Peak pending writes were zero. Publish-to-write P99 was 0.4 ms, publish-to-receipt P99 was 829.3 ms, and 62 frames arrived more than 400 ms after publication. The trace measures the full transport path and cannot isolate the browser, SFU and individual loss recoveries.

## Losing the first IDR after key rotation

In a separate two-tab test before network emulation, both cameras were held at low rate. The test discarded the first authenticated IDR under the new key before decoder input. With just the key-change fallback disabled in a temporary copy, the first tab waited 2,013.6 ms for the next IDR and 2,016.0 ms for its first draw. The check failed as expected. The check requires a real canvas draw within one second, a second draw and a periodic short refresh. It matches the same track instance, new key, successor group and source timestamps. Each row times recovery from the discarded IDR.

| Run seed | Tab | Intervening deltas | Next IDR ms | First draw ms | Draws at check |
| --- | ---: | ---: | ---: | ---: | ---: |
| 20261211 | 1 | 13 | 631.9 | 633.6 | 2 |
| 20261211 | 2 | 13 | 633.8 | 635.9 | 4 |
| 20261213 | 1 | 14 | 658.7 | 660.2 | 2 |
| 20261213 | 2 | 13 | 629.7 | 631.5 | 6 |
| 20261215 | 1 | 13 | 619.2 | 621.0 | 2 |
| 20261215 | 2 | 13 | 635.0 | 636.7 | 6 |

## Earlier candidates at 20% loss

| Stage · duration | Strict | Playback | Match % | Live fps | Video kbps | Draw P99 ms | Max video gap ms | Max audio gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| A–C · 30 s | 27/30 | 27/30 | 94.70 | 20.93 | 203.6 | 394.2 | 1496.2 | 321.0 |
| A–C · 600 s · 20261213 | 1/1 | 1/1 | 95.08 | 21.10 | 200.5 | 390.8 | 772.3 | 281.6 |
| A–C · 600 s · 20261211 | 1/1 | 1/1 | 94.78 | 21.06 | 200.5 | 383.6 | 986.0 | 294.4 |
| D · 30 s | 10/10 | 10/10 | 93.66 | 20.64 | 201.4 | 396.0 | 978.0 | 249.9 |
| D · 600 s · 20261214 | 1/1 | 1/1 | 95.04 | 21.10 | 200.8 | 401.4 | 924.2 | 283.0 |
| G–I · 30 s | 29/30 | 29/30 | 94.69 | 20.88 | 202.5 | 386.1 | 1013.8 | 269.7 |
| G–I · 600 s · 20261213 | 0/1 | 0/1 | 94.96 | 21.00 | 201.1 | 408.1 | 1131.9 | 339.1 |
| H2 · 30 s · 20261215 (repeat) | 3/3 | 3/3 | 93.67 | 20.33 | 204.3 | 429.1 | 642.5 | 218.7 |
| J–L · 30 s | 30/30 | 30/30 | 94.30 | 20.86 | 204.9 | 397.7 | 692.1 | 283.7 |
| J–L · 600 s · 20261213 | 0/1 | 0/1 | 95.35 | 21.16 | 203.5 | 390.1 | 1482.7 | 300.4 |

A–C added camera spacing, bounded reference retention and a short refresh after a rate cut. Video gaps reached 1,496.2 ms in B1/20261213, 1,049.3 ms in B2/20261215 and 1,279.1 ms in C2/20261209. The longest gap included 31 publications, 30 arrivals and one decoder output. D added the key-change fallback. G–I also advanced feedback from 400 to 320 ms and stopped hidden deltas from deferring it. The ordinary loss windows do not include a key change.

H2/20261215 opened with a 1,013.8 ms draw gap at the sampling boundary, after initial decode. There were 12 publishes, 11 arrivals and one decoded frame in that interval. The repeat row shows three additional traced calls with the same seed. These are separate from the 30 ordinary calls.

In the G–I long call, a 1,131.9 ms gap started at 161.843 s. Three successors arrived after 85, 135 and 181 ms. The next arrival came at 600 ms. The missing delta took 760 ms from publication to receipt. An IDR was published 738 ms into the gap and drawn at 1,132 ms. The test now replays these arrival times to check that the request fires at 320 ms, even with no intervening packets. J–L add this timer. The exact packet sequence is not deterministic in a live call.

J–L passed all 30 short calls. A gap at 592.410 s in the long call lasted 1,482.7 ms. A reference took about 896 ms to arrive. Outstanding writes reached 18 of 32 slots. The next IDR was published 1,148 ms into the gap. M–O therefore use the existing critical occupancy threshold to shorten the periodic refresh when feedback can be late. Queue limits and per-track request throttling are unchanged. The trace shows when the sender published the next IDR. It does not measure when feedback reached the sender.

The CSV includes an additional 48 exploratory calls (16 variants × 3 seeds, five failures). The variants tested the previous client, constant bitrate, a lower bitrate floor, different thinning and refresh periods, software encoding, earlier catch-up, and one or three spaced deltas. The short pilot with one spaced delta passed 3/3. Expanding the tests exposed the stalls above. All failed runs remain in the CSV.

## Method and reproduction

LunaCast `1d3c108` with local recovery and browser changes ran a single-process SFU in a Linux arm64 Pod on local OrbStack Kubernetes. The server used [MoonQUIC `56f97a5`](https://github.com/websprit/moonquic/commit/56f97a539d1926e0298ceed78714ca038d4d569c) with BBR. Headless Google Chrome 159.0.8154.58 on macOS controlled its own transport. Two WebTransport tabs exchanged SFrame-encrypted synthetic 720p single-layer video and audio. Random loss applied in both directions from handshake, with 60 ms RTT, 8 ms jitter and 2% reordering. Up to 11 test processes shared the host. Identical seeds do not reproduce scheduling or packet timing.

Sampling starts after both tabs decode two frames of each medium. Each published timestamp in the live window counts toward match, with one extra second for arrival. Live rates exclude that tail. Each call contributes the lower match, live draw rate and published video payload bitrate and the higher matched publish-to-draw P99. Tables show medians including failed calls and maximum gaps across both directions, including sample boundaries. Playback requires at least 10 video draws and 25 PCM queue admissions per second in both live and matched counts with all gaps under one second. Strict success also requires first-attempt opening, encryption and end-to-end checks. Audio ends at queue admission.

Suites ending in 1 used seeds 20261210–20261214. Those ending in 2 used 20261209, 20261210 and 20261215–20261217. M–O repeat the same 10 positions three times. The two ten-minute calls used 20261213 and 20261211. Traced short calls used 20261213, 20261211 and 20261214 at 5% and 10%. At 20%, the final traces used 20261215, 20261213 and 20261211. The key-rotation table uses six checks before the three traced 20% windows. The three H2 repeats use 20261215 with frame tracing. In the CSV, `spacing`, `key-change`, `arrival`, `timer` and `playout` identify the successive builds. Each SHA-256 identifies a source log. The negative control stopped before sampling and is outside the CSV.

Use the [local Kubernetes setup](../performance.md). To repeat a lower loss rate, change `loss20` to `loss5` or `loss10`. Enable the optional ratchet check only for the fault test.

```sh
run_chrome_playout() {
  python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
    --quic-engine moonquic --quic-cc bbr --profile loss20_rtt60_reord2 \
    --netem-seed 20261213 --require-output "$@"
}
run_chrome_playout --sample-seconds 30
run_chrome_playout --sample-seconds 600 --frame-trace long.csv
LUNACAST_E2E_DROP_RATCHET_IDR=1 run_chrome_playout --sample-seconds 30 --frame-trace rotation.csv
```
