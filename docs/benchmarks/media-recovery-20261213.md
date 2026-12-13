# Chrome media recovery on local Kubernetes · 2026-12-13

[简体中文](./media-recovery-20261213.zh-CN.md) · [Chrome trials](./media-chrome-20261213.csv) · [Frame events](./media-events-20261213.csv.gz) · [Native matrix](./media-quic-20261213.md) · [Reproduce](../media-recovery.md) · [Follow-up reference recovery tests](./reference-recovery-20261213.md)

**At 20% loss, 9/10 ten-minute calls passed with the final Adaptive Single Layer preset.** The median slower-direction draw P99 was 359.85 ms. The median lower match rate was 96.85%. The maximum video gap was 1010.4 ms. All ten calls reached at least 96% match. None met the 350 ms P99 target.

The earlier adaptive build passed 10/10 calls with 362.9 ms median P99, 96.54% match and a maximum gap of 982.1 ms. The two ten-call groups used the same seeds but differed in camera start, runtime changes and concurrent load. They do not isolate an individual change. For the effect of the keyframe request, see the paired 180 ms stress runs below.

**The final group had one video gap over a second and no one-second audio queue gaps.** All 268,422 decoded pictures in that group were 360p. On seed 20261218, sender2 published a delta at 406,348.8 ms that took 843.4 ms to reach the receiver and missed decoder input. The following delta arrived just 91.3 ms after its own publication but lacked the preceding reference. The next keyframe took 582.2 ms to arrive. Between draws at 406,476.5 and 407,486.9 ms, 19 frames were published and 17 arrived. The two delays overlap. [Frame timings around the gap](./media-gap-20261213.csv) show the reference dependency but cannot localize the delay to one network hop.

## What the timings show

Two 45-second 720p calls at 20% loss (`media1`, `media2`) produced 115 keyframes. Chrome reported repeated uplink bytes for 97. The SFU built repeated downstream STREAM frames for 98. The SFU forwards fragments as they arrive, so these intervals overlap. The uplink to the final fragment accounted for much of the tail. A later retransmission may follow receipt. Do not sum percentiles.

| Keyframe interval | Pairs | Median ms | P99 ms |
| --- | ---: | ---: | ---: |
| Publish → first uplink packet | 115 | 0 | 70.2 |
| Publish → last SFU ingress fragment | 115 | 226.9 | 546.4 |
| First SFU ingress → first dispatch | 115 | 4 | 13 |
| Last SFU ingress → last dispatch | 115 | 4 | 11 |
| First dispatch → packet construction | 115 | 0 | 1 |
| Last dispatch → receipt | 115 | 39.6 | 246.1 |
| Publish → receipt | 115 | 308 | 607.2 |
| Publish → draw | 101 | 293.8 | 609.7 |

## Resolution and pacing

The 600-second comparisons use seed 20261211. The original ten-call group includes this adaptive call once plus seeds 20261212–20. A second group repeated those seeds from the lobby on the final build. The ten calls shared a host, with starts staggered by about five seconds. All use one camera track, a 1.5 Mbps ceiling, a synthetic 720p source and 24 fps. The adaptive call at seed 20261211 decoded 123 frames at 720p, 93 at 540p and 26,647 at 360p. Reduced bandwidth demand comes with a resolution tradeoff.

| Group | Pass | Match % | Draw FPS | Video kbps | Draw P99 ms | Max gap ms | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 720p | 0/1 | 95.16 | 21.18 | 203.9 | 398.4 | 1028.9 | 40.86 | 0.9911 |
| 360p | 1/1 | 96.73 | 21.77 | 178.5 | 361.8 | 905.4 | 51.51 | 0.9985 |
| adaptive | 1/1 | 96.83 | 21.86 | 178.3 | 357.8 | 711.6 | 51.33 | 0.9986 |
| adaptive × 10 | 10/10 | 96.54 | 21.67 | 178.2 | 362.9 | 982.1 | 51.11 | 0.9984 |
| adaptive-ramp × 10 | 9/10 | 96.85 | 21.82 | 178.5 | 359.9 | 1010.4 | 51.44 | 0.9985 |

The following 30-second calls use the same three seeds per mode at 20% loss (`stable`). Pacing spaces raw captures after a large keyframe according to outstanding WebTransport writes. The ramp starts at 360p with one eighth of the rate ceiling. The original adaptive mode starts at 720p.

| Group | Pass | Match % | Draw FPS | Video kbps | Draw P99 ms | Max gap ms | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 720p | 3/3 | 93.71 | 20.39 | 204.4 | 413.7 | 618.5 | 41.43 | 0.9922 |
| 540p | 3/3 | 96.76 | 21.86 | 180.5 | 376.0 | 445.2 | 39.05 | 0.9941 |
| 360p | 3/3 | 94.68 | 21.33 | 188.6 | 368.1 | 543.2 | 52.79 | 0.9994 |
| adaptive | 3/3 | 95.21 | 21.19 | 181.1 | 371.3 | 624.8 | 47.63 | 0.9980 |
| adaptive + pacing | 3/3 | 96.02 | 20.93 | 183.5 | 361.0 | 624.4 | 47.84 | 0.9982 |
| adaptive-ramp | 3/3 | 95.59 | 21.73 | 179.1 | 368.7 | 541.2 | 51.46 | 0.9984 |

Advancing receiver catch-up from 320 to 270 ms in a separate ramp pilot (`catch0–2`) reduced median draw P99 from 365.1 to 321.2 ms and reduced match from 95.32% to 94.23% versus `ramp*-20`. The earlier catch-up rule was discarded. The meeting lobby offers the ramp explicitly under Video Quality. The default remains 720p simulcast.

## Temporary outages and deadlines

In the 35-second `check` trials, the proxy added a 120 ms blackout every 5 seconds or a 3-second dip to 384 kbps every 10 seconds with a 12,288-byte queue. Both profiles retained 5% random loss. The ramp avoided the first large queue at the dip, at lower delivered resolution. The default 500 ms video subscription deadline was unchanged.

| Group | Pass | Match % | Draw FPS | Video kbps | Draw P99 ms | Max gap ms | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| burst120 · adaptive | 3/3 | 98.75 | 22.63 | 246.6 | 335.6 | 457.6 | 48.88 | 0.9987 |
| burst120 · adaptive-ramp | 3/3 | 99.63 | 22.82 | 186.0 | 298.7 | 363.6 | 52.07 | 0.9989 |
| dip384 · adaptive | 0/3 | 95.11 | 21.14 | 252.2 | 383.5 | 2646.7 | 48.50 | 0.9988 |
| dip384 · adaptive-ramp | 3/3 | 98.87 | 22.60 | 186.8 | 319.0 | 491.7 | 53.03 | 0.9993 |

**A shorter deadline exposed a separate freeze.** With a 180 ms timeout and 20% loss, group 11 from sender2 in `check1-20-both` reached the SFU at 11,693.5 ms. The existing pacer reset the unfinished picture at 11,879.5 ms, before the final fragment at 11,912.5 ms. The receiver drew no new picture for 2,068 ms. During the gap the publisher sent 48 frames. No further deltas from this group could be decoded. The SFU now coalesces requests for the next group on this path, up to one per publication per 500 ms. It retains the requested timeout.

The table compares the same three seeds before (`check`) and after (`post`) the request change. `off` disables optional ranking and delta resets only. `priority` ranks new and retransmitted data. `expire` resets superseded overdue deltas. `both` combines them. One pre-change priority call reconnected. A failed call with measurements still contributes its metrics.

| Group | Pass | Match % | Draw FPS | Video kbps | Draw P99 ms | Max gap ms | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| check · off | 1/3 | 91.73 | 20.23 | 177.6 | 357.2 | 4149.0 | 48.07 | 0.9980 |
| check · priority | 2/3 | 94.35 | 21.39 | 179.1 | 357.3 | 777.5 | 47.83 | 0.9979 |
| check · expire | 2/3 | 90.44 | 20.54 | 179.0 | 370.3 | 2156.0 | 47.74 | 0.9981 |
| check · both | 1/3 | 91.95 | 20.79 | 180.4 | 358.5 | 2068.0 | 48.00 | 0.9981 |
| post · off | 3/3 | 92.98 | 21.23 | 185.1 | 372.4 | 716.2 | 47.44 | 0.9981 |
| post · priority | 2/3 | 91.96 | 20.59 | 184.2 | 366.4 | 1390.8 | 47.70 | 0.9979 |
| post · expire | 3/3 | 92.35 | 20.62 | 181.1 | 364.6 | 752.0 | 48.10 | 0.9980 |
| post · both | 3/3 | 94.25 | 21.06 | 179.0 | 355.2 | 983.0 | 48.13 | 0.9979 |

In the first 12 calls, `expire_ms` marked 54 delta streams and no keyframes. Every reset followed a complete newer keyframe dispatch by the same publisher. The logged ingress-to-reset interval was at least 180 ms for 51 streams and 179 ms for three. The ingress log and scheduling clock are sampled separately. Ordinary queue resets use `drop_ms`. Do not shorten the production timeout on the strength of these trials.

**The 180 ms tests went from 6/12 to 11/12 passes. The maximum gap fell from 4,149 to 1,390.8 ms.** The 12-run median draw P99 moved from 360.1 to 365.5 ms. In [25 observed interrupted keyframes](./media-keyframes-20261213.csv), 24 had a matching next-group enqueue and 23 had one within 10 ms. The first `post2-20-priority` gap spanned four unusable keyframes. Group 6 was requested after group 5 was reset, but repeated timeouts prevented display until group 9. The optional policies stay disabled. The final build also retired 66 explicitly expired deltas with zero keyframes. All 66 had a newer complete dispatch.

| Group | Pass | Match % | Draw FPS | Video kbps | Draw P99 ms | Max gap ms | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Final ramp · 500 ms | 3/3 | 96.23 | 21.69 | 178.4 | 359.7 | 525.9 | 51.44 | 0.9983 |

The final ramp rows use 45-second calls at 20% loss with the normal 500 ms deadline. The 180 ms comparison used adaptive resolution with a 720p start. Both the start and timeout change between these sets.

## Encrypted repair and quality

Each 36-second `fec-` group used adaptive resolution with 20% loss. The encoder reserves part of its bitrate ceiling for the repair track. The percentage is a cap on serialized repair payload bytes relative to admitted video ciphertext. Video kbps excludes parity. QUIC overhead, retransmissions and audio are additional.

| Group | Pass | Match % | Draw FPS | Video kbps | Draw P99 ms | Max gap ms | PSNR dB | SSIM |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0% | 3/3 | 94.68 | 20.97 | 186.4 | 371.7 | 617.0 | 47.97 | 0.9981 |
| 15% | 3/3 | 95.51 | 21.14 | 159.3 | 359.0 | 632.9 | 46.51 | 0.9969 |
| 25% | 3/3 | 96.98 | 21.55 | 150.2 | 367.7 | 512.0 | 45.86 | 0.9956 |

At 15%, 5 of 117 received equations recovered a frame (two keys, three deltas). At 25%, 11 of 124 did (six keys, five deltas). The remainder arrived too late to repair a missing frame. Maximum per-sender lifetime ratios were 13.51% and 14.64%. The two controlled `repaired-` calls withheld a key or a first delta from authentication on both pages. All four were recovered and later originals deduplicated. No invalid repairs were counted in these 11 runs. Neither pilot supports enabling FEC by default.

An early build missed one audio direction in three of six natural-loss FEC calls. Repair publication now waits for acceptance of both local media tracks and authentication of both incoming tracks. Auxiliary events no longer consume video allocation slots. The repeat passed all six FEC calls. The original startup fault was intermittent and its sole cause remains unproven.

## Four servers with the same Chrome clients

Each server used its BBR implementation with the same 30-second adaptive camera workload and seeds 20261209–11. Both tabs used Chrome WebTransport. One MsQuic call at 5% established both connections but failed to decode both media types in time. It remains in the pass denominator. Its missing playback metrics are excluded from medians. The native benchmark uses MoonQUIC clients and measures a different workload.

| Server | Loss | Pass | Match % | FPS | kbps | P99 ms | Video gap ms | Audio gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 5% | 3/3 | 99.02 | 23.50 | 595.7 | 333.9 | 344.3 | 135.3 |
| MsQuic | 5% | 2/3 | 99.16 | 23.65 | 569.1 | 326.2 | 302.1 | 142.7 |
| quiche | 5% | 3/3 | 97.34 | 23.16 | 525.2 | 362.8 | 611.4 | 148.6 |
| picoquic | 5% | 3/3 | 97.76 | 23.26 | 482.9 | 348.7 | 389.8 | 159.6 |
| MoonQUIC | 10% | 3/3 | 98.42 | 23.03 | 253.6 | 336.2 | 399.1 | 181.2 |
| MsQuic | 10% | 3/3 | 97.87 | 22.96 | 247.1 | 358.6 | 416.1 | 172.6 |
| quiche | 10% | 3/3 | 96.86 | 22.53 | 288.2 | 371.0 | 539.9 | 312.6 |
| picoquic | 10% | 3/3 | 97.45 | 22.53 | 232.1 | 384.7 | 819.4 | 383.3 |
| MoonQUIC | 20% | 3/3 | 96.30 | 21.90 | 179.8 | 399.4 | 567.9 | 217.1 |
| MsQuic | 20% | 3/3 | 95.10 | 21.20 | 178.6 | 402.8 | 694.2 | 276.2 |
| quiche | 20% | 3/3 | 88.91 | 19.79 | 176.8 | 404.8 | 791.2 | 228.9 |
| picoquic | 20% | 3/3 | 91.63 | 19.80 | 173.6 | 513.5 | 924.3 | 347.1 |

## Reading and reproducing these runs

LunaCast `362eabe` plus the local changes ran in OrbStack Kubernetes on Linux arm64. Chrome 159.0.8154.58 ran on the host with two real WebTransport sessions, SFrame and a bidirectional UDP proxy. The random profiles add 60 ms RTT, 8 ms jitter and 2% reordering from connection setup. Independent pods, other calls and builds shared one 16-core host. These are unisolated engineering measurements. The camera and loss generators are synthetic. Identical seeds do not imply identical lost video frames.

Playback sampling starts after both pages decode audio and video. Published frames get one second of extra observation for matching. Per call, use the lower directional match, draw FPS, payload rate and quality scores, and the higher directional publish-to-draw P99. Tables give medians of those values. Gaps are maxima. A pass requires both first opens to succeed, at least 10 draws and 25 audio queue admissions per second, gaps below 1 s, successful requested checks and clean exit. Only matched timestamps enter draw P99. Audio enqueue gaps do not measure speaker playback.

PSNR and SSIM compare luma on a 320 × 180 grid at about two samples a second, matched by capture timestamp to decoded output, including reference-only pictures. They cannot measure full-resolution detail, missing frames or perceived quality. Read alongside resolution counts, match and freezes. Frame events cover the publish window. Later observations can continue to the final browser snapshot. The compressed CSV contains only synthetic publisher IDs and numeric timing or frame metadata.

### Trial labels

- `base`, `x` and `media` cover the original server or the timing-only build. The baseline has no saved exit code. `media0` failed the control-stream layout check, so only `media1/2` enter the timing table. `x` compares fixed sizes, adaptive resolution and pacing. `qual0` is a quality probe.

- `q`, `y`, `fec0`, `inject` are early pilots. `fec0` exposed a timing error when FEC won the race. `bursttrace` and `diptrace` requested 180 ms but used 500 ms because the track matcher missed the encrypted suffix. Their historical profile records the requested value. They are excluded from the controlled tables. The runner now checks custom deadlines.

- `long`, `ramp`, `catch` and `c3-` used the transport sources pinned at `7a7e132`, before the event-track classification and keyframe feedback fixes. The ramp and catch-up prototypes were logged as adaptive. `run*-lobby`, `stable`, `check`, `repaired-` and `fec-` used the event fix. `post` and `final-long-` used the keyframe feedback change. The 316 native cases predate it.

For new trials follow the linked runbook. Use `--require-output`, `--frame-trace`, `--measure-quality` and `--quic-cc bbr`. Unless noted, the three seeds are 20261211–13. Add `--media-trace` for deadlines and repairs. The per-call CSV preserves failed attempts. To inspect an individual call from the repository root, run the following command.

```sh
python3 scripts/summarize_chrome_media.py docs/benchmarks/media-events-20261213.csv.gz --call media1
```
