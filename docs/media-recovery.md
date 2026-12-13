# Measuring media recovery in Chrome and local Kubernetes

English | [简体中文](./media-recovery.zh-CN.md)

Use these experiments to locate a long video freeze, change one mechanism at a time and check what the viewer gained or lost. Keep the same Chrome build, image, sample length and seeds across variants. Record unsuccessful calls. A lower P99 can come from drawing fewer frames or reducing resolution.

The runner opens two Google Chrome tabs with synthetic media, one camera layer per sender and SFrame over real WebTransport. The UDP proxy impairs both directions of the `netem` call, including setup. The other WebTransport and meeting checks run separately. The camera and repair options below apply to the test pair. The runner sets `LUNACAST_QUIC_MEDIA_POLICY` for the entire SFU process in the isolated Pod.

## Prepare one run

Start at the repository root in a clean checkout. Use a local OrbStack cluster with host access to Pod IPs, MoonBit, Docker, kubectl, Python 3, OpenSSL and Google Chrome. Set `CHROME_BIN` if Chrome is outside the default search path. The server uses the pinned [MoonQUIC fork](https://github.com/websprit/moonquic/commit/7a7e132117b86b7466d4612437c4722e1eaa9266) at `7a7e132` ([draft PR #3](https://github.com/websprit/moonquic/pull/3)). Rebuild the host tools, web SDK and validation image together after a change.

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
- `--quic-media-policy priority` lets the SFU rank new and retransmitted stream data together. Control and key rotation keep rank 0, followed by audio (−1), video keyframes (−2), other video (−3) and auxiliary events (−4). In eight scheduling turns, six prefer priority, one offers fresh streams round robin and one advances the oldest retry. Idle queues lend turns. Flow control, pacing and probes still apply. This changes downlink ordering only.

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

### Two-party SFrame repair experiment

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

To restore the baseline, start a fresh call with `--quic-media-policy off --camera-resolution 720p --video-delivery-ms 500 --camera-fec-pct 0`. Omit pacing, hold, quality and trace flags. For a manually configured SFU, unset `LUNACAST_QUIC_MEDIA_POLICY`, `LUNACAST_TRACE_MEDIA` and `LUNACAST_TRACE_GROUP_UPDATES` and restart the process. After all trials, delete only the disposable namespace created above. Keep the local output directory for review.

```sh
kubectl --context orbstack delete namespace "$NS" --wait=false
```
