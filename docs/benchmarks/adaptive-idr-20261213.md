# Chrome keyframe shards, retry scheduling and delivery feedback · 2026-12-13

English | [简体中文](./adaptive-idr-20261213.zh-CN.md)

**At 20% loss, median draw P99 rose from 357.6 to 359.9 ms in three pairs at reduced concurrency. The share of keyframes recovered early rose from 18.4% to 25.3%. The 350 ms target remains unmet.** The experimental preset and SFU retry policy stay off by default.

[Individual calls](./adaptive-idr-chrome-20261213.csv) · [Reproduction and metrics](../media-recovery.md) · [Meeting settings](../meeting-guide.md)

## Five pairs of ten-minute calls at 20% bidirectional random loss

Local OrbStack Kubernetes, MoonQUIC `f9c8184`, BBR and Google Chrome 159.0.8154.59. Each tab sent one synthetic 24 fps camera layer over SFrame and WebTransport starting at 360p and a low bitrate. The UDP proxy independently applied 20% loss in each direction with 60 ms RTT, 8 ms jitter and 2% reordering. Pairs shared seeds and alternated start order. Concurrent calls started about 4.8 seconds apart and sampled 600 seconds with a one-second receive tail. A common seed cannot guarantee the same packet losses.

LB used the previous web client (`ceac516`), `adaptive-fetch` and scheduling `off`. LN used `adaptive-idr` and `keyframe`. Both used the same SFU image, 100 ms base FETCH interval, quality sampling, frame and group traces. Each cell shows baseline / candidate.

| Calls | Draw P99 ms | Longest draw gap ms | Match % | Keyframe arrival P99 ms | Early recoveries |
| --- | ---: | ---: | ---: | ---: | ---: |
| LB11 / LN11 | 362.0 / 367 | 1280.0 / 1406.4 | 96.66 / 96.39 | 512.7 / 504.1 | 116 / 178 |
| LB14 / LN14 | 363.7 / 366.0 | 1243.3 / 849.3 | 96.26 / 95.9 | 549.5 / 612.3 | 98 / 156 |
| LB15 / LN15 | 364.7 / 365.0 | 1485.7 / 1371.6 | 96.21 / 96.38 | 561.1 / 525.6 | 85 / 169 |
| LB17 / LN17 | 365.0 / 364.8 | 884.6 / 1501.0 | 96.61 / 96.4 | 562.9 / 546.2 | 91 / 166 |
| LB19 / LN19 | 365.7 / 364.5 | 1324.1 / 1124.1 | 96.69 / 96.47 | 559.6 / 539.8 | 114 / 171 |

**Only 1/5 calls in each group passed strict checks.** The 20 senders had maximum publication gaps of 454–944 ms. Estimating start times from frame CSV completion times places all these gaps in the same second. Several calls stalled together, making attribution to the network or scheduler alone unreliable. Including failures, median draw P99 was 364.7 / 365.0 ms, early recoveries totaled 504 / 840, and 11 / 16 draw gaps reached 700 ms.

## Repeat with fewer concurrent calls

Three pairs ran for 300 seconds with other builds and tests paused. XB and XN used the LB and LN configurations. XN also counted distinct viewers acknowledging the same keyframe. All six passed strict playback checks. No gap reached 700 ms. Duration and concurrency both changed, so these runs cannot replace the longer tests.

| Calls | Draw P99 ms | Longest draw gap ms | Match % | Keyframe arrival P99 ms | Early recoveries |
| --- | ---: | ---: | ---: | ---: | ---: |
| XB11 / XN11 | 358.4 / 358.4 | 585.1 / 605.8 | 97.48 / 97.42 | 477.5 / 555.7 | 62 / 90 |
| XB15 / XN15 | 357.6 / 359.9 | 646.9 / 615.0 | 97.57 / 96.84 | 461.4 / 536.3 | 57 / 87 |
| XB17 / XN17 | 355.5 / 360.8 | 494.3 / 559.4 | 96.96 / 96.94 | 455.0 / 515.6 | 65 / 82 |

- The baseline recovered 184 of 1002 keyframes ahead of the original. The candidate recovered 259 of 1025. In 28 and 38 cases respectively the reconstruction arrived under 350 ms while the original took at least 350 ms. There were still 90 and 120 keyframes taking at least 350 ms to arrive.
- The candidate selected narrower layouts 139 times and sent 304 third equations. Thirteen three-shard reconstructions authenticated. Median parity overhead rose from 3.02% to 5.11%, peaking at 5.44% for one sender. Receipts used another 121,069 bytes. The 851 receipts triggered 160 rate reductions. Median per-call mean keyframe size fell from 3622 to 3542 bytes. Median coverage under 350 ms fell from 96.175% to 95.797% and PSNR from 50.03 to 49.82 dB.

## Limiting parity under pressure

Four additional pairs sampled 180 seconds each. YN used the final policy. YT was a test copy limiting busy senders to one equation instead of two and low-pressure senders above 9/32 occupied slots to two instead of three. Both used `keyframe`. Across three random-loss pairs median parity overhead fell from 5.25% to 3.79%, median draw P99 rose from 354.7 to 358.0 ms and match fell from 97.61% to 97.19%. The last pair added periodic outages. The maximum draw gap rose from 986.7 to 1406.0 ms and YT18 failed. The tighter limit was discarded.

Draw P99 is the higher of the two directional publish-to-canvas P99s. Match and under-350 ms coverage use the lower directional percentage of all publications. Keyframe arrival P99 pools both senders and uses the first available original or authenticated reconstruction. An early recovery requires both timestamps with recovery first. Keyframe counters include warm-up. Frame traces cover only the sample. Strict checks include first-attempt handshakes, sufficient output in both directions and no stall reaching a second. The 350 ms target is separate.

## Component comparisons

Each row covers two 120-second calls with seeds 20261211 and 20261217. F kept encrypted ACK traffic and replaced the encoder adjustment callback with a no-op in a test copy. D, R and K used the initial receipt policy. Before the longer runs we retained the strongest pending adjustment so that a fast receipt immediately after a slow one could no longer erase it.

| Mode | Draw P99 ms | Longest gap ms | Early / published keyframes | Parity % | Strict passes |
| --- | ---: | ---: | ---: | ---: | ---: |
| A · previous, off | 355.4 / 361.6 | 541.9 / 501.4 | 46 / 270 | 3.05 | 2/2 |
| F · v2, monitor only, off | 360.2 / 364.0 | 1116.7 / 881.5 | 75 / 269 | 4.93 | 1/2 |
| D · v2, feedback enabled, off | 361.3 / 363.4 | 501.2 / 567.3 | 67 / 273 | 5.31 | 2/2 |
| R · D with priority | 361.4 / 360.7 | 484.4 / 776.7 | 84 / 271 | 5.23 | 2/2 |
| K · D with keyframe | 364.9 / 362.6 | 460.9 / 519.4 | 63 / 278 | 5.22 | 2/2 |

F11 failed with a 1116.7 ms draw gap. A 3029-byte keyframe was published 366.7 ms into that gap with 17 send slots occupied. It arrived at 1115.4 ms without early recovery. Encoded size alone cannot explain this stall. The short comparisons do not establish a consistently faster scheduling policy.

## Functional checks and limits

- H1–H3 delayed the last one, two or three shards on the actual stream by 843 ms at 1% loss and 30 ms RTT. All six targeted frames authenticated, decoded and drew before release. Later originals were deduplicated. With three missing shards, draws preceded release by 787.1 and 794.4 ms. This artificial delay tests recovery only.
- P20 traced 93 keyframe promotions and 103 repeat transmissions during promotion, potentially including probes. Of 91 keyframes, 55 had repeated uplink bytes and 63 had repeated downlink bytes. The sets can overlap. SFU scheduling affects the downlink only. The CSV retains the initial P10, P20 and PB probes.
- CH and CV1 checked three v2 shards and two v1 shards withheld respectively. With direct SFU connections and `--repair-fanout idr --quic-media-policy keyframe`, three viewers acknowledged the same keyframe. One missing P5 caused a single upstream request. All three drew P6 within 200.6–201.0 ms before the original was released at 844.7 ms.
- C5, C10 and C20 sampled 65 seconds each. Draw P99 was 278.1, 274.2 and 370.4 ms respectively. CB added a 250 ms outage every 6 seconds at 20% loss. Draw P99 was 568.4 ms and a 1199.1 ms gap failed the call. These short runs cannot establish a stable ordering across loss rates.
- Encrypted receipts use the publisher’s monotonic clock and include the return trip. Reverse congestion can trigger a reduction and WebCodecs determines the final size. Parity overhead divides serialized event bytes by admitted camera ciphertext bytes. The 8% cap applies per sender and excludes receipts, FETCH, headers and retransmissions.
