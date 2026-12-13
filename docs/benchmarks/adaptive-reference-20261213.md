# Missing reference recovery in Chrome · 2026-12-13

English | [简体中文](./adaptive-reference-20261213.zh-CN.md)

**At 20% random loss, all five pairs of ten-minute calls had shorter maximum draw gaps. The worst gap fell from 824.2 to 721.0 ms, and the number of intervals of at least 700 ms between consecutive draws fell from four to one. Median draw P99 rose from 357.3 to 358.4 ms, still above the 350 ms target.** The changes apply only to the two experimental presets with adaptive FETCH or sliding parity on encrypted WebTransport. Ordinary meetings and fixed repair retain their existing policies.

[Individual calls](./adaptive-reference-chrome-20261213.csv) · [Reproduction commands](../media-recovery.md) · [Previous sender fix](./uplink-20261213.md)

## When to fetch and when to request the next group

In the previous round's longest 930.8 ms gap, P1, P2 and P3 after the keyframe arrived 676–724 ms into the gap, while P4 and P5 arrived at 92 and 134 ms. Fetching just P1 would still leave P4 blocked. In the other direction the immediate successor arrived at 39 ms and the second one at 273 ms.

- A single authenticated, scheduled immediate successor can trigger a FETCH after the full base interval. It must share the track, group and key. Local send occupancy must be below 11/32, no newer group may be waiting and recent lane performance must be healthy. Per-track rate limits, backoff, deadline checks and deduplication still apply.
- When two successors confirm consecutive misses, the receiver waits 80–120 ms to request the next group, based on the track's FETCH round trip measured in the last three seconds. For an isolated gap, the wait starts at the base interval plus the round trip and 20 ms, shortened for the nearest successor's display deadline and clamped to 160–260 ms. The round trip estimate defaults to 100 ms without recent data.
- For gaps after the first delta, multiple misses and isolated holes also require 240 and 280 ms respectively without a new visible submission. A newer group suppresses automatic early requests. A throttled request leaves the ordinary 320 ms feedback opportunity intact. A positive explicit `--refresh-ms` overrides automatic timing.
- The original, FETCH and parity can still restore references after a refresh request. The limits remain 120 ms of display lateness, 480 ms of reference lateness, up to 600 ms of retention, 16 frames and 512 KiB of buffering.

## Five pairs of ten-minute calls

Local OrbStack Kubernetes, MoonQUIC `f9c8184`, BBR, Google Chrome 159.0.8154.58, SFrame, synthetic 24 fps video and one layer ramping from 360p. UDP loss applied independently in both directions with 60 ms RTT, 8 ms jitter and 2% reordering. Each pair shared a seed and preset. Calls started 4.8 seconds apart in alternating order with frame and group traces and quality sampling. Each sampled 600 seconds with a one-second receive tail. LB and LN both included the previous sender fix. LN added the new receiver policy. A seed cannot guarantee identical thread scheduling or packet loss positions.

| Before / after | Preset | Draw P99 ms | Match % | Longest draw gap ms | Gaps ≥700 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| LB11 / LN11 | Adaptive | 355.1 / 358.4 | 96.99 / 96.78 | 710.2 / 641.9 | 1 / 0 |
| LB14 / LN14 | Sliding | 359.1 / 359.9 | 97.18 / 97.20 | 689.3 / 631.0 | 0 / 0 |
| LB15 / LN15 | Adaptive | 357.3 / 355.9 | 96.64 / 97.30 | 765.1 / 721.0 | 2 / 1 |
| LB17 / LN17 | Sliding | 356.9 / 359.2 | 97.13 / 97.15 | 676.3 / 621.8 | 0 / 0 |
| LB19 / LN19 | Adaptive | 357.7 / 356.4 | 97.32 / 97.42 | 824.2 / 581.9 | 1 / 0 |

All ten calls passed the regular playback checks. P99 improved in two pairs and rose in three. Median match went from 97.13% to 97.20%. The median fraction of all publications drawn in under 350 ms went from 95.836% to 95.850%. Median live FPS in the worse direction went from 21.65 to 21.66. Median PSNR on matched samples went from 49.74 to 49.67 dB. The longest audio queue gap went from 329.5 to 349.1 ms. Maximum publication silence fell from 140.7 to 132.2 ms.

The new version issued 81 FETCH requests on a single successor. Total FETCH requests went from 4,607 to 4,614, with 461 and 458 repairs submitted to the decoder respectively. The track limiter admitted 136 automatic refreshes for consecutive misses and 469 for isolated gaps. Total targeted requests rose from 464 to 801. Actual keyframe publications rose from 3,251 to 3,381 (4.0%). Additional requests carry a cost and can coalesce for the same target. The sample is too small to predict a reduction in tail latency on every call.

## Controls and limits

- HIso18 and HIso20 held the original P5 at both receivers under 1% loss. P6 alone triggered FETCH. The four directions issued requests 128.8–155.0 ms after the original arrival and drew P6 at 171.2–198.7 ms. Later deltas were released after 340 ms. All four originals were recognized as duplicates on release at 844.3–847.8 ms.
- HSub recorded two cache hits and HPub two upstream requests. In the separate `--repair-fanout adaptive` check three subscribers shared one upstream request and received three replies, drawing P6 at 200.4–201.5 ms. SFU logs confirmed the upstream and coalescing counts.
- HFull exercised fixed repair and HManual used a manual 200 ms refresh. HSingle and HSlide tested the two experimental presets at 10% loss. All four passed.
- HBurst added 250 ms of full packet loss every six seconds to 20% random loss in each direction and failed playback. During the 1,084.6 ms gap, 15 frames were published, 14 arrived and one decoded. Group 7's keyframe was published at 2,773.9 ms into the sample. The receiver requested a refresh at 2,904.6 ms and received the keyframe at 3,708.1 ms. Transit time for a keyframe already in flight remains a limiting factor.

D repeated the blackout profile in three additional pairs of 60-second calls. The longest draw gaps for seeds ending in 11, 17 and 20 were 1,266.5 / 596.3, 989.3 / 706.5 and 652.7 / 624.0 ms respectively (before / after). DB11 failed and the other five passed. Median match fell from 92.67% to 91.24% and median P99 fell from 523.3 to 506.9 ms. The earlier HBurst failure is retained. Of 47 two-party calls in total, 45 passed and two failed.

## Reading the data

A used 90-second calls to compare `base`, single-successor FETCH alone (`single`) and the addition of earlier refreshes for consecutive misses (`early`). B used 120-second calls. Adaptive deadlines in `all` raised the four-call targeted request count from 81 to 208. C used 110-second calls. Requiring stalled visible progress for mid-group gaps in `guard` took the count from 68 to 116 versus its own control. Each batch has a separate baseline. L, H and D use `guard` for the new receiver.

Latency, match, bitrate, FPS and quality take the worse direction per call. Counts sum both directions. P99 includes only matched draws and `late_raw` uses unrounded browser event times. `gaps_700` counts consecutive draws within the live sample. The maximum gap also includes both sample edges. Repair counters include the tail. Blank values were unmeasured. The CSV excludes the separate three-viewer fan-out run.
