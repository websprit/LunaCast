# Continuity of encrypted two-way Chrome calls (2026-12-12)

[简体中文](./quic-continuity-20261212.zh-CN.md) · [Directional CSV](./quic-continuity-chrome-20261212.csv) · [Previous results](./quic-fanout-20261212.md) · [QUIC build guide](../quic-engines.md)

**At 20% loss the longest gap between video draws in 30-second calls fell from 4,969.2 to 870.6 ms.** Of 15 attempts, 14 reached sampling and all 14 met the audio and video continuity thresholds. The full test including startup and encrypted session checks passed 13 times. Both 60-second extensions passed. At 5% loss the ten-second draw match rate rose from 89.50% to 98.33%, above the earlier 96.22%. Every sampled direction decoded only 1280×720 video.

## Environment and results

Local OrbStack Kubernetes on ARM64 Linux with one SFU worker, MoonQUIC `fa5c895` and BBR. Real Google Chrome 159.0.8154.58 used test cameras and microphones in two-way SFrame calls over WebTransport. The bidirectional UDP proxy applied the specified loss rate, 60 ms RTT, 8 ms jitter and 2% reordering from the handshake onward. Each attempt used a fresh Pod and ephemeral credentials. Concurrent runs shared the host. Packet arrival order can change the loss pattern for the same seed.

| Loss | Sample | Full passes / attempts | Output passes / sampled | Draw match | Video kbps | Draw P99 ms | Longest draw gap ms | Longest audio enqueue gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% | 10 s | 3/3 | 3/3 | 98.33% | 675.8 | 332.8 | 306.4 | 128.4 |
| 5% | 30 s | 1/1 | 1/1 | 98.32% | 587.1 | 329.5 | 324.5 | 124.9 |
| 10% | 30 s | 1/1 | 1/1 | 96.08% | 320.3 | 346.8 | 434.0 | 157.2 |
| 20% | 30 s | 13/15 | 14/14 | 79.52% | 284.0 | 488.4 | 870.6 | 386.4 |
| 20% | 60 s | 2/2 | 2/2 | 83.73% | 284.3 | 481.1 | 803.9 | 253.9 |

For each call take the lower directional draw match and published bitrate and the higher draw P99, then take the median across sampled calls. Draw P99 covers only timestamp-matched frames. Maximum gaps include both sample edges across all directions. Both ends must average at least 25 audio enqueues and ten draws per second in both live and matched counts, with every gap below one second. The one-second tail only matches frames in transit. Audio enqueues cannot confirm physical speaker output.

Both failures used seed 20261210. The first produced complete measurements but sender2 failed the session check. That log did not separate connection attempts and authentication errors, so the trigger is unknown. The second timed out while sender2 awaited the WebTransport handshake, before sampling. An independent repeat passed. All three records are retained. New failure diagnostics distinguish connection counts, paths and encryption counters without logging credentials.

## Investigation and trade-offs

- In one 30-second trace of the previous version, Chrome took up to 3 ms to create a stream and up to 1,639 ms to finish closing its writer. All 32 send slots filled, 27 audio objects queued and camera publication paused for about 1.43 s. That direction had a 1.35 s draw gap. A stall in uplink acknowledgements after a large keyframe was one reproducible cause.
- MoonQUIC reports fresh receive ranges after a recent packet number gap on outgoing media packets. This can give Chrome earlier evidence of loss even when the uplink sends only acknowledgements. Each eligible new high gets at most one report. The feedback respects packet size and ACK delay limits and adds no standalone ACK packets.
- On the first gap the browser allows authenticated SFrame successors with a scheduled presentation time to wait for reference repair. The limits are 320 ms, 12 frames and 512 KiB. Keyframe arrival cannot renew the absolute deadline. References beyond the display budget still cannot reach the canvas.
- Meeting WebTransport and auto modes increase the shared playout clock margin from 60 to 120 ms. Available pictures still draw immediately. At 5% loss draw P99 rose from 289.2 to 332.8 ms, with better draw matching and a shorter maximum gap. Forced WSS retains 60 ms. Perceptual quality was not measured.
- The existing camera bitrate adaptation remains in place. The separate resolution reduction experiments were excluded from this build. Some published frames still went undrawn at 20% loss. These finite samples cannot rule out second-long stalls on other paths.

## Reproduction and regression checks

Prepare the local validation image and tools using the [previous build steps](./quic-loss-20261212.md#reproduction), with submodule revision `fa5c895`. Keep the output check enabled. The full entry point also verifies clean WebTransport, cross-transport conferencing and certificate reload before the impaired call. The 60-second diagnostics ran the two-way call in isolation, skipping prerequisite suites and retaining identical application code, proxy, sampling and assertions.

```sh
python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE \
  --image lunacast:validation-all --quic-engine moonquic --quic-cc bbr \
  --profile loss20_rtt60_reord2 --netem-seed 20261210 --sample-seconds 30 --require-output
```

In the CSV, check5 uses 20261209–20261211. Both check20 and confirm20 use 20261210–20261214. The recheck group uses 20261210 and 20261209. The extra group uses 20261212 at 5% and 10%, then 20261215–20261217 at 20%. The long group uses 20261212 and 20261215. Sampled calls have two directional rows. A startup failure has one row with blank measurements.

The native SFrame regression uses the same three main seeds. On the clean 100-subscriber path all 37,500 frames arrived with median throughput of 992.5 Mbps, including one run at 892.5 Mbps. With ten subscribers and 20% loss all 15,000 frames arrived at a median of 93.8 Mbps and median P99 of 572.1 ms. Neither group had a frame taking a second or more from scheduled publication to receipt.
