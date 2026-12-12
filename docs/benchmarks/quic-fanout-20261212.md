# Four QUIC engines at 5%, 10% and 20% loss (2026-12-12)

[简体中文](./quic-fanout-20261212.zh-CN.md) · [Native CSV](./quic-fanout-20261212.csv) · [Chrome CSV](./quic-fanout-chrome-20261212.csv) · [MoonQUIC follow-up](./quic-tail-20261212.md) · [Implementation and build](../quic-engines.md)

The four engines completed setup in all 36 native trials. MoonQUIC delivered all 15,000 frames at each loss rate. At 20% loss, 9 of 12 Chrome calls met the output requirements. This comparison uses the same workload for all four servers. The separate MoonQUIC report covers its final build and longer calls.

## Throughput and sustained load with 100 subscribers

Local OrbStack Kubernetes on ARM64 Linux with 16 logical CPUs. One relay worker served 100 independent QUIC connections across five receiver processes. Each connection targeted 10 Mbps at 50 fps with 25,000 payload bytes per frame over reliable streams with SFrame. Seeds were 20261209–20261211. Receive throughput includes drain time. P99, throughput and process CPU are medians of three trials. The last column sums frames taking at least a second from scheduled publication.

| Engine or configuration | Frames per receiver | Full runs | RX Mbps | P99 ms | CPU ms | ≥1 s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC without EVP | 125 | 3/3 | 479.6 | 3343 | 5180 | 34024 |
| MoonQUIC | 125 | 3/3 | 994.8 | 81 | 1900 | 0 |
| MsQuic | 125 | 3/3 | 993.2 | 50 | 1190 | 0 |
| quiche | 125 | 3/3 | 994.4 | 35 | 1040 | 0 |
| picoquic | 125 | 3/3 | 990.9 | 45 | 1220 | 0 |
| MoonQUIC | 500 | 3/3 | 993.0 | 102 | 7160 | 108 |

The Linux server reuses OpenSSL 3 contexts and batches up to 16 UDP sends. The software control keeps batching and scheduling enabled. Pods shared a host and some suites overlapped. The aggregate target of 1 Gbps limits comparisons of peak capacity.

The first 60-second run with 3,000 frames per subscriber timed out under overlapping load. It recorded 26 UDP buffer errors and queue drops. Delivery was unknown. A sampled diagnostic run delivered 300,000 frames. After the other native suites ended, three repeats including the original seed delivered 900,000/900,000 frames at a median 999.8 Mbps with a maximum 162 ms from scheduled send. These repeats do not establish a single cause for the initial timeout.

## Native comparison under loss

Three trials per engine and loss rate, with 500 frames per receiver and ten receivers per trial. The two-way proxy applies loss, 60 ms RTT, 8 ms jitter and 2% reordering from handshake onward. Only the server engine changes. Each uses its BBR implementation, with MoonQUIC BBR clients. Receivers wait up to eight extra seconds. Delivery counts verified frames. P99 measures actual write to receipt for delivered frames. The CSV retains failures, missing frames and verification rejections. The three seeds were 20261209–20261211. The publisher sent 25,000-byte SFrame payloads at 50 fps. Rates and P99s are medians across trials. Worst subscriber P99 is the maximum across receivers and trials.

| Engine | Loss | Full / started / runs | Received / expected | Delivery | RX Mbps | P99 ms | Worst subscriber P99 ms | ≥1 s | Verification rejects |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 5% | 3/3/3 | 15000/15000 | 100.00% | 97.3 | 307 | 347 | 0 | 0 |
| MsQuic | 5% | 2/3/3 | 14998/15000 | 99.99% | 91.5 | 1617 | 2273 | 1840 | 2 |
| quiche | 5% | 3/3/3 | 15000/15000 | 100.00% | 96.5 | 803 | 1144 | 67 | 0 |
| picoquic | 5% | 3/3/3 | 15000/15000 | 100.00% | 97.2 | 339 | 591 | 0 | 0 |
| MoonQUIC | 10% | 3/3/3 | 15000/15000 | 100.00% | 96.7 | 388 | 441 | 0 | 0 |
| MsQuic | 10% | 0/3/3 | 14471/15000 | 96.47% | 53.7 | 4117 | 4698 | 12565 | 362 |
| quiche | 10% | 1/3/3 | 14869/15000 | 99.13% | 55.4 | 6812 | 8786 | 10066 | 0 |
| picoquic | 10% | 3/3/3 | 15000/15000 | 100.00% | 96.6 | 477 | 1064 | 13 | 0 |
| MoonQUIC | 20% | 3/3/3 | 15000/15000 | 100.00% | 94.7 | 545 | 583 | 0 | 0 |
| MsQuic | 20% | 0/3/3 | 12636/15000 | 84.24% | 47.3 | 8038 | 8830 | 12533 | 437 |
| quiche | 20% | 0/3/3 | 4649/15000 | 30.99% | 17.1 | 14993 | 15693 | 3502 | 0 |
| picoquic | 20% | 0/3/3 | 3671/15000 | 24.47% | 12.6 | 11234 | 12245 | 2573 | 0 |

Of 36 trials, 21 delivered every frame. At 10% and 20% loss the clients recorded 16 Initial restarts before acquiring handshake keys and one full reconnect before subscribing. The CSV distinguishes these as `initial_restarts` and `setup_retries`.

### Extra trials at 20%

The 20% group combines `main` and `confirm` with seeds 20261209–20261214. One MsQuic trial lacked a subscription acknowledgement. Only trials with media counts contribute to frame totals, throughput and latency. The first column of counts gives full deliveries, trials with media counts and attempts.

| Engine | Full / measured / run | Received / expected | Delivery | RX Mbps | P99 ms | ≥1 s | SFrame errors | Early closes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 6/6/6 | 30,000 / 30,000 | 100.00% | 94.2 | 549 | 0 | 0 | 0 |
| MsQuic | 0/5/6 | 20,765 / 25,000 | 83.06% | 45.6 | 7,822 | 20,555 | 774 | 0 |
| quiche | 0/6/6 | 9,130 / 30,000 | 30.43% | 17.4 | 15,060 | 6,822 | 0 | 0 |
| picoquic | 0/6/6 | 7,575 / 30,000 | 25.25% | 13.7 | 11,094 | 5,560 | 0 | 37 |

In four separate MoonQUIC checks at 20% loss (`verified` and `repeat`), one trial missed two frames. Together they delivered 19,998/20,000. The [final MoonQUIC runs](./quic-tail-20261212.md) use a rebuilt client and server.

### One subscriber

Each cell gives frames received out of 500 and write-to-receipt P99 in ms, using seed 20261209.

| Engine | 5% | 10% | 20% |
| --- | ---: | ---: | ---: |
| MoonQUIC | 500 / 305 | 500 / 425 | 500 / 546 |
| MsQuic | 500 / 1,403 | 500 / 2,357 | 408 / 8,084 |
| quiche | 500 / 430 | 500 / 1,364 | 126 / 14,625 |
| picoquic | 500 / 326 | 500 / 412 | 74 / 5,106 |

## Chrome two-way playback

Google Chrome 159 used WebTransport and SFrame. Sampling ran for ten seconds after both peers started decoding, with a one-second tail. For each peer, both live and matched counts had to average at least 25 audio enqueues and 10 canvas draws per second. Every output gap had to stay under one second. Enqueues cannot verify speaker output. For each trial we used the higher directional P99, lower draw match rate and lower published video bitrate, then took medians across trials. Maximum gaps span both directions and all trials.

| Engine | Loss | Passed / runs | Video kbps | Audio P99 ms | Draw P99 ms | Draw match | Max draw gap ms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 5% | 3/3 | 614.4 | 155.3 | 289.2 | 89.50% | 563.7 |
| MsQuic | 5% | 3/3 | 669.6 | 156.3 | 321.6 | 91.60% | 617.0 |
| quiche | 5% | 3/3 | 596.1 | 155.4 | 314.8 | 91.18% | 545.4 |
| picoquic | 5% | 3/3 | 587.0 | 169.8 | 320.1 | 92.02% | 599.6 |
| MoonQUIC | 10% | 3/3 | 313.0 | 179.5 | 342.8 | 86.97% | 537.3 |
| MsQuic | 10% | 3/3 | 350.7 | 171.9 | 360.1 | 86.55% | 493.7 |
| quiche | 10% | 3/3 | 348.1 | 181.0 | 394.6 | 81.59% | 724.8 |
| picoquic | 10% | 3/3 | 478.1 | 181.3 | 367.3 | 87.39% | 616.1 |
| MoonQUIC | 20% | 2/3 | 259.5 | 241.7 | 676.4 | 70.62% | 1152.3 |
| MsQuic | 20% | 3/3 | 283.1 | 222.3 | 508.8 | 67.51% | 637.3 |
| quiche | 20% | 2/3 | 287.6 | 227.5 | 571.4 | 52.10% | 1046.4 |
| picoquic | 20% | 2/3 | 282.8 | 252.7 | 534.6 | 71.88% | 1035.5 |

Across the three seeds per engine, Chrome passed 12/12 calls at 5%, 12/12 at 10% and 9/12 at 20%. P99 covers matched frames only. The camera may reduce bitrate or skip encoding under pressure. The test does not assess visual quality.

<a id="full-suites"></a>

## Test matrix

| Suite | Workload | MoonQUIC | MsQuic | quiche | picoquic |
| --- | ---: | ---: | ---: | ---: | ---: |
| full | 1/10/100 subscribers × 2/10 Mbps × 0/1/5% × SFrame on/off | 36/36 | 35/36 | 36/36 | 36/36 |
| sweep | 0/1/3/5% × 10/50/100/200 ms RTT | 16/16 | 16/16 | 16/16 | 16/16 |
| classic | Default CC and BBR, 125 frames | 15/18 | 15/18 | 15/18 | 15/18 |
| single | One subscriber at 5/10/20%, 500 frames | 3/3 | 2/3 | 2/3 | 2/3 |

The native CSV contains 369 trials. The four-engine comparison used one client binary. The `scale`, `software`, `sustained`, `prof60`, `verified` and `repeat` groups used the server with separate handling for EVP errors and authentication failures. Missing restart counts in sharded runs are blank. The Chrome CSV contains both directions of all 36 calls.

Counts show full deliveries over attempts. The full matrix delivered all frames in 143/144 cells. One MsQuic cell received 1,977/2,000 frames. All 64 sweep cells completed. The full and sweep suites sent 20 frames per subscriber. The sweep used ten subscribers at 2 Mbps without SFrame, jitter or reordering.

### Default congestion control and BBR

The table shows the 5% loss subset of `classic`. Ten subscribers each expected 125 SFrame objects at a target rate of 10 Mbps. The client always used BBR. Delivery covers all three seeds. P99 is the median for received frames across runs.

| Engine | Default | Default delivery | BBR delivery | Default P99 ms | BBR P99 ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | newreno | 0.80% | 100.00% | 4,490 | 308 |
| MsQuic | cubic | 38.13% | 100.00% | 9,560 | 1,682 |
| quiche | cubic | 37.04% | 100.00% | 9,473 | 585 |
| picoquic | newreno | 40.80% | 100.00% | 5,703 | 341 |

### Reproduction

Use the [all-engine validation image](../quic-engines.md) with the rebuilt benchmark. Use new output paths for each run. Strict commands exit nonzero on incomplete trials and still write the JSON. The two comparison commands run independently.

```sh
moon run scripts/compare_quic_engines.mbtx -- /tmp/loss --loss
moon run scripts/compare_quic_engines.mbtx -- /tmp/classic
```

For the full matrix, repeat with each engine and set `SWEEP=1` for the separate RTT sweep. The second command reproduces a single trial in the three-seed suite. Use 20261212–20261214 at 20% for the extra trials. Set `SUBS=1` for the single-receiver check.

```sh
NETEM_ENGINE=quiche NETEM_SERVER_CC=bbr NETEM_CC=bbr REQUIRE_FULL_DELIVERY=1 \
  OUT_JSON=/tmp/full-quiche.json ./scripts/bench_netem_matrix.sh
NETEM_ENGINE=quiche NETEM_SERVER_CC=bbr NETEM_CC=bbr REQUIRE_FULL_DELIVERY=1 \
  SUBS=10 MBPS=10 SFRAME=1 NETEM_FRAMES=500 PROFILE=loss20_rtt60_reord2 \
  SEED=20261209 OUT_JSON=/tmp/quiche-20.json ./scripts/bench_netem_matrix.sh
```

For clean fan-out, run the following command in the validation Pod.

```sh
NETEM_ENGINE=moonquic NETEM_SERVER_CC=bbr NETEM_CC=bbr PROFILE=clean SUBS=100 \
  MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_FRAMES=125 SEED=20261209 \
  REQUIRE_FULL_DELIVERY=1 OUT_JSON=/tmp/fanout.json ./scripts/bench_netem_matrix.sh
```

On the host, repeat for the three profiles, three seeds and four engines. Server credentials remain random. See [project benchmark commands](../performance.md#reproduce-benchmarks) for the remaining suites.

```sh
python3 scripts/bench_chrome_k8s.py --namespace YOUR_LOCAL_NAMESPACE \
  --image lunacast:validation-all --quic-engine quiche --quic-cc bbr \
  --profile loss20_rtt60_reord2 --netem-seed 20261209 --sample-seconds 10 --require-output
```
