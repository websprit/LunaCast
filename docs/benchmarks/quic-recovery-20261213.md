# Chrome video recovery (2026-12-13)

[简体中文](./quic-recovery-20261213.zh-CN.md) · [Subsequent playout and key rotation tests](./chrome-playout-20261213.md) · [Per-call data](./quic-recovery-20261213.csv) · [SFU pauses](./quic-recovery-pauses-20261213.csv) · [Direct handshakes](./quic-recovery-handshakes-20261213.csv) · [Performance guide](../performance.md)

**At 20% loss, all 30 short calls and the ten-minute call passed without a draw gap of one second or longer.** In the 30-second set, median draw P99 was 456.5 ms and median draw match was 93.13%. Both fell short of the targets of at most 400 ms and at least 95%, respectively.

## Baseline before playout changes

| Run | Strict | Playback | Draw match % | Live fps | Video kbps | Draw P99 ms | Video gap max ms | Audio gap max ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% · 30 s | 1/1 | 1/1 | 99.44 | 23.73 | 391.5 | 359.2 | 373.2 | 190.1 |
| 10% · 30 s | 1/1 | 1/1 | 97.03 | 23.00 | 295.5 | 408.3 | 560.5 | 170.8 |
| 20% · 30 s | 30/30 | 30/30 | 93.13 | 20.55 | 252.0 | 456.5 | 866.6 | 320.4 |
| 20% · 600 s | 1/1 | 1/1 | 93.27 | 20.44 | 253.0 | 456.5 | 878.3 | 273.2 |

These tests used LunaCast `1d3c108` with the recovery changes in this stage. A single-process SFU ran inside a Linux arm64 Pod on local OrbStack Kubernetes with [MoonQUIC `56f97a5`](https://github.com/websprit/moonquic/commit/56f97a539d1926e0298ceed78714ca038d4d569c) and BBR. Headless Google Chrome 159.0.8154.58 on the Mac selected its own congestion controller. Two tabs published SFrame-encrypted single-layer synthetic 720p video and audio to each other over WebTransport. Both directions had random packet loss, 60 ms RTT, 8 ms jitter and 2% reordering from the handshake onward.

Six suites of five calls (`G1` through `I2`) produced the 30-second result. 60/60 endpoints opened on the first attempt. Each suite ending in 1 used seeds 20261210–20261214. Those ending in 2 used 20261209, 20261210 and 20261215–20261217. Long calls and the 5% and 10% checks used 20261213. Frame tracing was on for the G–I ten-minute call and off for regular short calls.

Sampling starts once each tab has decoded at least two frames of each media type. Each call contributes the lower draw match, live draw rate and published video payload bitrate, and the higher matched publish-to-draw P99 across the two directions. The table reports medians of those four values and maximum gaps across all directions. Matching uses source timestamps and counts every publish call in the live window, with a one-second tail for arrival. Live counts exclude the tail. Gaps include the sample boundaries. Each receiver must average at least ten draws and 25 audio queue admissions per second in both live and matched counts, with all gaps under one second. Audio measurement ends at queue admission. Strict success also requires a single opening, uninterrupted encryption and the full end-to-end checks.

Builds and other tests shared the host. Up to 9 test processes overlapped. Packet timings can differ even for identical seeds. Stages are reported separately and include failures. The original build also passed the playback check during the measured windows of three ordinary and six instrumented calls. One long call and one check per lower loss rate provide limited evidence.

## Ten-minute frame trace

| Receiver | Published | Admitted | Received | Drawn | Peak queued | Peak active | Publish to write | Publish to receipt | Receipt to decoder input | Decoder input to draw |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| sender1 | 13148 | 13148 | 13148 | 12263 | 0 | 23 | 0.5 | 574.2 | 294.5 | 18.3 |
| sender2 | 13162 | 13162 | 13162 | 12310 | 0 | 24 | 0.5 | 571.4 | 299.2 | 17.4 |

All 26,310 published frames arrived by the end of the drain. Of these, 521 never reached the decoder and 1,216 were decoded without being drawn. The 449 frames marked late on arrival are part of those 1,737 undrawn frames. Reference waits and display deadlines warrant further investigation.

The last four columns are independent P99s in ms over rows with both timestamps. They cannot be added. Queue depth and active streams are sampled before each video submission. Write completion is local to WebTransport. Publish to receipt includes both network legs and SFU processing, including frames received but never decoded. Receipt to decoder input includes authentication and reordering.

## Pause diagnosis and controlled reproduction

Before the measured window, a diagnostic build of the original policy recorded video pauses lasting 3,075, 6,100 and 12,101 ms. In one case the budget recovered from 196,738 to 802,484 bps in the next tick but the allocator waited for the upgrade cooldown. The two long gaps in the [earlier trials](./quic-tail-20261212.md) lack corresponding SFU logs, so their individual causes remain unknown.

Temporary test images set a single pacing sample to 173 kbps on the 65th eligible scheduling tick per BBR receiver with a 64 kbps audio reservation and one video track. Both sides of this comparison used the G–I browser code, frame tracing, 20% loss and 15-second samples with seeds 20261213 and 20261211. The table covers only `refresh-dip` and `refresh-dipfinal`. Production code contains no injection logic.

| Run | Strict | Playback | Draw match % | Live fps | Video kbps | Draw P99 ms | Video gap max ms | Audio gap max ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Original allocator | 0/2 | 0/2 | 53.11 | 9.93 | 231.3 | 577.8 | 6814.6 | 230.4 |
| Current allocator | 2/2 | 2/2 | 87.22 | 18.86 | 257.7 | 550.6 | 766.2 | 218.6 |

In this comparison the original allocator resumed forwarding in 3048–6087 ms and the current one in 211–219 ms. It checks funding on two consecutive ticks for the same group and track, accounting for audio, JWT limits, PTO and window usage. Only the base layer can resume early. Higher layers retain their cooldown. See the [architecture](../architecture.md). In the pause CSV a negative offset indicates a pause before sampling, and a blank duration means the trace ended before a resumption was seen.

## Development builds and other checks

| Run | Strict | Playback | Draw match % | Live fps | Video kbps | Draw P99 ms | Video gap max ms | Audio gap max ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| A–C · 30 s | 30/30 | 30/30 | 93.40 | 20.43 | 254.1 | 455.7 | 957.7 | 309.3 |
| A–C · 600 s | 0/1 | 0/1 | 93.65 | 20.55 | 252.4 | 457.7 | 1098.4 | 280.9 |
| D–F · 30 s | 29/30 | 29/30 | 93.07 | 20.41 | 251.6 | 463.3 | 1009.1 | 341.2 |
| D–F · 600 s | 0/1 | 0/1 | 93.61 | 20.54 | 252.6 | 470.9 | 1059.5 | 301.1 |

A–C added early base recovery and counted media waiting for control writes. D–F also isolated recovery samples across track changes. Each stage repeated the same ten seed positions three times. The A–C long call had a 1,098.4 ms draw gap at 353.9 s with 13 publish calls, 14 received frames and one decoder output. D–F failures were E1/20261210 (1009.1 ms) (short) and finalsoak/20261213 (1059.5 ms) (long). The G–I build also requests a keyframe during sustained reference repair and bounds the event timeline queue. Ordinary calls do not isolate the effect of individual changes.

On the A–C server, seeds 20261210–20261217 each ran 16 batches of four direct WebTransport openings. Each had eight seconds, one attempt and no MOQT SETUP. All 512 were ready. The median was 470.5 ms, nearest-rank P95 was 1,484 ms, P99 was 2,899 ms and the maximum was 4,462 ms. The five-second call before each seed’s batches appears under `direct`. The CSV also retains the original `baseline`, instrumented `probe-results`, development comparisons `controlled-*` and `trace-*`, queue check `timeline`, and each stage’s low-loss checks and long calls.

## Reproduction

Prepare a namespace and current validation image as described in the [local Kubernetes guide](../performance.md). Run the regular 30-second check below. For the long call use 600 seconds and add `--frame-trace frames.csv`. The two MoonBit commands exercise a deterministic single-sample dip.

```sh
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
  --quic-engine moonquic --quic-cc bbr --profile loss20_rtt60_reord2 \
  --netem-seed 20261213 --sample-seconds 30 --require-output
moon test --target native sfu/base_recovery_test.mbt
moon test --target native server/sfu_schedule_wbtest.mbt
```
