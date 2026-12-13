# Native QUIC delivery under loss · 2026-12-13

[简体中文](./media-quic-20261213.zh-CN.md) · [316 cases](./media-quic-20261213.csv) · [44 groups](./media-quic-groups-20261213.csv) · [Chrome playback](./media-recovery-20261213.md) · [Runbook](../media-recovery.md)

**MoonQUIC delivered all 45,000 frames across nine ten-subscriber trials.** At 20% loss it received 93.8 Mbps with a 579 ms P99. Five frames still took at least a second from scheduled publication. The 100-subscriber test below shows a much larger tail. These are native relay measurements on a shared host. The optional stream policy was off.

## Ten subscribers with SFrame and BBR

| Loss | Server | Full trials | Verified / expected | Delivery | RX Mbps | P99 ms | Worst subscriber P99 ms | ≥1 s | Verification rejects |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 5% | MoonQUIC | 3/3 | 15,000/15,000 | 100.00% | 97.5 | 306 | 389 | 0 | 0 |
| 5% | MsQuic | 2/3 | 14,999/15,000 | 99.99% | 92.5 | 1,941 | 2,824 | 1,813 | 1 |
| 5% | quiche | 3/3 | 15,000/15,000 | 100.00% | 96.1 | 716 | 930 | 2 | 0 |
| 5% | picoquic | 3/3 | 15,000/15,000 | 100.00% | 97.2 | 328 | 351 | 0 | 0 |
| 10% | MoonQUIC | 3/3 | 15,000/15,000 | 100.00% | 97.0 | 411 | 427 | 0 | 0 |
| 10% | MsQuic | 0/3 | 14,527/15,000 | 96.85% | 54.1 | 4,121 | 4,745 | 12,556 | 374 |
| 10% | quiche | 0/3 | 14,964/15,000 | 99.76% | 55.4 | 6,416 | 7,553 | 9,226 | 0 |
| 10% | picoquic | 3/3 | 15,000/15,000 | 100.00% | 96.5 | 466 | 760 | 0 | 0 |
| 20% | MoonQUIC | 3/3 | 15,000/15,000 | 100.00% | 93.8 | 579 | 688 | 5 | 0 |
| 20% | MsQuic | 0/3 | 12,307/15,000 | 82.05% | 45.4 | 7,805 | 8,900 | 12,199 | 437 |
| 20% | quiche | 0/3 | 4,403/15,000 | 29.35% | 16.1 | 15,238 | 16,121 | 3,336 | 0 |
| 20% | picoquic | 0/3 | 3,576/15,000 | 23.84% | 13.8 | 10,659 | 12,100 | 2,680 | 0 |

Each trial sent 500 frames at 50 fps, with 25,000 payload bytes per frame and a 10 Mbps target per subscriber. A bidirectional UDP proxy applied the indicated random loss, 60 ms RTT, 8 ms jitter and 2% reordering from the handshake onward. The server used each engine’s BBR implementation. Clients used MoonQUIC BBR. The runner rotated server order across seeds 20261209–20261211.

RX is aggregate verified payload divided by media time, including up to 8 s of drain and excluding setup. P99 measures actual write to receipt. Both columns take the median of the three trial values, including incomplete trials. Worst subscriber P99 is the maximum over trials and receivers. The ≥1 s count starts at scheduled publication and includes publisher backlog. Only received frames have latency samples. Read the tail alongside missing frames and SFrame rejections.

## Coverage and exceptions

The export contains **288 complete cases, 21 partial deliveries and 7 cases with verification errors**. All 316 cases reported counts. A complete case requires every expected frame and zero verification errors. The 812 SFrame rejections occurred with MsQuic as server. The client counter alone cannot identify their cause. Eighteen subscriber connections closed early in the 20% picoquic trials.

| Suite | Workload | Complete | Frames ≥1 s |
| --- | --- | ---: | ---: |
| `loss` | 5%, 10%, 20% loss, 500 frames, three seeds | 20/36 | 41,817 |
| `classic` | Default server CC or BBR, 1 or 10 subscribers, 125 frames, three seeds | 60/72 | 4,225 |
| `full` | 1/10/100 subscribers × 2/10 Mbps × 0/1/5% loss × SFrame off/on, 20 frames | 144/144 | 24,144 |
| `sweep` | 0/1/3/5% loss × 10/50/100/200 ms RTT, 10 subscribers, 2 Mbps, SFrame off, 20 frames | 64/64 | 26 |

All 12 incomplete `classic` cases used the server default at 5% loss with ten subscribers. Out of 3,750 frames per engine, MoonQUIC (NewReno) delivered 20, MsQuic (Cubic) 1,456, quiche (Cubic) 1,336 and picoquic (NewReno) 1,470. With explicit BBR each delivered all 3,750 under the same workload.

The first MsQuic `full` invocation exited in case 31 (5% loss, ten subscribers, 10 Mbps, SFrame off) before exporting JSON. The cause was undetermined. A separate Pod using the same image reran the entire suite and delivered every frame in 36/36 cases. Only this complete export went into the CSV. No individual cases were picked across runs.

### One hundred subscribers at 5% loss

One `full` case per engine with BBR, SFrame and 10 Mbps per subscriber. Each delivered 2,000/2,000 frames. The 20-frame source spans only 400 ms at the target rate, so these figures describe short bursts. Use the individual cells for engine comparisons because `full` and `sweep` group medians mix workloads.

| Server | RX Mbps | P99 ms | Worst subscriber P99 ms | ≥1 s | Max from schedule ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| MoonQUIC | 152.4 | 1,196 | 1,215 | 1,239 | 2,237 |
| MsQuic | 101.3 | 2,130 | 2,489 | 1,707 | 3,567 |
| quiche | 102.3 | 2,192 | 2,379 | 1,670 | 3,600 |
| picoquic | 97.9 | 1,670 | 1,744 | 1,372 | 3,701 |

## Environment and reproduction

OrbStack Kubernetes, Linux arm64, 16 logical CPUs shared with Chrome tests and builds. Each case started fresh endpoints, queues and random generators with one relay worker. Linux UDP receive buffer errors were recorded in the shared network namespace, limiting attribution. The image used LunaCast `362eabe` plus local changes, MoonQUIC `7a7e132` and policy `off`. It predates the fixes for event track classification and timeout feedback on fragmented objects.

Run from `/src` in an isolated [all-engine validation Pod](../quic-engines.md). The strict runner reports missing frames as failures. The commands retain this failure status while collecting all suites. The exporter rejects missing JSON and incomplete grids. To export on the host, copy both directories and all eight matrix JSON files into one directory and point the exporter there.

```sh
out="$(mktemp -d)"
export LUNACAST_QUIC_MEDIA_POLICY=off
failed=0
moon run scripts/compare_quic_engines.mbtx -- "$out/loss" --loss || failed=1
moon run scripts/compare_quic_engines.mbtx -- "$out/classic" || failed=1
for engine in moonquic msquic quiche picoquic
do
  for suite in full sweep
  do
    scan=0
    [ "$suite" = sweep ] && scan=1
    NETEM_ENGINE="$engine" NETEM_SERVER_CC=bbr NETEM_CC=bbr SEED=20261209 \
      SKIP_BUILD=1 REQUIRE_FULL_DELIVERY=1 SWEEP="$scan" OUT_JSON="$out/$suite-$engine.json" \
      ./scripts/bench_netem_matrix.sh || failed=1
  done
done
python3 scripts/summarize_quic_matrix.py "$out" --csv "$out/media-quic-20261213.csv" \
  --summary "$out/media-quic-groups-20261213.csv" || failed=1
printf "%s\n" "$out"
test "$failed" -eq 0
```

## Final image on the clean path

The image with the keyframe feedback fix ran [six further 100-subscriber trials](./media-fanout-20261213.csv), outside the 316 cells. One worker and six workers each delivered 37,500/37,500 frames. Dividing received payload bits by elapsed time (`elapsed_ms`) gave median receive rates of 993.64 and 994.43 Mbps. Maximum scheduled-to-receipt times were 357 and 72 ms respectively. Each subscriber expected just 125 frames, limiting conclusions about sustained capacity.

```sh
for seed in 20261209 20261210 20261211; do
  for split in 0 1; do
    NETEM_ENGINE=moonquic NETEM_SERVER_CC=bbr NETEM_CC=bbr PROFILE=clean \
      SUBS=100 MBPS=10 SFRAME=1 NETEM_SHARDS=5 NETEM_SPLIT_RELAY="$split" \
      NETEM_FRAMES=125 SEED="$seed" REQUIRE_FULL_DELIVERY=1 REQUIRE_SUBSECOND=1 \
      OUT_JSON="fanout-$split-$seed.json" ./scripts/bench_netem_matrix.sh
  done
done
```
