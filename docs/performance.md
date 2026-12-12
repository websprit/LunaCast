# LunaCast Performance Characteristics & Benchmarks

English | [简体中文](./performance.zh-CN.md)

This document summarizes LunaCast's measured performance across microbenchmarks, single-core encrypted UDP transport, multi-worker Kubernetes deployments, and real-browser video conferencing workloads, along with the underlying optimization architecture and production tuning guidelines.

---

<a id="quic-engines"></a>

## Chrome drawing and latency with 100 subscribers (2026-12-12)

**Across 30 thirty-second calls at 20% loss, median draw P99 fell from 531.7 to 468.1 ms and match rate fell from 95.61% to 92.69%.** The final build used [MoonQUIC `56f97a5`](https://github.com/websprit/moonquic/pull/1). Live fps fell from 21.06 to 20.28. Of 30 calls, 28 passed and two had draw gaps over three seconds. Direct connections succeeded in 511/512 probes. A single worker still showed multi-second delays under contention.

[Measurements, failures and reproduction](./benchmarks/quic-tail-20261212.md)

## Chrome handshakes and draws at 20% loss (2026-12-12)

[Measurements and reproduction](./benchmarks/quic-stable-20261212.md) · [Directional CSV](./benchmarks/quic-stable-chrome-20261212.csv) · [Handshake CSV](./benchmarks/quic-stable-handshakes-20261212.csv)

MoonQUIC `219a78b` with browser changes improved the median 720p draw match from 79.52% to 95.61%. Draw P99 rose from 488.4 to 531.7 ms. All 15 thirty-second calls met the output gates, 14 passed the strict checks and one needed a retry. The independent SDK test opened 256/256 connections.

## Sustained Chrome playback under loss (2026-12-12)

[Trials and reproduction](./benchmarks/quic-continuity-20261212.md) · [Chrome CSV](./benchmarks/quic-continuity-chrome-20261212.csv)

MoonQUIC `fa5c895` passed 13 of 15 full 30-second calls at 20% loss. All 14 sampled calls had audio and video gaps below a second. At 5% loss, 720p draw matching recovered to 98.33%. The earlier builds remain below for comparison.

## Single-worker fan-out, setup and playback recovery (2026-12-12)

[Updated results and limits](./benchmarks/quic-fanout-20261212.md) · [Native trials](./benchmarks/quic-fanout-20261212.csv) · [Chrome measurements](./benchmarks/quic-fanout-chrome-20261212.csv)

One worker exceeded 950 Mbps in the clean 100-subscriber SFrame test with [Linux 1-RTT acceleration](./quic-engines.md). The offered aggregate load was capped at 1 Gbps. Unsharded runs distinguish early Initial restarts before handshake keys (`initial_restarts`) from full subscriber reconnects before subscription (`setup_retries`). Chrome lowers camera bitrate under pressure. Video gaps above one second persist at 20% loss. The earlier same-day report below provides the baseline.

## Four-engine loss and full performance results (2026-12-12)

[Four-engine report](./benchmarks/quic-loss-20261212.md) · [Native CSV](./benchmarks/quic-loss-20261212.csv) · [Chrome CSV](./benchmarks/quic-loss-chrome-20261212.csv)

At 10% loss with ten subscribers, MoonQUIC and picoquic delivered all 15,000 frames each. Their median P99s were 377 ms and 742 ms. At 20% loss, none of the four engines passed the Chrome output check in three attempts. For the clean 100-subscriber test MsQuic reached 994 Mbps. The report separates setup failures from media results and includes the complete 36-cell and 16-cell suites for every engine. Earlier comparisons below used different trial lengths or builds.

## BBR recovery on public QUIC endpoints (2026-12-12)

[Native trials](./benchmarks/quic-recovery-20261212.csv) · [Chrome output by direction](./benchmarks/quic-recovery-chrome-20261212.csv) · [Controller and build details](./quic-engines.md)

Use **MoonQUIC** as the loss reference and **MsQuic** as the concurrency reference. The following comparison reran the `0ba80b6` build and the updated adapters in local OrbStack Kubernetes on ARM64. The server uses a single worker. Clients use MoonQUIC BBR and SFrame over reliable streams, with 25,000-byte frames at 50 fps (10 Mbps). Both server builds select BBR explicitly. This includes a controller change to BBR1L on picoquic.

### Ten subscribers under loss

A bidirectional proxy applied 5% loss, 60 ms RTT, 8 ms jitter and 2% reordering. Each short trial published 125 frames. Delivery sums three seeds (20261209–20261211). P99 is the median of the three trial P99s from actual write to receipt, counting received frames only. Worst is the largest individual subscriber P99 across those trials.

| Engine | Frames before → after | P99 before → after (ms) | Worst before → after (ms) |
| --- | ---: | ---: | ---: |
| MoonQUIC | 3,750 → 3,750 | 336 → 322 | 397 → 370 |
| quiche | 3,750 → 3,750 | 1,950 → 600 | 2,673 → 825 |
| picoquic | 2,045 → 3,750 | 2,590 → 327 | 2,762 → 359 |

picoquic recorded 23,496 pacer drops before the change and zero after it. These counters count queue events, which can exceed frame counts. One subscriber retried its handshake in the updated short tests. With 500 frames and the same unsharded setup, the updated quiche and picoquic delivered all 15,000 frames each. Median P99 was 760 and 326 ms respectively.

### Checking individual frames against one second

Two receiver processes shared the ten subscribers. The stricter measurement starts at the scheduled publication time and includes publisher backlog. Each updated run delivered 5,000 frames. The 5% rows combine the same three seeds. The 8% rows cover seed 20261209 only. The last two columns measure the maximum across all samples and the count at or above one second.

| Loss | Engine | Write-to-receipt P99 (ms) | Worst subscriber P99 (ms) | Scheduled max (ms) | ≥1 s / frames |
| --- | --- | ---: | ---: | ---: | ---: |
| 5% | MoonQUIC | 299 | 344 | 614 | 0 / 15,000 |
| 5% | quiche | 718 | 1,029 | 1,068 | 13 / 15,000 |
| 5% | picoquic | 332 | 505 | 681 | 0 / 15,000 |
| 8% | MoonQUIC | 345 | 357 | 581 | 0 / 5,000 |
| 8% | quiche | 1,297 | 1,601 | 1,801 | 126 / 5,000 |
| 8% | picoquic | 474 | 666 | 825 | 0 / 5,000 |

At 5% loss all 13 slow samples occurred after frame 200. At 8%, frames 101–300 accounted for 113 of the 126 slow samples. A short startup test can miss the largest delays.

The updated quiche failed the subsecond check on two of three 5% runs and the 8% run. All four earlier quiche runs timed out waiting for a receiver, leaving delivery and latency unknown. For a repeatable check, run the following in a validation Pod with all plugins and change the engine, seed or profile as needed.

```sh
NETEM_ENGINE=quiche NETEM_SERVER_CC=bbr NETEM_CC=bbr PROFILE=loss5_rtt60_reord2 \
  SUBS=10 NETEM_SHARDS=2 MBPS=10 SFRAME=1 NETEM_FRAMES=500 SEED=20261209 \
  REQUIRE_FULL_DELIVERY=1 REQUIRE_SUBSECOND=1 OUT_JSON=/tmp/tail.json ./scripts/bench_netem_matrix.sh
```

### 100 subscribers without injected impairment

Five receiver processes shared one relay. Each updated engine delivered 37,500/37,500 frames over three trials of 125 frames, with no scheduled latency reaching one second. Aggregate receive goodput excludes subscription setup. The offered load was 1 Gbps. Similar results near that ceiling cannot establish peak capacity.

| Engine | Complete before → after | Median Mbps before → after | P99 before → after (ms) | Updated UDP receive-buffer errors |
| --- | ---: | ---: | ---: | ---: |
| MsQuic | 3/3 → 3/3 | 996.4 → 996.4 | 42 → 46 | 0 |
| quiche | 3/3 → 3/3 | 998.4 → 996.8 | 35 → 33 | 164 |
| picoquic | 2/3 → 3/3 | 805.0 → 990.9 | 135 → 42 | 0 |

One earlier picoquic trial timed out. Only its two completed runs contribute to the earlier medians. UDP error counts cover the Pod network namespace. They cannot be assigned to a particular socket.

### Google Chrome 159 and WebTransport

All 11 runs passed the WebTransport, MOQT, Wasm-GC, WSS meeting and SFrame output checks. Each profile had one 10-second sample per build and engine after decoding began, plus a one-second tail. Values below use the slower direction for each metric, in milliseconds. Audio ends at queue admission and video at canvas draw. No output gap reached one second. Only matched frames contribute to P99. The lowest updated video match rate was 85.77%, so these samples cannot demonstrate full delivery or rule out rare stalls.

| Loss | Engine | Audio P99 | Video P99 | Max audio / video gap after |
| --- | --- | ---: | ---: | ---: |
| 5% | MoonQUIC | 165.5 → 162.5 | 333.0 → 333.0 | 121.1 / 426.3 |
| 5% | MsQuic | 154.7 → 165.2 | 327.8 → 370.3 | 139.4 / 444.4 |
| 5% | quiche | 155.9 → 159.7 | 426.3 → 322.4 | 127.7 / 340.6 |
| 5% | picoquic | 168.8 → 172.3 | 365.0 → 378.7 | 140.5 / 329.5 |
| 8% | MoonQUIC | 174.4 | 343.0 | 138.3 / 356.8 |
| 8% | quiche | 172.0 | 426.2 | 180.6 / 463.1 |
| 8% | picoquic | 174.9 | 439.3 | 164.6 / 475.0 |

Arrows compare the two builds. The 8% Chrome results cover the updated build only. The small changes on the reference engines illustrate run-to-run variability. The native improvements on picoquic did not translate to a lower video P99 in this Chrome sample.

## Initial public QUIC comparison before recovery tuning (2026-12-12)

[Per-trial native CSV](./benchmarks/quic-engines-20261212.csv) · [Chrome results by direction](./benchmarks/quic-chrome-20261212.csv)

**Selection**　For this lossy ten-subscriber workload choose MoonQUIC with explicit BBR. Under 5% loss, it delivered 3,750/3,750 frames with a median end-to-end P99 of 318 ms and a worst subscriber P99 of 364 ms across three runs. MsQuic BBR also delivered every frame at P99 1,492 ms. With no injected impairment, quiche and MsQuic approached 1 Gbps aggregate receive goodput on one worker serving 100 subscribers. Keep MoonQUIC for multi-worker CID dispatch or eBPF. See [build and configuration](./quic-engines.md).

**Conditions**　Linux ARM64 Pod on local OrbStack Kubernetes, 16 visible logical CPUs, no CFS quota. Each cell restarted one release relay. The publisher and subscribers always used MoonQUIC BBR. Each SFrame source sent 125 frames of 25,000 bytes at 50 fps, targeting 10 Mbps. A bidirectional UDP proxy applied the impairments. Seeds were 20261209, 20261210 and 20261211 with rotated engine order. The results cover each complete adapter, including differences in BBR implementation, flow-control windows, pacing, TLS and threading. Short runs and scheduling on a shared host introduce noise.

**Reading the tables**　Delivery aggregates unique authenticated frames across three trials. The other columns show medians of per-trial measurements, except Worst, the highest individual subscriber P99 across the three trials. Latencies are in milliseconds. First is P50 from publishing start to first receipt. End-to-end time begins at actual write. Sched P99 starts at the nominal 50 fps schedule and includes publisher backlog. Latency percentiles only cover received frames. RX Mbps divides aggregate payload by total elapsed time including subscription setup and up to 8 seconds of receive tail. CPU is cumulative server process CPU time across threads. RSS is an end-of-test snapshot.

**Completeness**　Run `moon run scripts/compare_quic_engines.mbtx -- /tmp/new-results`. Of 72 cells, 53 delivered every frame and 19 fell short, so strict validation exited nonzero. The total was 63,042/76,500 frames with zero authentication errors, early subscriber closes or UDP receive-buffer error increments. Under 5% loss with BBR, MsQuic retried five handshakes, quiche received 1,212/1,250 frames in one run, and picoquic received 671, 659 and 650 respectively. All default controllers missed frames under that load. Read latency together with delivery.

### BBR, 10 subscribers, 5% loss, 60 ms RTT, 8 ms jitter, 2% reordering

| Engine | CC | Full runs | Delivery | Sent Mbps | RX Mbps | First | P50 / P95 / P99 | Worst | Sched P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.99 | 47.6 | 236 | 180 / 287 / 318 | 364 | 468 | 740 | 11.1 |
| MsQuic | bbr | 3/3 | 100.00% | 10.00 | 28.2 | 267 | 603 / 1132 / 1492 | 1627 | 1522 | 370 | 34.3 |
| quiche | bbr | 2/3 | 98.99% | 9.99 | 37.5 | 267 | 520 / 2154 / 2577 | 9252 | 2581 | 460 | 22.2 |
| picoquic | bbr | 0/3 | 52.80% | 10.00 | 11.8 | 265 | 1612 / 2651 / 2915 | 3070 | 2919 | 730 | 21.7 |

### BBR, 10 subscribers, 1% loss, 30 ms RTT, 5 ms jitter

| Engine | CC | Full runs | Delivery | Sent Mbps | RX Mbps | First | P50 / P95 / P99 | Worst | Sched P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.99 | 70.8 | 104 | 89 / 117 / 135 | 160 | 157 | 710 | 10.1 |
| MsQuic | bbr | 3/3 | 100.00% | 9.99 | 67.5 | 149 | 85 / 153 / 231 | 305 | 261 | 210 | 27.6 |
| quiche | bbr | 3/3 | 100.00% | 10.00 | 72.7 | 120 | 111 / 265 / 336 | 857 | 339 | 250 | 15.3 |
| picoquic | bbr | 0/3 | 75.95% | 9.99 | 17.0 | 153 | 917 / 1127 / 1210 | 1292 | 1211 | 540 | 21.1 |

### BBR, 10 subscribers, no injected impairment

| Engine | CC | Full runs | Delivery | Sent Mbps | RX Mbps | First | P50 / P95 / P99 | Worst | Sched P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.99 | 97.5 | 22 | 25 / 32 / 35 | 36 | 38 | 570 | 9.1 |
| MsQuic | bbr | 3/3 | 100.00% | 9.99 | 97.6 | 22 | 22 / 34 / 38 | 39 | 42 | 160 | 21.6 |
| quiche | bbr | 3/3 | 100.00% | 9.99 | 97.2 | 22 | 23 / 30 / 33 | 157 | 36 | 170 | 12.9 |
| picoquic | bbr | 3/3 | 100.00% | 9.19 | 86.5 | 34 | 42 / 54 / 60 | 81 | 452 | 210 | 14.3 |

### BBR, 1 subscriber, no injected impairment

| Engine | CC | Full runs | Delivery | Sent Mbps | RX Mbps | First | P50 / P95 / P99 | Worst | Sched P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 10.00 | 9.9 | 21 | 25 / 30 / 33 | 137 | 37 | 350 | 8.4 |
| MsQuic | bbr | 3/3 | 100.00% | 10.00 | 9.9 | 27 | 20 / 27 / 31 | 33 | 34 | 150 | 19.5 |
| quiche | bbr | 3/3 | 100.00% | 9.99 | 9.9 | 26 | 24 / 33 / 35 | 44 | 37 | 120 | 11.9 |
| picoquic | bbr | 3/3 | 100.00% | 9.99 | 9.8 | 27 | 32 / 45 / 50 | 155 | 356 | 150 | 13.2 |

### Engine defaults, 10 subscribers, 5% loss, 60 ms RTT, 8 ms jitter, 2% reordering

| Engine | CC | Full runs | Delivery | Sent Mbps | RX Mbps | First | P50 / P95 / P99 | Worst | Sched P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | newreno | 0/3 | 0.75% | 10.00 | 0.1 | 433 | 433 / 4395 / 4395 | 9927 | 4396 | 1670 | 15.1 |
| MsQuic | cubic | 0/3 | 40.67% | 10.00 | 6.4 | 286 | 4629 / 8405 / 9571 | 9930 | 9752 | 1650 | 53.4 |
| quiche | cubic | 0/3 | 36.11% | 10.00 | 7.7 | 338 | 4674 / 9185 / 9534 | 9701 | 9534 | 1550 | 41.6 |
| picoquic | newreno | 0/3 | 35.87% | 9.99 | 7.5 | 294 | 3765 / 6672 / 7106 | 7715 | 7110 | 930 | 21.7 |

### Engine defaults, 10 subscribers, no injected impairment

| Engine | CC | Full runs | Delivery | Sent Mbps | RX Mbps | First | P50 / P95 / P99 | Worst | Sched P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | newreno | 3/3 | 100.00% | 9.99 | 97.2 | 20 | 25 / 31 / 34 | 35 | 36 | 570 | 9.2 |
| MsQuic | cubic | 3/3 | 100.00% | 9.99 | 97.6 | 20 | 23 / 34 / 37 | 38 | 42 | 160 | 21.6 |
| quiche | cubic | 3/3 | 100.00% | 9.99 | 97.2 | 22 | 21 / 28 / 31 | 34 | 34 | 150 | 12.9 |
| picoquic | newreno | 3/3 | 100.00% | 9.99 | 92.0 | 41 | 78 / 145 / 161 | 196 | 162 | 220 | 15.1 |

### BBR, 100 subscribers, no injected impairment

Keep one server worker, set `NETEM_SHARDS=5 SUBS=100 MBPS=10 NETEM_FRAMES=125 SFRAME=1 NETEM_CC=bbr NETEM_SERVER_CC=bbr PROFILE=clean` and repeat the three seeds per `NETEM_ENGINE`. Five receiver processes share the client load. This harness measures from publishing start to last receipt using millisecond timestamps, so RX Mbps excludes subscription setup. The 1 Gbps figure describes the target load. Peak capacity remains unmeasured.

| Engine | CC | Full runs | Delivery | Sent Mbps | RX Mbps | First | P50 / P95 / P99 | Worst | Sched P99 | CPU ms | RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | bbr | 3/3 | 100.00% | 9.21 | 443.9 | 101 | 3233 / 3622 / 3650 | 4053 | 3679 | 5670 | 28.8 |
| MsQuic | bbr | 3/3 | 100.00% | 10.00 | 996.4 | 25 | 23 / 37 / 44 | 49 | 46 | 850 | 35.7 |
| quiche | bbr | 3/3 | 100.00% | 10.00 | 996.4 | 24 | 22 / 30 / 35 | 59 | 37 | 840 | 20.9 |
| picoquic | bbr | 2/3 | 1 timeout | 10.00 | 705.5 | 66 | 107 / 533 / 770 | 1187 | 773 | 1270 | 60.6 |

MoonQUIC delivered all frames but 34,134/37,500 samples took at least 1 second from scheduled publication to receipt. MsQuic and quiche recorded zero. One picoquic receiver run timed out with unknown delivery. Its latency and rate columns only cover the two completed runs. UDP receive-buffer errors in the Pod network namespace increased by 1,828 for MoonQUIC, 166 for quiche and zero for MsQuic and picoquic. These counts cannot be assigned to individual sockets.

### Chrome two-way WebTransport and SFrame

Google Chrome 159.0.8154.58, one run per engine, server BBR, 5% loss, 60 ms RTT, 8 ms jitter, 2% reordering, seed 20261209. Sampling lasted 10 seconds after decoding started with a 1-second tail. Paired values describe the two send directions. P99 includes matched frames only. Gaps are maxima across both directions. Audio ends at queue admission and video at canvas draw. All four passed native MOQT, Wasm-GC, WebTransport and WSS interop, screen sharing, six-way conferencing and strict output checks.

| Engine | Audio queue P99 ms | Video draw P99 ms | Max audio gap ms | Max draw gap ms | Video matched % | Gaps ≥1 s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 162.1 / 155.8 | 314.2 / 283.2 | 130.7 | 266.7 | 93.7 / 97.1 | 0 |
| MsQuic | 157.7 / 152.3 | 359.4 / 299.4 | 117.4 | 404.2 | 95.8 / 95.8 | 0 |
| quiche | 158.7 / 153.4 | 331.5 / 307.6 | 137.3 | 336.3 | 97.9 / 96.6 | 0 |
| picoquic | 156.6 / 168.4 | 354.2 / 318.6 | 135.6 | 287.1 | 99.6 / 90.3 | 0 |

No engine showed a one-second output stall during these browser samples. A single short trial cannot rule out rare stalls. The 100-subscriber and Chrome builds added bridge overflow isolation and a picoquic datagram queue limit after the 72-cell native matrix. Native media used reliable streams.

**Separate verification after the FETCH stream ordering fix.** MoonQUIC, quiche and picoquic passed on the first attempt. On MsQuic one receiver decoded 932 audio frames but received no video within the 20-second startup deadline. It reported zero authentication failures. Three consecutive retries passed under the same profile. The cause remains undetermined. Startup timeouts occur before sampling and are excluded from the table above.

## 1. Executive Summary (Apple M4 Pro, `--release`)

| Metric | Measured Result | Target / Gate | Source |
| :--- | :--- | :--- | :--- |
| 1-to-100 LOC 4 KiB Fan-Out Latency<br><sub>LOC is the MOQT media framing format; 55.8 Gbps is logical zero-copy slice fan-out across 100 receivers, not NIC wire rate</sub> | **P50 `52.3 us` / P99 `116.6 us`** (`55.8 Gbps` slice fan-out) | `< 1 ms` | `bench/phase4_relay_bench` |
| Steady-State Subgroup Forwarding Heap Allocs<br><sub>Subgroup is a MOQT unidirectional stream unit; zero heap allocations on forwarding avoids GC pauses and tail jitter</sub> | **`0` `moonbit_malloc` calls** | `0` | `bench/phase4_relay_bench` |
| Resident Memory per Live Connection<br><sub>Three scopes: Relay routing only (L4) / with MOQT+H3 state machines (Sans-I/O) / full live QUIC+TLS stack</sub> | **`5.87 KiB`** (L4) / **`16.32 KiB`** (Sans-I/O) / **`59.84 KiB`** (Live UDP QUIC) | `< 64 KiB` | `bench/phase4_relay_bench` |
| Single-Core Encrypted UDP Loopback<br><sub>358.2 Mbps is end-to-end single-core UDP+QUIC+WebTransport loopback; 1.12 Gbps is raw ChaCha20 cipher microbenchmark</sub> | **Median `358.2 Mbps` / Max `392.0 Mbps`** (`ChaCha20-Poly1305` `1.12 Gbps`) | `>= 350 Mbps` | `bench/phase2_udp_bench` |
| Zero-Import `wasm-gc` Browser SDK Binary<br><sub>Requires no external JS runtime or bundler; browsers instantiate it directly via the native WebAssembly API</sub> | **`282,811 B` (~276 KiB)** (`web/lunacast_wasm.wasm`) | Zero host imports | `scripts/build_web_wasm.sh` |
| 4-Worker K8s Pod Memory (Idle / 6-Party + 1080p Screen)<br><sub>Combined OS resident memory (RSS) across 1 Supervisor + 4 Worker processes</sub> | **Idle `33.0 MiB` total / Load `42.1 MiB` total** across 5 processes | Bounded | K8s stress probe |
| Browser Main-Thread Overhead (6-Party + 1080p Screen)<br><sub>Audio plays via one persistent AudioWorklet ring buffer (not muted) instead of per-frame nodes; long tasks follow W3C >50 ms jank threshold</sub> | **`0` transient `AudioBufferSourceNode`/s**, **`0` long tasks (>50 ms)**, **`2.0–2.9 MB` heap delta** | Smooth 60 Hz UI | Headless Chrome profiler |
| Dev Portal `/api/token` HS256 Mint Latency<br><sub>Signs HS256 JWTs directly in-process instead of spawning a CLI subprocess per request</sub> | **`~1.0 ms/req`** (in-process HS256, down from `~8.0 ms/req`) | `< 2 ms/req` | `examples/meeting_dev_server.py` |

---

## 2. Microbenchmarks & Transport Layer

### 2.1 Transport & Crypto Throughput
- **TLS 1.3 Cipher Priority**: LunaCast prioritizes `ChaCha20-Poly1305` (`1.12 Gbps` duplex in `bench/phase1_probe`, `671 Mbps` full QUIC/TLS stack) so ARM/x86 software paths without dedicated AES-NI acceleration maintain predictable throughput.
- **Single-Core Encrypted UDP Downlink**: `scripts/bench_phase2_udp.sh` measures **median `358.2 Mbps` / peak `392.0 Mbps`** end-to-end encrypted UDP loopback on a single worker core.

### 2.2 Relay Fan-Out & Memory Bounds
- **Zero-Allocation Media Hot Path & Shared Outbound `Bytes`**: Subgroup forwarding operates on `#valtype` stack descriptors (`FastObjectRef`), `SlotMap` $O(1)$ dense array handles, and read-only `BytesView` slices (**`0` steady-state `moonbit_malloc` calls** inside `RelayEngine`, **P50 `52.3 us` / P99 `116.6 us`** for 1-to-100 4 KiB in-process fan-out). On the live QUIC/WS TX path, `RelayEngine`, `TrackCache`, and all $N$ subscriber `moonquic` stream queues share a **single materialized immutable `Bytes` payload reference** (eliminating $N$-way per-subscriber payload copies and per-connection scratch buffers), while token-bucket rate-limit pauses actively shed aged non-reference video frames and stale GOPs.
- **Deterministic Memory Caps**:
  - Per-connection `PeerPacer` outbound queue hard cap: **`128 KiB`** (oldest non-keyframe / lower-priority frames shed first; audio tracks bypass video shedding).
  - Per-connection WS `QMUX-v1` in-flight TX watermark: **`64 KiB`** with dedicated bounded writer coroutine and real write-completion backpressure.
  - Per-worker `TrackCache` hard cap: **`64 MiB`** with $O(1)$ LRU + TTL eviction; audio tracks use `CachePolicy::Disabled` so they never occupy cache slots.

---

## 3. Multi-Worker K8s + 6-Tab Chrome Video Meeting Stress Results

Measured against a **4-Worker Linux Pod** (`--role=standalone --workers=4 --dispatch=pure --high-throughput --ws-listen=0.0.0.0:18443` with native TLS) running on Kubernetes, driven by **6 concurrent real Headless Chrome instances** (4 WebTransport + 2 WSS `QMUX-v1`) publishing camera Simulcast + Opus 48 kHz audio + `1080p` screen share simultaneously:

| Stress Scenario / Metric | Measured Result |
| :--- | :--- |
| 6-Party Sequential Join Time (4-Worker Cross-Worker L2 Cascade) | **`1,464 – 1,561 ms` total** (**`~245 – 260 ms`** avg per client, cold Wasm + auth + handshake + publish) |
| 6-Party + 1080p Screen Share Full Load (6s sustained) | **6/6 alive (100%)**, `0` disconnects, `0` protocol errors |
| High-Frequency Leave/Rejoin Churn (`u3` WT + `u6` WS × 2 cycles)<br><sub>Simulates repeated disconnect/rejoin cycles (WT = WebTransport, WS = WebSocket fallback)</sub> | **`100%` survival**, all 5 remote peers preserved |
| K8s Pod RSS Baseline (Supervisor + 4 Workers) | Supervisor `6.1 MB`, Worker-0 `7.0 MB`, Workers 1–3 `6.6 MB` each (**~33 MB total**) |
| K8s Pod RSS Under 6-Party + 1080p Screen Load | Supervisor `6.1 MB`, Worker-0 `12.5 MB`, Workers 1–3 `7.7–7.9 MB` each (**~42 MB total**) |
| Post-Leave Reclamation (`4.2s` after all 6 leave)<br><sub>All peers, tracks, cross-worker cascade pulls, and track cache bytes drop to zero (no leaks)</sub> | `active_peers = 0`, `active_tracks = 0`, `cascade_active_pulls = 0`, `cache_bytes_used = 0` |
| Browser Audio Scheduling Rate (`u1` WT / `u5` WS)<br><sub>Audio plays continuously through one persistent AudioWorkletNode instead of allocating transient nodes per 20 ms frame (~28.5/s before)</sub> | **`0` `AudioBufferSourceNode`/s** (persistent `AudioWorkletNode` ring buffer) |
| Browser Main-Thread Long Tasks (> 50 ms)<br><sub>W3C Long Tasks metric: blocking the main thread >50 ms causes visible UI jank; 0 indicates smooth 60 Hz responsiveness</sub> | **`0` long tasks** (`longTaskMaxMs = 0`) |
| Browser JS Heap Delta over 7.5s Load | **`+2.02 MB` to `+2.94 MB`** |
| Worker Crash Resilience (`kill -9 worker-2`)<br><sub>Supervisor respawns a force-killed worker automatically while active sessions on surviving workers stay uninterrupted</sub> | Auto-respawned by Supervisor in **`< 1.5s`**; surviving WT/WS sessions stay connected |

---

## 4. Key Optimization Architecture

### 4.1 Server & SFU Hot Path
1. **Shared-Nothing Multi-Worker CID Routing (`--dispatch=ebpf` vs `--dispatch=pure`)**: Incoming UDP datagrams are routed directly to the owning worker by an 8-byte `SplitMix64` two-level Connection ID:
   - **`--dispatch=ebpf` (Linux `CAP_BPF` zero-hop mode)**: Loads a 414-instruction loop-free DAG `BPF_PROG_TYPE_SK_REUSEPORT` program directly via the `bpf()` syscall (zero `-lbpf` runtime dependency) and registers each worker's `SO_REUSEPORT` UDP socket over an authenticated abstract Unix socket (`SCM_RIGHTS`), eliminating the user-space router hop and HMAC proxy envelopes so inbound/outbound UDP scales across cores.
   - **`--dispatch=pure` (Cross-OS unprivileged mode)**: Routes packets in user space through `PureCidRouter` (4,096-slot 8-way set-associative Initial/0-RTT affinity table with 15s monotonic TTL, non-overwriting active handshake slots, and C-level zero-allocation IPv4/IPv6 `sockaddr` hashing); total node UDP ingress in `pure` mode is bounded by the single router thread.
2. **Immediate Cross-Worker / Cascade Wakeup**: L2 Loopback TCP (`32 B` framed header), L3 Raw QUIC mTLS mesh, and WS `QMUX-v1` fan-out trigger `kick_quic_tx` immediately instead of waiting for the 10 ms periodic driver timer, eliminating 0–10 ms forwarding jitter.
3. **$O(1)$ SFU Indexes**:
   - Audio ingress resolves dominant-speaker state via $O(1)$ `audio_speaker_tid_cache` instead of scanning room participants per packet.
   - Namespace track listing uses an $O(1)$ `ns_tracks` index instead of linear scans over all tracks.
   - Active-speaker priority boosts cover all Simulcast renditions via `linked_videos`.
4. **Decoupled WebSocket `QMUX-v1` Backpressure**: Each WS peer runs a dedicated bounded TX writer (`64 KiB` in-flight) with single-allocation framing (`encode_qmux_stream_parts`), reporting `on_peer_stream_acked` only after real socket writes complete and feeding an EWMA bitrate estimate into the SFU BWE controller.
5. **Deferred QUIC Stream Release**: Closed bidi/uni streams defer `sess.release(sid)` by 2 seconds (and until send buffers drain, capped at 64 FIFO entries) so late in-flight `MAX_STREAM_DATA` / `STOP_SENDING` frames during rapid join/leave churn never trigger `STREAM_STATE_ERROR`.

### 4.2 Browser & Wasm-GC Client
1. **Control/Data Separation (Zero-Copy Wasm Path)**:
   - **TX**: Only the ~20-byte MOQT Subgroup/LOC header is encoded in `lunacast_wasm.wasm`; encoded H.264/H.265/Opus payloads are written directly from JS `Uint8Array` views to WebTransport / WS with `sendOrder` priority (audio > keyframe > delta).
   - **RX**: Known media-track Subgroup streams strip raw payloads in JS via `.subarray()` zero-copy views and pass only ~16-byte LOC property headers into Wasm for `SlewClock` scheduling.
2. **Persistent `AudioWorkletNode` Jitter Buffer**: Replaces per-frame `AudioBufferSourceNode` allocation (previously `~28.5 nodes/s`) with a single `AudioWorklet` ring buffer (`web/audio_ring_worklet.js`), eliminating GC churn and audio glitches.
3. **UI & Capture Efficiency**:
   - Telemetry DOM updates are throttled to `250 ms`.
   - Desktop cameras (`rotation === 0 && !flip`) pass `VideoFrame` directly into `VideoEncoder` with zero intermediate canvas copy; only rotated mobile portrait frames bake upright pixels on a reused `OffscreenCanvas`.

---

## 5. Production Tuning & Capacity Guidelines

1. **Never Set `limits.cpu` in Kubernetes**: Always set `requests.cpu` only. Linux CFS CPU quota throttling causes periodic multi-millisecond stalls that directly degrade QUIC pacing and jitter.
2. **Use `hostNetwork: true` on Linux/Kubernetes**: Eliminates `iptables` / `IPVS` conntrack table contention and NAT overhead on high-PPS UDP media streams.
3. **Apply Kernel UDP Buffer Tuning**: Install [`deploy/systemd/99-lunacast-udp.conf`](../deploy/systemd/99-lunacast-udp.conf) (`rmem_max` / `wmem_max` = 16 MiB) before running high-concurrency rooms.
4. **Worker Count & Dispatch Mode Sizing**: Set `--workers` to the number of dedicated physical CPU cores (e.g. `4` or `8`) and enable `--high-throughput`. On Linux hosts with `CAP_BPF` / `CAP_NET_ADMIN`, use `--dispatch=ebpf --ebpf-fallback=true` so kernel `SO_ATTACH_REUSEPORT_EBPF` steers packets directly into worker sockets without a single-core user-space proxy bottleneck while gracefully falling back to `--dispatch=pure` on unprivileged or non-Linux hosts.
5. **Separate Control Plane from Public WSS**: Bind `--admin-http=127.0.0.1:8080` and terminate public browser fallback traffic on `--ws-listen=0.0.0.0:8443` with `--tls-cert-file` / `--tls-key-file`.

---

## 6. Network impairment and scaling tests

### 6.1 Delivery and latency

By default, `scripts/bench_netem_matrix.sh` starts a fresh single-worker relay for each cell and a separate UDP proxy for impaired cells. Up to eight subscriptions connect concurrently. Media starts only after the publisher and every subscriber receive confirmation. The publisher sends one independent keyframe every 20 ms, with 5,000 or 25,000 payload bytes at 2 or 10 Mbps, excluding protocol and SFrame overhead. The default is 20 frames with up to 8 seconds for trailing deliveries. Earlier runs used smaller fixed payloads and are not directly comparable.

In SFrame benchmarks, the publisher derives its key from the passphrase. Subscribers reuse the precomputed initial key of the public test room. Each receiver authenticates each frame and maintains its own replay window. This reduces setup time before publishing and leaves production SDK key derivation unchanged.

Set `NETEM_FRAMES` (1 to 5,000) for longer runs. `NETEM_CC=newreno|bbr` selects the relay and native client controllers, defaulting to NewReno. The benchmark checks every connected client and records the publisher's actual selection as `quic_cc`. The Chrome test's `--quic-cc` applies to the servers only.

With `NETEM_SHARDS=5`, one publisher process and five receiver processes share the same host clock at millisecond resolution. Each receiver process handles 20 of 100 subscriptions. With `NETEM_SPLIT_RELAY=1`, one ingress worker feeds five subscriber workers over L2. Each worker uses a separate impairment proxy seeded with `SEED + slot`. Nearby base seeds reuse some proxy seeds. Each cold run starts measurement once all subscriptions are confirmed. It includes the first frame and recovery, and excludes handshakes from `elapsed_ms`.

Sharded runs require complete delivery and disallow expiry drops. Receivers timestamp each frame after authentication and payload validation. JSON includes the slowest subscriber P99, 100-frame windows and a count of samples taking at least 1,000 ms from scheduled publication to receipt. Set `REQUIRE_SUBSECOND=1` to fail on any such sample, or `FANOUT_REQUIRE_SUBSECOND=1` in the local K8s verification script. Choose a fresh `NETEM_REPORT_DIR` to retain per-frame CSV files and relay metrics.

The default `NETEM_WINDOW=auto` selects `span` for NewReno and `bytes` for BBR. Force `span` to limit the stream sequence span adaptively, `bytes` to check active streams, unacknowledged bytes and bytes waiting for first transmission, or 1 to 24 for a fixed span. `NETEM_DELIVERY_MS=0` requests no additional deadline. Values from 1 to 60,000 let the relay discard expired objects. This bounds time queued at the relay and provides no end-to-end latency guarantee.

`publish_ms` includes pacing and waiting, `blocked_ms` counts only time waiting for stream admission and `offered_mbps` measures payload writes at the publisher. Both latency measures end at receipt. `e2e_p99_ms` starts at actual submission to the client. `scheduled_p99_ms` starts at the planned frame time at 50 fps and includes publisher backlog. Both cover only delivered objects, so check delivery alongside latency. `transport` samples the window, bytes in flight, pacing and RTT once per admission. `pto_events` counts probe timeouts. It cannot determine retransmission counts.

The publisher tracks queued and unacknowledged data separately, informed by [MsQuic's send buffer design](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/send_buffer.c). `pending_before_write_max` includes acknowledged holes in the stream sequence. `active_before_write_max` counts streams with unacknowledged data only. `pending_bytes_before_write_max` includes sent and unsent stream data, while `queued_bytes_before_write_max` counts only bytes awaiting first transmission. Both include MOQT headers. `byte_limit_mean` and `queue_limit_mean` are mean pre-write thresholds, so avoid comparing them directly with peaks. MoonQUIC enforces congestion control and pacing on transmission.

Each cell samples `/metrics` once at the end. `objects_in` and `objects_fanned_out` count ingress and first-piece admissions to subscriber pacers. Only complete objects at the receiver count toward delivery. `pacer_drops_by_reason` separates `budget`, `ttl` and `stale_group` and may count several chunks of a single frame. `metrics_status` is `ok`, `partial` or `unavailable`, with `null` for missing values. Set `REQUIRE_FULL_DELIVERY=1` for a nonzero exit if any cell falls short of full delivery. The requested JSON report is still written.

The table shows one macOS arm64 loopback run of `SWEEP=1` with seed `20261209`. Each cell uses one publisher, ten subscribers, 2 Mbps, SFrame off and no additional jitter or reordering. Values are **delivery rate / end-to-end P99 of delivered objects** out of 200 expected deliveries per cell. RTT is the round-trip delay applied to each client connection.

| Independent loss per direction | 10 ms RTT | 50 ms RTT | 100 ms RTT | 200 ms RTT |
| --- | ---: | ---: | ---: | ---: |
| 0% | 100% / 26 ms | 100% / 71 ms | 100% / 211 ms | 100% / 802 ms |
| 1% | 100% / 56 ms | 100% / 284 ms | 100% / 1011 ms | 100% / 1998 ms |
| 3% | 100% / 54 ms | 100% / 268 ms | 100% / 1406 ms | 35% / 1201 ms |
| 5% | 100% / 78 ms | 100% / 817 ms | 100% / 1887 ms | 26% / 1293 ms |

Only unique objects received by each subscriber count. SFrame cells also require successful authentication. Pacer counters include chunks, so a single object may contribute multiple drops. With low delivery, latency percentiles are biased toward surviving samples. The seed fixes the random sequence while scheduling and QUIC retransmissions still vary. These short bursts cannot establish sustainable throughput.

### 6.2 Scale and recovery

- In-process relay runs used 100, 500 and 1,000 subscribers with three trials each and 3,000 objects of 4 KiB per trial. The median of the three P99 values was **0.130, 0.824 and 2.935 ms**, respectively, with 14.4 million deliveries in total. These measurements exclude network and encryption.
- The SFU microbenchmark schedules all-to-all rooms of 6, 16, 32 and 64 participants with one camera each. Each sample includes demand collection, allocation and switch scheduling. It excludes connection setup, network I/O, speaker evaluation and waiting for keyframes. Use `lunacast_sfu_tick_duration_ms` and `lunacast_sfu_tick_overruns_total` to monitor the 100 ms budget in production.
- Local QUIC runs with 1, 2, 4 and 8 workers each delivered 320/320 objects to 16 SFrame subscribers from one publisher. A real Redis test uses independent workers in a single process with loopback QUIC/mTLS to exercise 2, 3 and 5 nodes, 257 routes, late joins after lease expiry and new and existing subscribers after an empty restart. These functional checks leave cross-host capacity for separate measurement.

### 6.3 Local Kubernetes verification

Run `./scripts/verify_local_k8s.sh` with OrbStack Kubernetes, Docker, kubectl, Helm, the Prometheus Operator CRDs, MoonBit, Python 3, OpenSSL and Google Chrome installed. Set `IMQUIC_EXAMPLES_DIR` to the built imquic examples directory to include independent clients. The script pins the Docker and Kubernetes contexts to `orbstack`, builds the `validation` target, writes logs and JSON to `RESULTS_DIR` (a temporary directory by default) and deletes its test namespace on exit.

- Tests inside a Linux Pod cover both compilation targets, the SDKs, CLI, recorder, RTMP, simulated failures and benchmarks. Separate Pods exercise Redis, etcd, gossip, mTLS forwarding and worker restarts. A fresh subscription after a restart checks recovery. The eBPF test uses UID 0 with `BPF` and `NET_ADMIN` capabilities and disables fallback.
- Both Helm workload kinds receive server-side dry runs. For live tests, the fixture removes host networking and host ports and probes loopback inside each container. Promtool checks both rule sets and evaluates synthetic series.
- Chrome runs headless on the Mac against a Pod. The six participants are six pages using synthetic media. The test checks decoded audio and video, Simulcast publication, screen sharing, SFrame, key rotation, native WSS, WebTransport, TLS reload and draining.
- The two-way Chrome SFrame test covers the default profile (1% loss, 30 ms RTT, ±5 ms jitter) and server-side BBR (5% loss, 60 ms RTT, ±8 ms jitter, 2% reordering). Repeat the latter with `scripts/bench_chrome_k8s.py --namespace "$ns" --image "$image" --quic-cc bbr --profile loss5_rtt60_reord2`. After warm-up it samples approximately 5 seconds, requiring each peer to decode at least 50 video and 125 audio frames, with callbacks spanning at least 3 seconds per kind. Latency from `publishLocFrame` to receipt or decoder output covers decoded frames only. A/V skew compares source timestamps for the closest video and audio decode callbacks. It excludes display and sound device buffering.
- Each subscriber can retry one handshake before SUBSCRIBE. JSON distinguishes `setup_retries`, `closed_early`, `auth_errors` and `delivery_pct`. Incomplete cells, zero delivery and authentication errors fail the run. A successful benchmark can still have partial delivery. The AI demo reports measured interruption time. The 20 ms target depends on scheduling and network latency.

Before the pacing changes, on a single OrbStack arm64 node, 20 of 36 matrix cells and 12 of 16 sweep cells delivered all objects. All cells completed setup and authentication errors were zero. Two subscribers closed early in the matrix. At 100 subscribers and 10 Mbps, the SFrame run without injected impairment delivered 86.55% on a separate repeat. With 5% loss, 60 ms RTT and 2% reordering, the unencrypted run delivered 8.2%. The AI interruption round trip measured 21.64 ms in the Pod and 19.60 ms on macOS. These short samples share a development machine with other work and cannot establish a capacity limit.

After fragment scheduling changed in `94e51d1`, all 36 matrix cells and all 16 sweep cells delivered every object in a local Kubernetes rerun on the same machine. With 100 subscribers, a 10 Mbps target, 5% loss, 60 ms RTT and 2% reordering, the plaintext cell delivered 2,000/2,000 objects with 6.70 s end-to-end P99. With one subscriber and the same network profile, the longer plaintext and SFrame runs delivered 500/500 and 474/500 frames within the receive window, at actual offered rates of 0.70 and 0.71 Mbps respectively. Five of six longer runs achieved full delivery. A separate SFrame repeat with the same settings delivered 500/500 frames at 0.70 Mbps with 10.10 s end-to-end P99.

#### Adaptive publishing window rerun

Same OrbStack arm64 node, MoonQUIC 0.4.1 with default NewReno, seed `20261209`. Default settings delivered every object across 36 matrix cells, 16 sweep cells and six long runs. Both window settings below used the same image, one subscriber, plaintext, a 10 Mbps target and 50 fps. Each delivered 500/500 frames.

| Loss / RTT / jitter / reordering | Window | Offered Mbps | Write to receipt P99 (ms) | Scheduled to receipt P99 (ms) |
| --- | --- | ---: | ---: | ---: |
| 1% / 30 ms / ±5 ms / 0% | 24 | 1.88 | 3,542 | 45,405 |
| 1% / 30 ms / ±5 ms / 0% | auto | 1.87 | 1,595 | 43,911 |
| 5% / 60 ms / ±8 ms / 2% | 24 | 0.68 | 12,226 | 140,313 |
| 5% / 60 ms / ±8 ms / 2% | auto | 0.68 | 5,982 | 137,677 |

Both impaired plaintext runs used two slots in auto mode. P99 after submission roughly halved. Publication still stalled and could not sustain the requested bitrate. Without impairment the plaintext run offered 10.00 Mbps with 28 ms P99 after submission. In a separate 100-frame run with a 500 ms delivery timeout and 5% loss, only 69 frames arrived within the receive window. Evaluate live expiration and full delivery separately.

#### MoonQUIC controller and publisher window comparison

One OrbStack arm64 Kubernetes node, MoonQUIC 0.4.2 fork `f14050a`. Independent pods ran concurrently with one subscriber, plaintext, 500 frames, a 10 Mbps target, 50 fps and an 8 s receive tail. Jitter was ±5 ms at 1% loss and ±8 ms at 5% loss, with 2% reordering in the latter case. Each metric is the median of three runs with seeds `20261209`, `20261210` and `20261211`. Full delivery requires all 500 frames. Latency comparisons omit configurations with incomplete runs.

| Loss / RTT | Controller | Window | Full runs | Offered Mbps | Write to receipt P99 (ms) | Scheduled to receipt P99 (ms) |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| 1% / 30 ms | NewReno | span | 3/3 | 1.84 | 1,057 | 44,512 |
| 1% / 30 ms | NewReno | bytes | 3/3 | 1.86 | 1,680 | 44,109 |
| 1% / 30 ms | BBR | span | 3/3 | 3.88 | 293 | 15,723 |
| 1% / 30 ms | BBR | bytes | 3/3 | 4.76 | 161 | 10,973 |
| 5% / 60 ms | NewReno | span | 3/3 | 0.69 | 8,982 | 134,728 |
| 5% / 60 ms | NewReno | bytes | 2/3 | 0.71 | — | — |
| 5% / 60 ms | BBR | span | 3/3 | 2.00 | 449 | 39,891 |
| 5% / 60 ms | BBR | bytes | 3/3 | 2.89 | 821 | 24,633 |

With BBR, byte admission increased the offered rate and reduced scheduled P99 in both profiles. At 5% loss the median write-to-receipt P99 rose from 449 ms to 821 ms, reaching 3,755 ms in the slowest run. With NewReno and byte admission at 5% loss, seed `20261210` had an early subscriber disconnect at 249 frames. An isolated repeat received all 500 frames and is excluded from the medians. NewReno keeps span admission. Both controllers fell short of the 10 Mbps source.

#### BBR with loss and reordering

[MoonQUIC `b3b5390`](https://github.com/websprit/moonquic/commit/b3b5390d7035b3fbb842139071cfd45d82cfecdc) draws on MsQuic's [BBR startup and probing](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/bbr.c#L838-L884) and [handling of spurious loss](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/loss_detection.c#L1335-L1378). The local implementation temporarily relaxes BBR loss detection only after a late ACK confirms delivery of an original packet declared lost. The packet threshold is capped at 16. The time threshold is the greater of the policy threshold and `SRTT + min(4 × RTTVAR, SRTT / 4)`. The adjustment lasts 16 smoothed RTTs. NewReno keeps its original loss thresholds.

One OrbStack arm64 Kubernetes node used the same single subscriber, plaintext, 500 frames per run, 10 Mbps target, 50 fps, BBR byte admission and jitter settings as above. Both revisions ran seeds `20261209` through `20261214` in batches of three concurrent pods. Each metric is the median of six runs. Received goodput divides received payload bits by the duration in `elapsed_ms`, including subscriber setup and the receive tail. The two P99 measures start at write submission and scheduled send time respectively and end at subscriber receipt.

| Loss / RTT | Revision | Received / expected | Offered Mbps | Goodput Mbps | Write P99 (ms) | Scheduled P99 (ms) |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1% / 30 ms | `f14050a` | 3000 / 3000 | 5.05 | 4.83 | 187 | 9857 |
| 1% / 30 ms | `b3b5390` | 3000 / 3000 | 10.00 | 9.21 | 129 | 139 |
| 5% / 60 ms | `f14050a` | 3000 / 3000 | 2.73 | 2.65 | 523 | 26441 |
| 5% / 60 ms | `b3b5390` | 3000 / 3000 | 10.00 | 9.03 | 311 | 429 |

At 5% loss the final revision offered only 6.85 Mbps on seed `20261211`, with a scheduled P99 of 4827 ms. The other five runs offered approximately 10 Mbps. The seed fixes the random sequence while scheduling and retransmissions still change which packets are lost. These figures describe short local runs.

Three additional 5% loss runs extended seeds `20261209` through `20261211` to 1,000 frames each. All frames arrived. Write P99 measured 408, 295 and 1580 ms, respectively, and scheduled P99 measured 686, 403 and 5339 ms. Random loss can still cause seconds of queueing.

Google Chrome 159.0.8154.58 on macOS connected through the bidirectional proxy to the SFU on the same Kubernetes node. Only the server selected BBR. Both two-way SFrame calls passed at 5% loss. Each of the four receiver samples decoded 85 to 107 video frames and 199 to 214 audio frames in about five seconds. Per-sample publish-to-decode P99 ranged from 243 to 377 ms for video and 92 to 102 ms for audio. Long runs, Chrome calls and the 100-subscriber matrix ran in separate batches.

#### Recovery and fan-out at 5% loss

[MoonQUIC `e345521`](https://github.com/websprit/moonquic/commit/e345521f26f9e629d97d75afd85889a5c5c99207) was compared with `b3b5390` on the same OrbStack node at 10 Mbps and 50 fps. Each version ran six 1,000-frame plaintext flows using seeds `20261209` through `20261214`. Each flow had one subscriber. Both versions delivered 6,000/6,000 frames. Rows show medians of per-run metrics except for the last column, which shows the highest per-run P99. The two P99 columns measure time from the QUIC write and from the scheduled source time to receipt, respectively.

| Version | Payload Mbps | Time blocked per run (ms) | Write P99 (ms) | Scheduled P99 (ms) | Highest scheduled P99 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `b3b5390` | 9.46 | 6361 | 368 | 500 | 3241 |
| `e345521` | 9.46 | 2516 | 326 | 423 | 500 |

`transport.publish_lag_p99_ms` measures lag before each write directly. It ranged from 124 to 248 ms on the new build. Seed `20261211` reproduced a slow start after persistent loss. Its scheduled P99 fell from 3,241 to 434 ms and measured 397 ms in an independent repeat. Any traffic sent during the four-packet recovery probe and the idle interval that follows are excluded from the restarted bandwidth measurement.

The 100-subscriber tests used seed `20261209` and 20 frames. Both builds delivered 2,000/2,000 objects per cell. Plaintext write P99 fell from 2,151 to 663 ms and SFrame from 2,523 to 774 ms. The highest individual receiver P99 (`transport.worst_subscriber_p99_ms`) was 689 and 859 ms, respectively. With publisher backlog included, P99 was 860 ms for plaintext and 1,248 ms for SFrame.

The 20-frame benchmark ran the publisher and all subscribers in one process. Decrypting 2,000 frames alone took 520–532 ms for 400 ms of input. A separate diagnostic used one publisher process and four receiver processes with 25 subscribers each. Both encrypted runs delivered all objects with scheduled P99 of 982 and 918 ms. These short tests use a shared node and simulated impairment. They do not establish a latency bound under sustained load.

Two further Chrome 159 calls through the same K8s impairment profile with server-side BBR passed. Across four receiver samples, video publish-to-decode P99 ranged from 246 to 294 ms and audio from 89 to 104 ms. Only decoded frames count.

### 6.4 Sustained SFrame delivery to 100 subscribers

[MoonQUIC `c4e934b`](https://github.com/websprit/moonquic/commit/c4e934bcfb544ec9bb8a836149626044ed469175) follows [MsQuic](https://github.com/microsoft/msquic/blob/52cd4a7521c767edb4f94407e45c4f8db59e017d/src/core/bbr.c#L809-L869) in requiring evidence of a new flight before counting another stalled bandwidth round. On a single OrbStack K8s node, one ingress worker and five subscriber workers used BBR. Five receiver processes handled 20 clients each. Each client independently decrypted and verified 10 Mbps video at 50 fps. The bidirectional proxies simulated 5% loss, 60 ms RTT, ±8 ms jitter and 2% reordering. Latencies are in milliseconds. The slowest peer column shows the highest per-peer scheduled P99.

| Seed | Seconds | Delivered | Offered Mbps | Write P99 | Scheduled P99 | Slowest peer P99 | Max | ≥1 s |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 20261210 | 60 | 300,000/300,000 | 10.00 | 387 | 440 | 507 | 802 | 0 |
| 20261211 | 60 | 300,000/300,000 | 10.00 | 385 | 452 | 542 | 880 | 0 |
| 20261213 | 60 | 300,000/300,000 | 10.00 | 392 | 450 | 557 | 824 | 0 |
| 20261230 | 100 | 500,000/500,000 | 9.99 | 396 | 444 | 522 | 930 | 0 |

The 1,400,000 deliveries had zero authentication errors and zero relay drops. No sample reached one second. The maximum was 930 ms at frame 4,967 of the 100-second run, with 187 ms before submission and 743 ms from submission through validation. The result applies only to these configurations, durations and seeds. The last run used a disjoint range of proxy seeds.

In K8s, `moon bench --release --target native sframe` includes one receiver keyring initialization and 100 authenticated decryptions with replay checks per iteration. Reusing the key schedule and metadata prefix reduced time for 80 B frames from 375.59 to 204.71 µs and for 1,200 B frames from 1.53 to 1.36 ms. The change for 25,000 B frames was small at 26.29 to 26.04 ms.

Two bidirectional Google Chrome 159 calls passed under the same impairment profile. Across four receiver samples, publish-to-decode P99 for decoded frames was 256.3–351 ms for video and 93.5–103.1 ms for audio. Each direction produced 63–102 decoded video frames in about five seconds. Opus output timestamps differed from the corresponding input timestamps by up to 1,180 ms. The script matched input packets in order and measured elapsed time between publication and decoder callbacks. Chrome used its own QUIC controller and the server used BBR.

### 6.5 Higher loss with SFrame and browser output

The same 100 × 25,000 B authenticated receive benchmark on OrbStack K8s took 26.65 and 26.96 ms with the previous AES path, and 22.24 and 20.86 ms with the four-block adapter. The mean fell 19.6%. Both paths use MoonCrypt 0.5.3 for GCM authentication.

[MoonQUIC `46d343e`](https://github.com/websprit/moonquic/commit/46d343e83c1b5f9659f82d9754e6f4e23ad88f40) prepares the built-in AES ciphers per 1-RTT direction and adjusts recovery pacing and reordering after feedback. In a 20-second comparison at 10% loss with seed 20261230, ten receiver processes and six relay workers, publisher lag P99 fell from 2,715 to 140 ms and scheduled P99 from 3,005 to 463 ms. Both versions delivered all 100,000 objects. Offered load rose from 8.81 to 10.00 Mbps. UDP receive-buffer errors also varied between runs. The comparison includes all changes and host scheduling effects. A separate check with the original five receiver processes and the same seed reduced scheduled P99 from 1,911 to 452 ms. Both runs delivered 100,000 objects. The number reaching one second fell from 47,441 to zero.

The 60-second runs below use 100 subscribers, 10 Mbps, 60 ms RTT, ±8 ms jitter and 2% reordering. Five receiver processes serve the 5% case. Ten serve the higher-loss cases, sharing the same five downstream relay workers in pairs. The sixth worker owns the publication. Times in milliseconds start at the intended publication time and include authentication. The lag column measures only the wait before submission.

| Loss | Seed | Delivered | Offered Mbps | Lag P99 | Scheduled P99 | Slowest peer P99 | Max | ≥1 s |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| 5% | 20261230 | 300,000/300,000 | 10.00 | 85 | 349 | 381 | 674 | 0 |
| 8% | 20261210 | 300,000/300,000 | 10.00 | 84 | 420 | 819 | 980 | 0 |
| 8% | 20261230 | 300,000/300,000 | 10.00 | 60 | 386 | 411 | 772 | 0 |
| 10% | 20261210 | 300,000/300,000 | 10.00 | 75 | 416 | 455 | 773 | 0 |
| 10% | 20261230 | 300,000/300,000 | 10.00 | 83 | 427 | 481 | 956 | 0 |

Google Chrome 159 used WebTransport, 720p camera video, Opus and bidirectional SFrame with server-side BBR. Each 15-second sample has a one-second matching tail. Percentages show the range across two directions for frames published in the live window. Maximum output gaps include the start and end of that window.

| Loss | Video decoded % | Drawn % | Max draw gap (ms) | Audio decoded % | PCM queued % | Max queue gap (ms) |
|---|---:|---:|---:|---:|---:|---:|
| 5% | 98.6–99.7 | 91.3–98.0 | 294.6 | 94.4–94.7 | 94.4–94.7 | 124.8 |
| 8% | 81.2–98.6 | 64.7–88.0 | 586.3 | 87.9–92.7 | 87.9–92.7 | 147.8 |
| 10% | 78.7–86.3 | 61.9–72.0 | 679.8 | 86.7–88.1 | 86.7–88.1 | 142.0 |

A separate 30-second call at 10% loss had maximum draw and PCM enqueue gaps of 572.3 and 142.0 ms. A hidden reference can restore decoding without a draw. Audio callbacks can fire with a suspended context. The original 8% run had no PCM enqueues in either direction. The output gate checks actual queue admissions and canvas draws. It cannot verify speaker output. These samples do not guarantee a bound on other networks or longer calls.

---

<a id="reproduce-benchmarks"></a>

## 7. Reproducing Benchmarks

```bash
# 1. Single-core encrypted UDP loopback throughput
./scripts/bench_phase2_udp.sh

# 2. Relay 1-to-100 fan-out latency, 0-alloc check & per-connection memory
./scripts/bench_phase4_relay.sh

# 3. Multi-worker cluster cascade & migration benchmark
./scripts/bench_phase5_cluster.sh

# 4. Headless Chrome WebTransport + WSS meeting E2E
./examples/04_browser_meeting_demo.sh --e2e

# 5. Measure Wasm-GC SDK binary size
./scripts/build_web_wasm.sh

# 6. Quick smoke, full 36-cell matrix and 16-cell loss and RTT sweep
QUICK=1 ./scripts/bench_netem_matrix.sh
OUT_JSON=netem.json ./scripts/bench_netem_matrix.sh
SWEEP=1 OUT_JSON=sweep.json ./scripts/bench_netem_matrix.sh
PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=cell.json ./scripts/bench_netem_matrix.sh
NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=long.json ./scripts/bench_netem_matrix.sh
NETEM_CC=bbr NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr.json ./scripts/bench_netem_matrix.sh
for seed in 20261209 20261210 20261211 20261212 20261213 20261214; do
  SEED="$seed" NETEM_CC=bbr NETEM_FRAMES=500 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON="bbr-$seed.json" ./scripts/bench_netem_matrix.sh
done
NETEM_CC=bbr NETEM_FRAMES=1000 SEED=20261211 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr-long.json ./scripts/bench_netem_matrix.sh
NETEM_CC=bbr NETEM_FRAMES=20 SEED=20261209 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 REQUIRE_FULL_DELIVERY=1 OUT_JSON=bbr-fanout.json ./scripts/bench_netem_matrix.sh
for seed in 20261210 20261211 20261213; do
  SEED="$seed" NETEM_CC=bbr NETEM_FRAMES=3000 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=1 \
    NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 REQUIRE_SUBSECOND=1 NETEM_REPORT_DIR="long-$seed" \
    OUT_JSON="long-$seed.json" ./scripts/bench_netem_matrix.sh
done
NETEM_CC=bbr NETEM_FRAMES=5000 SEED=20261230 PROFILE=loss5_rtt60_reord2 SUBS=100 MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_SPLIT_RELAY=1 REQUIRE_SUBSECOND=1 NETEM_REPORT_DIR=long-20261230 OUT_JSON=long-20261230.json ./scripts/bench_netem_matrix.sh
for loss in 8 10; do
  for seed in 20261210 20261230; do
    label="bbr-sframe-loss$loss-$seed"
    SEED="$seed" NETEM_CC=bbr PROFILE="loss${loss}_rtt60_reord2" NETEM_FRAMES=3000 SUBS=100 MBPS=10 SFRAME=1 \
      NETEM_SHARDS=10 NETEM_SPLIT_RELAY=1 NETEM_RECEIVERS_PER_RELAY=2 REQUIRE_SUBSECOND=1 \
      NETEM_REPORT_DIR="$label" OUT_JSON="$label.json" ./scripts/bench_netem_matrix.sh
  done
done
NETEM_WINDOW=24 NETEM_FRAMES=500 PROFILE=loss1_rtt30 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=fixed.json ./scripts/bench_netem_matrix.sh
NETEM_DELIVERY_MS=500 NETEM_FRAMES=100 PROFILE=loss5_rtt60_reord2 SUBS=1 MBPS=10 SFRAME=0 OUT_JSON=live.json ./scripts/bench_netem_matrix.sh

# 7. In-process fan-out, SFU scheduling and multi-process delivery
moon build --release --target native bench/phase4_relay_bench
for trial in 1 2 3; do
  for n in 100 500 1000; do
    _build/native/release/build/websprit/lunacast/bench/phase4_relay_bench/phase4_relay_bench.exe latency "$n"
  done
done
moon bench --target native server/sfu_schedule_wbtest.mbt
./scripts/bench_worker_scale.sh

# 8. Requires redis-server on PATH. Optionally set LUNACAST_REDIS_SOAK to 30m, 1h, 6h or 24h
LUNACAST_TEST_REDIS=1 moon test --target native server/route_redis_test.mbt
```
