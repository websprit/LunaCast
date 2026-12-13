# Measuring media recovery in Chrome and local Kubernetes

English | [简体中文](./media-recovery.zh-CN.md)

Use these experiments to locate a long video freeze, change one mechanism at a time and check what the viewer gained or lost. Keep the same Chrome build, image, sample length and seeds across variants. Record unsuccessful calls. A lower P99 can come from drawing fewer frames or reducing resolution.

The runner opens two Google Chrome tabs with synthetic media, one camera layer per sender and SFrame over real WebTransport. The UDP proxy impairs both directions of the `netem` call, including setup. The other WebTransport and meeting checks run separately. The camera and repair options below apply to the test pair. The runner sets `LUNACAST_QUIC_MEDIA_POLICY` for the entire SFU process in the isolated Pod.

## Prepare one run

Start at the repository root in a clean checkout. Use a local OrbStack cluster with host access to Pod IPs, MoonBit, Docker, kubectl, Python 3, OpenSSL and Google Chrome. Set `CHROME_BIN` if Chrome is outside the default search path. The server uses the pinned [MoonQUIC fork](https://github.com/websprit/moonquic/commit/7a88fae53d953cf0b96d1c8f4a7c6ae1dd19a71a) at `7a88fae` ([draft PR #3](https://github.com/websprit/moonquic/pull/3)). Rebuild the host tools, web SDK and validation image together after a change.

```sh
git submodule update --init --recursive
moon build --release --target native cmd/lunacast bench/udp_netem_proxy
./scripts/build_web_wasm.sh
NS="lc-media-$(python3 -c 'import secrets; print(secrets.token_hex(5))')"
IMG="lunacast-validation:$NS"
OUT="$(mktemp -d)"
docker --context orbstack build --target validation -t "$IMG" .
kubectl --context orbstack create namespace "$NS"
printf "%s\n" "$OUT"
```

Keep the same shell for the examples. Each call creates a temporary Pod and Secret in the existing namespace and removes them on ordinary exit. The image must already be local. Give each trial a fresh short label without personal information. Save stdout, stderr and the actual exit status even if a check fails.

```sh
media_trial() {
  local prefix="$OUT/$1" impairment="$2" trial_seed="$3" rc=0
  shift 3
  test ! -e "$prefix.log" && test ! -e "$prefix.exit" || return 2
  python3 -u scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
    --quic-engine moonquic --quic-cc bbr --profile "$impairment" \
    --netem-seed "$trial_seed" --sample-seconds 30 --require-output "$@" \
    >"$prefix.log" 2>&1 || rc=$?
  printf "%s\n" "$rc" >"$prefix.exit"
  printf "%s exit=%s\n" "$prefix" "$rc"
  return "$rc"
}
```

`--quic-cc` sets the server controller. Omitting it selects the engine default. Check the actual server engine and controller in `CHROME_NETEM_PROFILE`. Chrome controls its own transport. See [QUIC engines](./quic-engines.md) for plugin images. The benchmark CLI accepts `--quic-media-policy` values other than `off` only with `moonquic`. These experiment flags belong to `scripts/bench_chrome_k8s.py`, separate from the `lunacast` server CLI.

## Stage 1 · Locate the delay

Run a baseline without tracing, then repeat with separate new CSV paths. Tracing changes CPU and disk load. Compare instrumented runs with other instrumented runs.

```sh
media_trial base loss10_rtt60_reord2 20261209
media_trial trace loss10_rtt60_reord2 20261209 \
  --frame-trace "$OUT/frames.csv" --group-trace "$OUT/groups.csv" \
  --media-trace "$OUT/media.csv" --trace-quic
python3 scripts/summarize_chrome_groups.py "$OUT/groups.csv"
python3 scripts/summarize_chrome_media.py "$OUT/media.csv"
```

| Profile | Impairment per direction |
| --- | --- |
| `loss1_rtt30` (default) | 1% random loss, 30 ms RTT, 5 ms jitter, no extra reordering |
| `loss5_rtt60_reord2`, `loss8_rtt60_reord2`, `loss10_rtt60_reord2`, `loss20_rtt60_reord2` | 5%, 8%, 10% or 20% random loss, 60 ms RTT, 8 ms jitter, 2% reordering |
| `burst120` | Add a complete outage for the last 120 ms of each 5 s cycle to `loss5_rtt60_reord2` |
| `dip384` | Add a 384 kbit/s limit for the last 3 s of each 10 s cycle to `loss5_rtt60_reord2`, with a 12,288-byte queue per direction and tail drop |

`--netem-seed` takes an unsigned 64-bit integer. Repeat with several seeds, alternating the order of variants. A seed fixes the random sequence. Timing and packet order still vary. Periodic profiles start at the first request of each UDP source. The two directions share an origin but have independent queues and random state. During a dip the proxy serializes UDP payload bytes before random loss, then releases any remaining backlog at recovery. It models separate links, without contention between subscribers.

`--sample-seconds` defaults to 5 and must be at least 5. Sampling starts after both tabs decode audio and video. A 1 s tail lets publications from the live window finish. `--require-output` checks both directions for at least 25 audio queue admissions and 10 canvas draws per second on average, in both live and matched counts. A gap of at least 1 s fails, including at the sample edges. Audio queue entry and canvas drawing exclude device and display buffering.

For setup problems, inspect `CHROME_NETEM_HANDSHAKE` before judging playback. With an explicit profile, `--handshake-batches N` adds N batches of four parallel openings after the call. `--handshake-mode sdk` uses the SDK. `direct` tries one native WebTransport opening per probe within 8 s. These probes stop before MOQT traffic.

### Read the traces together

| Flag | What to look for |
| --- | --- |
| `--frame-trace` | Match the two tabs by LOC presentation timestamp. Compare `queued`, `in_flight` and `admitted` with `written_ms`, `closed_ms`, `input_ms`, `decoded_ms` and `draw_ms`. A local write or close can finish before remote receipt. Rejected and undrawn frames keep their rows. |
| `--group-trace` | Follow keyframe requests from the receiving tab through the SFU to the publisher and back to the next IDR. `request_ok` marks local completion. Check `receive`, `enqueue` or `reject` on the SFU. With QUIC tracing the request’s last byte identifies its first send, repeats and detected loss. |
| `--media-trace` | Join sender, group and object IDs with each connection’s stream ID and receiver timestamps. Check `publish → uplink_first → in_first`, `in_last → out_last`, `out_first → tx_first`, `tx_first → downlink_first`, `out_last → wire` and `received → draw` separately. Use `publish_to_recovered` for repaired frames. Compare IDRs and first deltas. The `delta` summary also includes first deltas. |

Media CSV times use milliseconds from sample start. `wire_ms` marks the original complete frame at the receiving SDK before decryption. `recovered_ms` marks an authenticated repair. `received_ms` is the earliest available copy, accounting for deliberate holds. With repair disabled, `wire_ms` equals `received_ms` and `recovered_ms` is blank. The frame CSV adds the two extra columns during repair experiments. The media summary keeps older `out_last_to_received` data separate from `out_last_to_wire`.

`--trace-quic` requires a group or media trace. The runner locally parses a temporary Chrome NetLog for exactly two impaired WebTransport sessions and removes it when the temporary directory closes. `uplink_repeat_bytes` counts repeated STREAM ranges, and `uplink_lost_packets` counts Chrome loss declarations for a stream. A single packet can carry multiple streams. MoonQUIC reports `tx_bytes` and `tx_repeat_bytes` at STREAM packet construction. They exclude network headers and cannot establish UDP delivery. `tx_last_ms` can follow receipt.

`drain_ms` means FIN was submitted and the backend reported no buffered bytes. `expire_ms` marks an explicit reset by the stage 3 expiry policy. `drop_ms` covers other cleanup, including teardown. None proves what appeared on screen. Missing fields stay blank. Group traces include events before sampling. Both summary scripts accept several CSV or `.gz` inputs and `--call` for a combined file with a `call` column.

Check each stage’s pair count before reading the median, nearest-rank P99 or maximum. Forwarding can overlap ingress, and matched populations differ. Avoid adding stage percentiles. Keep Chrome and the Pod clocks aligned. If tracing fails, inspect partial CSVs, the image version and Pod log retention. Missing sessions, ambiguous IDs and truncated logs can prevent attribution. Keep raw logs and NetLogs private.

## Stage 2 · Test camera adaptation and send priority

```sh
media_trial fixed dip384 20261210 --measure-quality
media_trial adaptive dip384 20261210 --measure-quality --camera-resolution adaptive
media_trial ramp dip384 20261210 --measure-quality --camera-resolution adaptive-ramp
media_trial paced dip384 20261210 --measure-quality --camera-pacing
media_trial priority loss10_rtt60_reord2 20261209 --quic-media-policy priority
```

Compare the first four calls against `fixed`, and `priority` against `base`. Repeat on `burst120` and sustained loss with fresh labels. Use a longer sample for recovery after several cycles.

- `--camera-resolution` fixes the encoder at `720p` (default), `540p` or `360p`, with the same capture and track identity. `adaptive` starts at 720p. `adaptive-ramp` starts at 360p and one eighth of the target bitrate. Both can step between 720p, 540p, 360p and 270p at keyframe boundaries after sustained pressure or recovery. Check decoded sizes, video payload rate and live FPS together. In the meeting lobby, select Adaptive Single Layer under Video Quality. WebSocket fallback retains the gradual start and lacks the WebTransport backlog signal.
- `--camera-pacing` uses pending local WebTransport bytes and recent write completions to space early captures behind an IDR. It can skip a raw capture before encoding. Local occupancy is only a pressure signal. The QUIC controller still handles network pacing.
- `--measure-quality` compares sampled encoder inputs and timestamp-matched decoded video on a 320×180 luma grid. The tabs exchange references through an in-memory BroadcastChannel. PSNR uses pooled squared error and SSIM uses local blocks. Report aligned samples and references alongside scores. Missing frames, freezes, full-resolution detail and subjective quality need separate evidence.
- `--quic-media-policy priority` lets the SFU rank new and retransmitted stream data together. Control and key rotation keep rank 0, followed by audio (−1), keyframes (−2), object 0 on the subscribed room track `events-lc-idr-v1` (−3), requested camera repairs (−4), base video (−5), T1 (−6), higher layers (−7) and other auxiliary events (−8). In eight scheduling turns, six prefer priority, one offers fresh streams round robin and one advances the oldest retry. Idle queues lend turns. Flow control, pacing and probes still apply. This changes downlink ordering only.

## Stage 3 · Retire obsolete deltas and test encrypted repair

```sh
media_trial expire loss10_rtt60_reord2 20261209 --quic-media-policy expire
media_trial both loss10_rtt60_reord2 20261209 --quic-media-policy both
media_trial no_timeout loss10_rtt60_reord2 20261209 --quic-media-policy expire --video-delivery-ms 0
media_trial expire_trace loss10_rtt60_reord2 20261209 --quic-media-policy expire \
  --frame-trace "$OUT/expire-frames.csv" --group-trace "$OUT/expire-groups.csv" \
  --media-trace "$OUT/expire.csv" --trace-quic
python3 scripts/summarize_chrome_media.py "$OUT/expire.csv"
```

`expire` uses the current video subscription deadline, measured from the object’s arrival at the relay. `--video-delivery-ms` accepts 0–60000 ms, defaults to 500 and disables the deadline at 0. Changing it can also change ordinary queue expiry. Compare `off`, `priority`, `expire` and `both` with the same deadline first. `both` combines priority and expiry.

The extra reset applies only to a completed single-object stream with an explicitly marked dependent video frame, nonzero object ID, submitted FIN and outstanding bytes. Its deadline must have passed and the pacer must already have emitted a newer keyframe group for that subscription. The receiver may still be waiting for that keyframe. The policy leaves audio, keyframes, unmarked frames and shared streams alone. Compare `expire_ms`, repeated bytes, draw coverage and stalls before attributing any benefit.

The SFU also handles a separate timeout. If it forwarded the prefix of the current independent base-layer keyframe and an explicit subscription deadline resets the group before the remaining fragments arrive, it requests the next group with `NEW_GROUP_REQUEST`. Requests across subscribers coalesce per publication, at most once per 500 ms. A newer group, a complete keyframe or a publisher without dynamic groups suppresses the request. This protection remains active with the optional MoonQUIC policy set to `off`.

## Stage 4 · Recover a missing reference

### Fetch one object on demand

```sh
media_trial ramp_no_fetch loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority
media_trial fetch loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority --repair-ms 100 --key-recovery off
media_trial cache loss1_rtt30 20261218 --camera-resolution adaptive-ramp --repair-ms 100 \
  --repair-hold subscriber --media-trace "$OUT/cache.csv"
media_trial origin loss1_rtt30 20261218 --camera-resolution adaptive-ramp --repair-ms 100 \
  --repair-hold publisher --media-trace "$OUT/origin.csv"
python3 scripts/bench_chrome_k8s.py --namespace "$NS" --image "$IMG" \
  --quic-cc bbr --quic-media-policy priority --repair-fanout
```

The lobby’s `adaptive-repair` preset corresponds to `--camera-resolution adaptive-ramp --repair-ms 100 --key-recovery full`. Select it on both ends with SFrame and WebTransport. Ordinary meetings leave repair off. In the benchmark, omit `--repair-ms` for ordinary adaptive recovery or use `--repair-ms 100 --key-recovery off` to reproduce the original FETCH-only mode. A receiver considers requesting a missing delta only after two authenticated successors in the active group and a gap of 40–240 ms, as configured.

After normal FETCH authorization, the SFU checks its cache. On a miss it can combine requests from up to 32 subscribers for the same publisher, track and object with at least 400 ms remaining. A publisher retains up to 64 original ciphertexts of at most 16 KiB each for one second. It earns 10% of admitted video ciphertext bytes for replies, accumulating at most 32 KiB. This excludes SFU cache hits, protocol overhead and retransmissions. A receiver limits outstanding requests to eight and cancels after at most 500 ms. The minimum interval per track increases from 400 to at most 1,600 ms based on measured response times and timeouts. The SFU accepts at most 16 repair requests per second per receiving connection and keeps at most 16 unacknowledged reply streams there. Stopping one reply releases its queued payload independently of the other subscribers.

`CHROME_NETEM_REPAIR` separates responses, authenticated recoveries, late copies and duplicates. Check `decoded_ms` and `draw_ms` at the same timestamp for visible recovery. Both injection modes delay the original P5 by 843 ms in each direction. The subscriber holds it after wire receipt. The publisher holds it before WebTransport submission. Check `CHROME_NETEM_FETCH_PATHS` with media tracing. The separate `--repair-fanout` test connects one publisher and three receivers directly over WebTransport, delaying the upstream reply stream by another 60 ms to exercise coalescing. It adds no random loss.

Test `--repair-ms 100 --refresh-ms 200` separately for early next-group feedback on persistent gaps. Existing refresh timing remains the default. A publisher may coalesce repeated requests for the same target while encoding or just after admission. With `--key-recovery off` or `selective`, at 17/32 occupied slots it can temporarily lower the encoding target for a requested refresh to 70% for 250 ms with a 64 kbit/s floor. Encoded size can still vary.

Use `python3 scripts/summarize_chrome_media.py --frames "$OUT"/frames*.csv` for frame traces in publication order. Use one call per file or a `call` column. The counts cover draws over 350 ms, how many had an available copy by 350 ms, repaired pictures decoded before original receipt and later pictures drawn in the same group before original receipt. Missing wire times never count as an advance. Overlapping windows count each later draw once.

### Protect keyframes under send pressure

```sh
for variant in off selective budget full
do
  media_trial "idr_$variant" loss20_rtt60_reord2 20261217 --camera-resolution adaptive-ramp \
    --repair-ms 100 --key-recovery "$variant" --measure-quality --frame-trace "$OUT/frames-$variant.csv"
done
for shards in 1 2
do
  media_trial "tail_$shards" loss1_rtt30 20261218 --camera-resolution adaptive-ramp \
    --repair-ms 100 --key-recovery full --key-hold "$shards" --frame-trace "$OUT/tail-$shards.csv"
done
```

Each mode adds one mechanism to the preceding control. All four retain the original video track. Use the same SFU policy across modes, then repeat with `--quic-media-policy priority` or `both` to test downlink ordering. Run the `--camera-fec-pct` and temporal layer experiments separately.

| `--key-recovery` | Behavior added at each step |
| --- | --- |
| `off` (runner default) | Use only the original FETCH behavior configured by `--repair-ms`. |
| `selective` | Skip requests if a newer group is waiting, 17/32 local send slots are occupied or the reply is unlikely to beat the earliest successor deadline. After three consecutive requests on a track without a repair reaching the decoder, allow 20–45 ms more for the original. Cancel obsolete requests when the original authenticates or a new keyframe reaches the decoder. Publishers favor pending keyframes and decline cache-miss replies under critical pressure. With selective FETCH, WebTransport publishers prioritize audio, keyframes, keyframe parity, repair replies and ordinary deltas in that order. The SFU downlink policy is configured independently. |
| `budget` | Before encoding, use pending bytes, recent write completions and the previous keyframe size to target 320 ms of writes. Under light pressure, retain 85–100% of the target bitrate. At 11/32 occupied slots or 160 ms of estimated backlog, set the keyframe bitrate target to 75–90% of the current rate for 125 ms. At 17/32 slots or 260 ms, use 50–70% for 250 ms. The floor is 64 kbit/s. Encoded sizes can still vary. |
| `full` | After encoding, use the actual keyframe size and estimated remaining write capacity over 420 ms to allow at most two parity shards. A second parity shard requires at least four source shards. Busy senders allow at most one and critical senders none. Ordinary playback still works with the original video ciphertext alone. |

Parity covers camera keyframe ciphertext larger than 720 bytes and at most 16 KiB. Divide it into even shards of up to 720 bytes and compute P (XOR) and Q (weighted XOR) in GF(256). Each equation and its metadata have separate SFrame protection on an independent stream of the `events-lc-idr-v1` timeline. Per sender, cumulative serialized JSON bytes including Base64 cannot exceed 8% of admitted camera ciphertext bytes. Unused credit is capped at 2,400 bytes. Protocol overhead, retransmissions and the separate FETCH budget are excluded.

WebTransport delivers the original in order. The receiver sees only the contiguous prefix before a gap. With a readable SFrame header and just the last shard missing, either P or Q can complete the picture. Two missing trailing shards require both. An earlier gap can hide more data, requiring the original or a refresh. The receiver keeps up to 32 candidates for up to 600 ms each. Reconstructed ciphertext must still pass video authentication and replay checks.

`CHROME_NETEM_KEY` covers the entire call including warm-up. `keyParityZero/One/Two` count allowances after encoding. Check `paritySent` for actual sends. `recovered` counts authenticated keyframes. In the sample interval, `CHROME_NETEM_REPAIR` counts repaired frames submitted for decoding as `useful`. Its `lowYieldSkipped` includes deferred requests that may still be sent. Check the same frame’s timestamps to establish an earlier draw.

`--key-hold 1` or `2` delays the tail of one eligible keyframe per sender by 843 ms. Use `CHROME_NETEM_KEY_HOLD` to check authentication, decode and draw for the same timestamp before tail release and confirm deduplication of the eventual original. This flag excludes `--repair-hold`. Report injections separately from natural loss as in the [keyframe recovery comparison](./benchmarks/keyframe-recovery-20261213.md).

### Four-frame XOR and temporal scalability

```sh
media_trial xor loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority --camera-fec-pct 25 --camera-fec-window 4
media_trial xor_p5 loss1_rtt30 20261218 --camera-resolution adaptive-ramp \
  --camera-fec-pct 25 --camera-fec-window 4 --camera-fec-hold p5
media_trial layers loss20_rtt60_reord2 20261218 --camera-resolution adaptive-ramp \
  --measure-quality --quic-media-policy priority --temporal-layers 3
```

`--camera-fec-window 4` selects `events-lc-fec-v2-w4-<pct>`. Starting at P2, protect four contiguous deltas in the same group under one key spanning up to 320 ms. Three originals and the equation recover one missing picture. The window slides on insufficient credit and starts again after a successful send. At 11/32 occupied slots the maximum parity frequency halves. At 17/32 it stops. Use `p5` to test this window. Run FETCH and XOR separately.

`--temporal-layers 2` or `3` requires matching WebCodecs H.264 support on both peers. The SFU schedules using the LOC temporal ID. A receiver can skip a missing enhancement after 175 ms only when the dependency inside SFrame matches the submitted decoder chain. Check `CHROME_NETEM_TEMPORAL`, draw coverage, FPS and quality together. Both experiments are limited to the encrypted test pair and disabled in ordinary meetings.

### Two-party SFrame keyframe and first-delta experiment (v1)

```sh
media_trial fec_base loss5_rtt60_reord2 20261211 --measure-quality
media_trial fec loss5_rtt60_reord2 20261211 --measure-quality --camera-fec-pct 25
media_trial hold_key loss1_rtt30 20261211 --camera-fec-pct 25 --camera-fec-hold key \
  --frame-trace "$OUT/hold-key.csv" --media-trace "$OUT/hold-key-media.csv"
media_trial hold_delta loss1_rtt30 20261211 --camera-fec-pct 25 --camera-fec-hold delta \
  --frame-trace "$OUT/hold-delta.csv" --media-trace "$OUT/hold-delta-media.csv"
```

Use `--camera-fec-pct` only in the encrypted `netem` WebTransport room with `sender1` and `sender2` in `single720` mode. The default is 0 (disabled). Both peers need the same 1–25% setting. After the SFU accepts the local audio and video publications and the peer’s media authenticates, each endpoint advertises `events-lc-fec-v1-<pct>`. Repair starts when both matching publications appear in the room catalog. Normal meeting rooms, audio repair, Simulcast and WSS are outside the experiment.

Each group can protect its keyframe and first delta (objects 0 and 1) with one XOR equation over the two original SFrame ciphertexts. They must share a key ID, be at most 16 KiB each and have increasing timestamps at most 320 ms apart. A separate SFrame kind authenticates the equation and metadata on an MSF event timeline. One authenticated original plus the equation can reconstruct the other. With both missing, recovery waits. Reconstructed ciphertext must still pass the normal video authentication and replay checks. The receiver keeps at most eight groups for up to 2 s of eligibility.

The sender earns credit from admitted video ciphertext bytes. It charges the full serialized JSON event including Base64, with credit capped at one 24 KiB event. Once ready, the camera multiplies its scaled bitrate by `100 / (100 + pct)`, subject to a 64 kbit/s floor. Busy writes, insufficient credit or oversized frames can skip protection. Check `100 × lifetimeParityBytes ≤ pct × lifetimeVideoBytes` per sender. This cap excludes transport framing and retransmissions. Snapshot deltas include the tail and may spend credit earned before sampling.

Inspect `CHROME_NETEM_FEC` from both tabs. Each must be ready, receive parity during the interval, report zero invalid repairs and stay in budget. A natural run can receive parity with zero recoveries. Reliable parity can arrive after the original and consume bandwidth. Recovery counts authenticated frames, which can still miss playout. Compare coverage, stalls, quality and payload rate with the no-repair run.

`--camera-fec-hold key` or `delta` requires a positive budget. Each endpoint temporarily withholds an original after observing it on the wire and before authentication. It releases the original after repair or a 1,200 ms timer. A successful injection requires both `heldRecovered` and `duplicates` on each side. An identical original can be suppressed after repair. Different ciphertext still faces normal verification. Report these as functional checks separately from natural loss and performance comparisons.

## Review failures and restore the baseline

```sh
python3 scripts/summarize_chrome_trials.py --csv "$OUT/trials.csv" "$OUT"/*.log
```

The exporter reads each named `.log` and its sibling `.exit`. To record absent logs too, pass the planned paths explicitly. Use a new output file. `strict_ok` requires the complete end-to-end checks, two successful first openings, strict output, requested experiment checks and exit code 0. `output_ok` alone covers playback. Read `result` for each trial, even if the exporter exits successfully. Keep failed rows and blank measurements. Check `defaults_used` when mixing older logs.

Each row uses the lower of the two directions for match rate, live video FPS, payload rate and quality, and the higher for latency and longest gap. Stall counts and repair counts sum both directions. P99 includes only matched publications. Keep the denominator and live progress next to the tail. For a separate native relay comparison, use the [four-engine instructions](./quic-engines.md) and `python3 scripts/summarize_quic_matrix.py RUN_DIR --csv cells.csv --summary groups.csv`. That script expects `loss/`, `classic/`, `full-<engine>.json` and `sweep-<engine>.json`. Add `--suite loss` to summarize only that suite. Native verified delivery measures a different endpoint from Chrome drawing.

To restore the baseline, start a fresh call with `--quic-media-policy off --camera-resolution 720p --video-delivery-ms 500 --camera-fec-pct 0 --repair-ms 0 --key-recovery off`. Omit pacing, hold, quality and trace flags. For a manually configured SFU, unset `LUNACAST_QUIC_MEDIA_POLICY`, `LUNACAST_TRACE_MEDIA` and `LUNACAST_TRACE_GROUP_UPDATES` and restart the process. After all trials, delete only the disposable namespace created above. Keep the local output directory for review.

```sh
kubectl --context orbstack delete namespace "$NS" --wait=false
```
