# Camera reference recovery in Chrome · 2026-12-13

[简体中文](./reference-recovery-20261213.zh-CN.md) · [Call results](./reference-chrome-20261213.csv) · [Frame counts](./reference-frames-20261213.csv) · [Long gaps](./reference-gaps-20261213.csv) · [Runbook](../media-recovery.md)

**Keep ordinary adaptive video as the default for this comparison.** On the same build, single-object FETCH improved draw match in all ten seed pairs. The median rose from 96.87% to 97.21%. Draw P99 changed little (359.6 to 359.3 ms) and the longest gap increased in nine pairs. Only the ordinary adaptive group passed 10/10 and kept every gap under 800 ms.

Four-frame XOR reached 347.25 ms median P99 in a separate paired comparison. Seven calls fell below 350 ms, none reached 340 ms and image quality fell. FETCH is available by selecting **Adaptive + frame repair** on both ends of an encrypted WebTransport call. XOR and temporal layers remain confined to the test harness.

## Ten-minute calls at 20% loss in each direction

The last two rows compare ordinary adaptive video (`plain`) with the opt-in `adaptive-repair` setting (`exact`). The preceding pair compares on-demand repair (`fetch`) with four-frame XOR at a 25% budget (`parity`). The first three rows are earlier measurements. See the build and host load notes below.

| Group | Strict pass | Output pass | Draw match % | Live fps | Video kbps | Draw P99 ms | Longest gap ms | Calls <350 ms P99 | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| control | 8/10 | 9 | 96.605 | 21.75 | 178.4 | 361.45 | 1075.1 | 0 | 51.41 | 0.9984 |
| repair | 7/10 | 8 | 96.695 | 21.54 | 176.9 | 364.7 | 579936.8 | 0 | 51.43 | 0.9985 |
| fec | 10/10 | 10 | 97.78 | 21.76 | 144.4 | 350.45 | 880.5 | 4 | 47.63 | 0.9958 |
| fetch | 9/10 | 9 | 97.215 | 21.87 | 178.05 | 359.4 | 1118.3 | 0 | 51.63 | 0.9985 |
| parity | 10/10 | 10 | 97.95 | 21.88 | 144.9 | 347.25 | 943.4 | 7 | 47.68 | 0.9958 |
| plain | 10/10 | 10 | 96.87 | 21.84 | 178.4 | 359.6 | 797.5 | 0 | 51.58 | 0.9986 |
| exact | 9/10 | 9 | 97.21 | 21.89 | 178.15 | 359.3 | 1054.3 | 0 | 51.7 | 0.9986 |

Each call uses the lower of the two directions for draw match, live frame rate, video payload bitrate, PSNR and SSIM, and the higher for P99 and gaps. Cells show medians across calls with measurements including failures, except for counts and the single longest video gap. A median of P99 values is not a pooled percentile. All decoded pictures in these groups were 360p.

Output requires both live and matched rates of at least 10 canvas draws and 25 audio enqueues per second in each direction, with no gap of one second or longer including sample boundaries. Strict success also requires both first WebTransport attempts to succeed, valid authenticated playback, the requested experiment checks and all end-to-end checks. A call can pass and exceed the 350 ms target.

## Did later pictures arrive in time to draw?

| Group | Published | Drawn | Drew after 350 ms | Of those, available by 350 ms | Recovered | Decoded before original | Drawn before original | Later deltas drawn before original | Quality samples / references |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| control | 270,268 | 261,584 | 3,842 | 1,727 | 0 | 0 | 0 | 0 | 23,269 / 23,496 |
| repair | 242,137 | 234,422 | 4,088 | 1,638 | 1,184 | 1,160 | 849 | 5,136 | 21,017 / 21,193 |
| fec | 267,577 | 262,005 | 2,478 | 1,009 | 16,006 | 15,257 | 15,070 | 31,488 | 23,278 / 23,474 |
| fetch | 270,396 | 263,197 | 3,573 | 1,491 | 1,294 | 1,271 | 949 | 5,819 | 23,301 / 23,482 |
| parity | 268,544 | 263,285 | 2,246 | 940 | 16,016 | 15,249 | 15,080 | 30,967 | 23,312 / 23,480 |
| plain | 270,717 | 262,736 | 3,612 | 1,686 | 0 | 0 | 0 | 0 | 23,282 / 23,505 |
| exact | 270,526 | 263,291 | 3,501 | 1,446 | 1,275 | 1,245 | 939 | 5,612 | 23,307 / 23,485 |

These are totals for both directions in the frame traces. A recovered picture must pass authentication. We count earlier decoding and drawing only when the original arrival time was recorded. A subsequent delta counts once if drawn after a recovered reference decoded and before its original arrived, within the same group. This measures useful progress while the original was still in flight. It cannot tell us how many freezes would otherwise have occurred. Page counters include activity outside the trace window.

In `exact`, the receivers issued 11,603 requests and received 11,378 replies. The median payload cost was 4.068%. The traces show 1,245 recovered pictures decoded ahead of their originals and 5,612 subsequent draws in those intervals. The median paired change in match was +0.26 percentage points. P99 improved in five pairs and worsened in five. The median paired change in longest gap was +62.2 ms. All 40 endpoints in this comparison connected on their first attempt. Neither group had a one-second audio gap.

In [`exact6`](./reference-gaps-20261213.csv), 8 of 11 pictures published during the 1,054.3 ms pause arrived before playback resumed. An 879-byte reference published just before the pause took 853.6 ms to arrive and missed decoder input. Its immediate successor arrived in 139.8 ms. The first replacement IDR took 699.9 ms. A later IDR arrived in 199.5 ms and resumed playback first. No earlier authenticated copy of the missing reference appears in the trace. The next test should measure the cost of protecting IDRs and whether redundant requests compete with those pictures when writes pile up.

Between `fetch` and `parity`, XOR had lower P99 in every matched seed. The median of the per-call P99s fell by 12.15 ms and draw match rose by 0.735 percentage points. Median video bitrate fell from 178.05 to 144.9 kbps and PSNR from 51.63 to 47.68 dB. The encoder reserves bandwidth by multiplying its target by 100/125. The median maximum sender parity cost was 24.994% (serialized events including Base64 divided by admitted video bytes over the session). The median FETCH reply cost was 4.058% (received reply payload divided by authenticated original camera bytes across receivers). Neither ratio includes transport headers or retransmissions.

In [`fetch7`](./reference-gaps-20261213.csv), the previous canvas draw was at 289,781.5 ms. A 3,779-byte IDR published at 289,753.3 ms arrived at 290,898.8 ms and drew 1 ms later. Of ten pictures published during this 1,118.3 ms gap, just two arrived within it. The next IDR was published with 24 writes in flight. This differs from the earlier 17-of-19 case. A missing delta can be fetched, but neither exact delta FETCH nor the four-delta equation covers this keyframe. Frame traces cannot locate the slow hop.

## Recovery after delaying one picture

Each side of an encrypted call delayed one P5 with 1% loss in each direction and 30 ms RTT. The [individual timings](./reference-injection-20261213.csv) below start at P5 publication.

| Trial | Injection | SFU or repair outcome | P5 draw ms | P6 draw ms |
| --- | --- | --- | ---: | ---: |
| `p55` | Hold for 843 ms after browser receipt | 2 cache hits | 210.4 / 223.1 | 211.0 / 223.4 |
| `p56` | Hold for 843 ms before WebTransport submission | 2 upstream requests | 261.6 / 268.8 | 262.1 / 269.3 |
| `p57` | Hold before authentication for four-frame XOR | 3 holds, 2 repairs, 1 timeout | 44.1 / 59.5 | 74.0 / 81.1 |
| `p58` | Receiver hold for 843 ms after timer fixes | 2 cache hits | 216.8 / 253.1 | 217.3 / 253.6 |
| `p59` | Publisher hold for 843 ms after timer fixes | 2 upstream requests | 255.8 / 262.5 | 256.4 / 262.9 |

In `p59` the originals arrived at 882.4 and 886.1 ms. Both receivers had already drawn P6 and discarded the identical originals. The `p57` timings cover the two successful repairs only. The first hold on sender2 group 2 expired after about 1,201 ms. Neither P5 nor P6 was drawn. A call can pass the injection check after an earlier failed attempt.

[One publisher and three receivers](./reference-fanout-20261213.csv) used direct WebTransport and four Chrome pages. The test delayed the original uplink by 843 ms and the upstream reply stream by about 60 ms so requests overlapped. Runs 1–4 and 6 each had one upstream request, two joins and three replies. Run 5 failed when the probe omitted the key ID from the authentication callback and the first receiver could not deduplicate the original. After fixing the probe, the three receivers in run 6 decoded P5 at 266.0, 266.0 and 265.9 ms, drew P6 at 266.7, 266.9 and 267.2 ms and dismissed the original at 859.0–859.5 ms. The SFU counts repeat for each viewer within a run. This direct injection establishes the order of events. It cannot predict random-loss tails.

## Failures and tradeoffs

- Baseline `control3` had a 1075.1 ms video gap. `control4` needed a second opening. The 1010.4 ms freeze in the [earlier report](./media-recovery-20261213.md) belongs to another measurement.
- In the initial long runs, `repair4` stalled for 1483.2 ms. A receiver disconnected about 20.7 seconds into `repair7`. Its longest gap includes the rest of the sample. The log lacked a close code and the cause remains unconfirmed. `repair8` had one authentication failure. P1 arrived 481.2 ms before the keyframe. Replaying this sequence reproduced eviction after authentication followed by a replay rejection on FETCH. Repair mode now keeps early deltas within the existing 600 ms reference limit and avoids fetching authenticated objects again. Display and replay rules are unchanged.
- In 60-second pilots, the 100 ms trigger in `compare0–2` had lower median P99 than 60 ms in `compare6–8` (355.6 / 362.2 ms) and lower reply overhead (about 3.9% / 5.0%). Early refresh trials `compare5` and `escalate` lack complete reports and count as failures. `finalearly` issued 15 targeted requests with 365.5 ms P99.
- Early builds had authentication failures in `window0` and `window3`. The fix tracks authenticated copies separately per object. All three 55-second pilots `layer6–8` passed with 347.4 ms median P99. Four-frame XOR starts at P2. It can recover one missing picture if the equation and other three pictures arrive. Reserving space for parity lowers the video bitrate.
- Static bandwidth estimates in `temporalPilot` yielded only 18.07% matched draws. With measured layer rates, 45-second `finalscal2` and `finalscal3` reached 92.96% and 91.77% with P99 of 378.2 and 349.7 ms. Temporal layers remain experimental.
- `finalshort0–3` covered 5% loss, 10% loss, periodic 384 kbps dips and periodic 120 ms outages respectively. All passed with draw P99 of 324.5, 315.5, 347.7 and 303.3 ms. Each profile had one 35-second run.

## Separate 100-subscriber native test

[All 14 attempts](./reference-native-20261213.csv) used 3,000 encrypted frames at 10 Mbps per subscriber with 60 ms RTT, 8 ms jitter and 2% reordering. The seven runs overlapping Chrome on `1576f0d` timed out or lost a subscriber. UDP receive buffer errors increased by 33 to 895,850 per run. Failed trials have blank delivery and latency fields. Repeating those seeds alone on `7a88fae` gave full authenticated delivery in every run. The build and load both changed. The isolated run does not establish the cause of the earlier failures.

| Loss | Runs | Received / expected | P99 range ms | Worst subscriber P99 ms | Maximum ms | ≥1 s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% | 3 | 900,000 / 900,000 | 345–365 | 400 | 798 | 0 |
| 8% | 2 | 600,000 / 600,000 | 376–400 | 445 | 720 | 0 |
| 10% | 2 | 600,000 / 600,000 | 419–421 | 451 | 761 | 0 |

These intervals run from scheduled publication to native receipt, with six relay workers and five receiver processes for 5% loss or ten for 8% and 10%. The isolated 5% runs still showed UDP buffer errors. The earlier standard matrix delivered all frames in 36/36 cells and the loss/RTT sweep in 16/16. These suites do not measure canvas output.

## Measurement and reproduction

These are two-way Chrome 159.0.8154.58 calls on local OrbStack Kubernetes, Linux arm64, with SFrame, WebTransport, MoonQUIC BBR on the server and the adaptive 360p start. A synthetic 720p camera captures at 24 fps. The proxy applies independent 20% loss in each direction, 60 ms RTT, 8 ms jitter and 2% extra reordering from setup. We measured the time between publication and a canvas draw, excluding capture, display buffering and devices. PSNR and SSIM use a 320 × 180 grid. See the [runbook](../media-recovery.md) for setup and the output checks.

- `control0–9` used a clean export of LunaCast `099affe` and MoonQUIC `7a7e132`. The earlier `repair` and `fec` batches used MoonQUIC `1576f0d` and priority scheduling. They overlapped other build, cluster or native benchmark work. The initial FETCH runs preceded the control FIN, grant and replay fixes. The XOR batch used the later SFU.
- `fetch0–9` and `parity0–9` used [MoonQUIC `7a88fae`](https://github.com/websprit/moonquic/commit/7a88fae53d953cf0b96d1c8f4a7c6ae1dd19a71a), with the optional media policy off as in the baseline. Each batch ran five pairs with starts spaced about 5.2 s apart, alternating which variant started first. Seeds are 20261211 through 20261220. The native suite had finished. These two variants share host load more closely than the earlier controls. A seed fixes the random number sequence, while timing, traffic and packet order vary.
- `plain0–9` and `exact0–9` compared adaptive video with and without FETCH on the same image, using the same MoonQUIC pin, seeds, spacing and alternating order as the preceding pair. This build corrected refresh and hold timers for early deltas, released requests on unsubscribe, separated copies by key ID and bounded outstanding SFU replies. No native stress test was running.
- All other rows are short pilots or injection checks. `base` used the original server. `cacheOld` tested the new receiver against that server. `compare`, `window` and `layer` are development builds. `p50–52`, `short`, `scal` and `early` used the revised SFU. `p53–54` used intermediate MoonQUIC `61e00db`, which failed native reserved-stream integration tests and was superseded. `p55–59` and `final*` use the final pin. Fan-out runs 1–6 span the initial, revised, intermediate and both final builds.
- To reproduce the final pair and try XOR, run the following commands after defining `media_trial` in the runbook. Change the seed and label for each repetition. Preserve each log and exit code. Running sequentially changes host load.

```sh
media_trial plain7 loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --sample-seconds 600 --measure-quality --frame-trace "$OUT/plain7.csv"
media_trial exact7 loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --sample-seconds 600 --measure-quality --frame-trace "$OUT/exact7.csv" --repair-ms 100
media_trial parity7 loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --sample-seconds 600 --measure-quality --frame-trace "$OUT/parity7.csv" \
  --camera-fec-window 4 --camera-fec-pct 25
python3 scripts/summarize_chrome_trials.py --csv "$OUT/reference.csv" "$OUT"/*.log
python3 scripts/summarize_chrome_media.py --frames "$OUT"/plain*.csv
python3 scripts/summarize_chrome_media.py --frames "$OUT"/exact*.csv
python3 scripts/summarize_chrome_media.py --frames "$OUT"/parity*.csv
```
