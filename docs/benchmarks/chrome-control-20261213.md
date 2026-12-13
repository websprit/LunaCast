# Chrome control stream scheduling under loss (2026-12-13)

[简体中文](./chrome-control-20261213.zh-CN.md) · [All calls](./chrome-control-20261213.csv) · [Event timelines, compressed CSV](./chrome-control-events-20261213.csv.gz) · [Frames near the longest gaps](./chrome-control-gaps-20261213.csv) · [Previous trial](./chrome-feedback-20261213.md) · [Setup](../performance.md)

With 20% loss in both directions, raising control priority reduced the P99 time for refresh requests to reach the SFU from 1,050.1 to 237.0 ms. Most of the change came before Chrome first sent the update. Across both batches of ten-minute calls, the default passed 2/4 with a maximum video gap of 1,182.5 ms. Order 200 passed 3/4 with a maximum gap of 1,011.5 ms. One-second freezes remain reproducible and ordinary short calls still missed the combined draw P99 and match targets. The data includes all 70 calls, including three failures and the exploratory runs.

## What delayed the request?

The previous 1,178 ms request had no browser packet trace. Its cause remains unknown. A new baseline probe captured another case. At 612.9 ms, the receiver requested a keyframe from sender1. Chrome kept sending media but first logged the packet containing the last byte of that update at 1,358.2 ms. About 745 ms had elapsed before the first transmission. This is evidence of local waiting even while the connection is active. It does not isolate the browser scheduler from congestion control.

WebTransport control streams now use send order 200. The existing orders are 100 for audio, 50 for IDRs and 10 for deltas. Each of two batches ran four concurrent ten-minute calls, one per seed and send order. The receiver, SDK and local SFU image were identical except for the control send order. Batch A shared the host with short runs and Kubernetes validation. Batch B overlapped briefly with a separate test that deliberately failed after sampling.

The timing table uses only batch B. In batch A the harness skipped NetLog parsing on playback failures (`plain13` and `final11`). Both calls remain in the playback table. One direction in `final11` also had an unmatched SFU event. The updated harness preserved all 11 request traces during the deliberate failure test, which is excluded from the performance data.

| Leg · pairs · median / P99 / max (ms) | Default | Order 200 |
| --- | ---: | ---: |
| Request → first send | 401 · 2.90 / 879.7 / 1340.0 | 395 · 1.30 / 67.5 / 93.8 |
| First send → SFU | 401 · 35.20 / 239.0 / 347.2 | 395 · 37.00 / 216.0 / 288.0 |
| Request → SFU | 401 · 43.40 / 1050.1 / 1366.0 | 395 · 41.50 / 237.0 / 301.3 |
| First send → first repeat before SFU receipt | 79 · 81.90 / 113.0 / 113.0 | 85 · 81.20 / 118.0 / 118.0 |
| SFU → enqueue | 401 · 4.00 / 10.0 / 11.0 | 395 · 4.00 / 10.0 / 10.0 |
| Enqueue → publisher | 401 · 32.30 / 213.9 / 265.8 | 395 · 30.90 / 252.5 / 315.0 |
| Publisher → forced encode | 401 · 20.80 / 47.9 / 148.1 | 395 · 19.90 / 43.2 / 84.1 |
| Forced encode → publish | 406 · 3.90 / 5.8 / 23.7 | 401 · 3.90 / 6.2 / 25.1 |
| IDR publish → receipt | 1524 · 321.70 / 704.4 / 1003.6 | 1527 · 320.30 / 657.5 / 993.3 |

All 796 requests in batch B had first-send and SFU receipt timestamps. Waiting more than 200 ms for the first send occurred in 34/401 requests at default priority and 0/395 at order 200. The first-send P99 dropped from 879.7 to 67.5 ms for seed 20261211 and from 1,017.1 to 58.0 ms for seed 20261213. First send to SFU P99 dropped only from 239.0 to 216.0 ms, while SFU enqueue to publisher P99 rose from 213.9 to 252.5 ms. Each condition contains just two calls. Events within a call are correlated, and stage percentiles cannot be added.

## Playback results

| Loss · duration · variant | Strict | Playback | Match % | Live fps | Video kbps | Draw P99 ms | Max video gap ms | Max audio gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% · 30 s · rotation | 3/3 | 3/3 | 98.73 | 23.30 | 576.1 | 336.6 | 327.0 | 162.3 |
| 10% · 30 s · rotation | 3/3 | 3/3 | 98.02 | 22.86 | 319.5 | 369.1 | 550.3 | 186.0 |
| 20% · 30 s · rotation | 3/3 | 3/3 | 94.16 | 20.56 | 206.6 | 416.6 | 914.7 | 260.1 |
| 20% · 30 s · ordinary | 30/30 | 30/30 | 93.09 | 20.55 | 204.7 | 405.2 | 890.5 | 353.1 |
| 20% · 600 s · 20261211 · default · A | 1/1 | 1/1 | 94.86 | 21.01 | 203.9 | 393.9 | 861.5 | 338.7 |
| 20% · 600 s · 20261211 · 200 · A | 0/1 | 0/1 | 94.33 | 20.76 | 203.5 | 397.9 | 1011.5 | 326.6 |
| 20% · 600 s · 20261213 · default · A | 0/1 | 0/1 | 94.56 | 20.89 | 204.2 | 390.8 | 1182.5 | 289.9 |
| 20% · 600 s · 20261213 · 200 · A | 1/1 | 1/1 | 94.40 | 20.76 | 204.1 | 412.5 | 990.9 | 258.8 |
| 20% · 600 s · 20261211 · default · B | 1/1 | 1/1 | 94.18 | 20.75 | 203.9 | 397.8 | 916.8 | 299.7 |
| 20% · 600 s · 20261211 · 200 · B | 1/1 | 1/1 | 94.74 | 20.91 | 203.5 | 394.3 | 778.6 | 250.0 |
| 20% · 600 s · 20261213 · default · B | 0/1 | 0/1 | 94.81 | 21.00 | 204.6 | 397.2 | 1008.8 | 335.8 |
| 20% · 600 s · 20261213 · 200 · B | 1/1 | 1/1 | 94.24 | 20.79 | 205.4 | 411.3 | 825.9 | 305.4 |

All 30 ordinary calls passed on the first try. Median draw P99 changed from 406.9 to 405.2 ms against the [previous sample](./chrome-feedback-20261213.md). Median match declined from 94.31% to 93.09% and live draw rate from 20.71 to 20.55 fps. With the same seeds and suite positions, P99 improved in 16/30 calls and match improved in 10/30. Only 11 calls met P99 ≤ 400 ms, four met match ≥ 95%, and three met both, down from six. These results do not show a consistent playback gain. The historical comparison also includes the receiver change and different concurrent loads.

## Which frames ended the longest freezes?

The [per-frame extract](./chrome-control-gaps-20261213.csv) shows the receiver with the longest video gap in each ten-minute call. It includes the two frames on either side and frames published from 500 ms before the last draw until playback resumed. `gap_start_ms` is measured from sample start. Frame timestamps are relative to that last draw. Blank fields denote missing observations through the one-second tail.

- With default priority, `plain13` had a 1,182.5 ms gap. After 320.9 ms the receiver requested a refresh. The next periodic IDR (group 366) was already being encoded when the publisher received that request. It was published 713.9 ms into the gap, took 466.1 ms to reach the receiver and another 2.5 ms to draw.
- With order 200, `final11` had a 1,011.5 ms gap starting at 214,322.8 ms. The receiver requested a refresh 407.3 ms later. The next SFU receipt followed in 36.2 ms. The publisher sent a replacement (group 142), but the receiver had no matching entry. The earlier 6,817-byte IDR (group 141) restored playback. Its local write took 0.2 ms from publication, local close took 1,083.1 ms, receipt took 1,084.7 ms and drawing took another 4.7 ms after receipt. The extra SFU event came after the sample, so the 36.2 ms figure is a local observation excluded from the timing table.
- In `final13` the 990.9 ms gap included a request sent after 3.3 ms. Chrome marked its packet lost after 79.3 ms and sent the byte again after 82.3 ms. The SFU logged receipt after 117.3 ms, all relative to the request. The new IDR (group 70) took 442.1 ms from publication to receipt.
- The repeat at default priority (`std13`) had a 1,008.8 ms gap. Request 29 went out after 8.9 ms. Chrome logged three loss detections and three repeats before the SFU recorded receipt 287.9 ms after the request. The periodic IDR (group 111) had already been published. It took 600.7 ms to reach the receiver, arriving 140.7 ms before the requested IDR (group 112). All eight long calls resumed with a keyframe after their longest gap.

| Frame | Published | Median bytes | Max queued | Max in flight | Write P99 ms | Received | Receipt P99 ms | Receipt ≥ 1 s | Receipt → draw P99 ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| IDR | 6090 | 6765.0 | 0 | 24 | 0.5 | 6087 | 694.3 | 2 | 7.0 |
| Delta | 206049 | 964 | 0 | 24 | 0.5 | 206036 | 505.8 | 87 | 236.7 |

Write and receipt times start at publication. The [media CSV](./chrome-control-media-20261213.csv) pools both directions of all eight long calls by frame type. Each stage uses only frames with both observations. The JavaScript queue is sampled at publication. Writer close is a local WebTransport event. Neither measure identifies where the data waited between browser write and receiver delivery. The next measurement should correlate keyframe packets at the publisher with SFU ingress and egress, then receipt at the subscriber.

## Changes and regression checks

- When a control write fails or the request stream is reset, the browser returns false from `updatePause`. It cannot reopen a retired subscription as a new stream. WebSocket QMUX cancels pending updates on the affected stream only. A local success confirms a write only. No automatic retry was added.
- The receiver keeps up to 128 candidate minimum transit offsets for four seconds. When the oldest minimum expires, another valid observation can take over. This prevents one very late arrival from becoming the baseline merely because it crossed the four-second boundary. The catch-up threshold remains 320 ms. The display and reference deadlines are unchanged.
- The rotation checks ran before sampling and discarded the first authenticated IDR after a key change. All 18 checks resumed drawing within 664.2 ms. The `combo` run captured 26 initial sends, followed by four successful handshake probes in a separate Chrome process.
- The three 60-second baseline calls (`proxy-res`) had 400.5 ms median P99 and 94.62% match. The three send-order trials (`priority-res`) had 377.4 ms and 96.57%. One early baseline NetLog ended prematurely. We retained the call and repeated seed 20261211 separately (`rerun-proxy`). The single initial `probe` and these exploratory calls are excluded from the long comparison.
- Four more pilots ran three 30-second calls each. Requesting a specific next group (`named-res`) reduced forwarded requests to 28 of 46 but had 442.7 ms median P99. A 340 ms catch-up threshold alone (`window-res`), both options (`both-res`) and both with higher priority (`quick-res`) gave 413.3, 436.3 and 433.7 ms. Two 60-second instrumentation checks (`checked-res`, `checkhigh-res`) used the named option and higher priority respectively. These samples did not justify changing group selection or catch-up thresholds.

## How to interpret and reproduce the results

LunaCast `1d3c108` plus local changes ran in local OrbStack Kubernetes on Linux arm64 with [MoonQUIC `56f97a5`](https://github.com/websprit/moonquic/commit/56f97a539d1926e0298ceed78714ca038d4d569c) and server BBR. Google Chrome 159.0.8154.58 on macOS chose its own congestion control. Two WebTransport tabs exchanged synthetic single-layer 720p SFrame video and audio. Random loss applied in both directions from handshake. RTT was 60 ms, jitter 8 ms and reordering 2%. Concurrent calls shared a host. Seeds do not reproduce scheduling.

Ordinary suites R, S and T each ran seeds 20261210–20261214, then 20261209, 20261210 and 20261215–20261217. Each call contributes the lower match, live draw rate and published video payload bitrate and the higher matched publish-to-draw P99. Tables show medians and maximum gaps, including window edges. Matching allows a one-second tail. Playback requires at least 10 video draws and 25 PCM queue admissions per second in live and matched counts with all gaps under one second. Strict success also requires first-attempt opening and end-to-end checks. Audio ends at queue admission. Image quality was not scored.

Chrome NetLog runs only with `--trace-quic`. The local parser filters to the two impaired WebTransport sessions and matches the final byte of each video update on its ordered subscription stream. It verifies the Chrome stream layout and byte counts. `quic_first`, `quic_repeat` and `quic_lost` mark the first packet carrying that byte, another packet carrying it and Chrome's loss detection for a carrying packet. Loss detection can be spurious. This method can miss retransmissions of earlier bytes of a split update. The last leg includes any recovery, ordered delivery and server processing before the SFU event. It is not a one-way network delay estimate.

Times are relative to the sample start and include startup and tail events. NetLog timestamps use whole milliseconds. Small inversions of up to 5 ms against the page clock are clamped to zero for timing summaries only. In 16 host-to-Pod clock checks the absolute offset estimate stayed within 0.61 ms. Each check used the fastest of 12 round trips, with half-trip times up to 0.69 ms. Request and SFU events are paired in order when counts agree. Each timing row has its own denominator. Log hashes in the call CSV identify the original attempts. Raw browser logs are temporary.

In the CSVs, `plain` (A) and `std` (B) used the default order. `final` (A) and `high` (B) used order 200. The suffix is the last two digits of the seed. To reproduce the default in a separate copy, omit `{sendOrder: CONTROL_SEND_ORDER}` in both WebTransport control stream constructors in `web/lunacast_client.js`. Keep media send orders unchanged. Use a new output path per trial.

```sh
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
  --quic-engine moonquic --quic-cc bbr --profile loss20_rtt60_reord2 \
  --netem-seed 20261211 --sample-seconds 600 --require-output \
  --frame-trace frames.csv --group-trace groups.csv --trace-quic
python3 scripts/summarize_chrome_groups.py groups.csv
python3 scripts/summarize_chrome_groups.py \
  docs/benchmarks/chrome-control-events-20261213.csv.gz --call high11-20-600-20261211
```
