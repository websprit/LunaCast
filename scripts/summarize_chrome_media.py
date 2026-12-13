"""Summarize --media-trace CSV files. Packet construction is not an ACK.

These stages overlap because the SFU forwards chunks immediately. Preserve
missing events and the independent denominator of each stage. In particular,
a retransmission can come after successful receipt. Never subtract tx_last
from received, or add individual stage percentiles.
"""

import argparse
from collections import Counter
import csv
import gzip
import math
from pathlib import Path
import re
import statistics
import sys

STAGES = (
    ("publish", "uplink_first"),
    ("uplink_first", "in_first"),
    ("publish", "in_last"),
    ("in_first", "in_last"),
    ("in_first", "out_first"),
    ("in_last", "out_last"),
    ("out_first", "tx_first"),
    ("tx_first", "downlink_first"),
    ("out_last", "wire"),
    ("publish", "recovered"),
    ("publish", "received"),
    ("received", "draw"),
    ("publish", "draw"),
)
DIRECTION_STAGES = (*STAGES, ("publish", "wire"))


def elapsed(r, a, b):
    start, end = r.get(a + "_ms"), r.get(b + "_ms")
    if not start or not end:
        return None
    dt = float(end) - float(start)
    if not math.isfinite(dt):
        raise ValueError("Non-finite timestamp")
    if dt < -5:
        raise ValueError(f"Clock or stream mismatch ({a} to {b}, {dt:.1f} ms)")
    return max(0, round(dt, 2))


def durations(rows, a, b):
    return sorted(ms for r in rows if (ms := elapsed(r, a, b)) is not None)


def summarize(rows):
    """Return paired count, median, nearest-rank P99 and maximum in milliseconds."""
    result = {}
    # Old CSVs only reported received_ms. Keep those pairs under the old
    # label. Never pair an original STREAM with arrival via a repair stream.
    legacy = [r for r in rows if "wire_ms" not in r]
    for a, b in (*STAGES, ("out_last", "received")):
        xs = durations(legacy if (a, b) == ("out_last", "received") else rows, a, b)
        if xs:
            result[f"{a}_to_{b}"] = (
                len(xs),
                round(statistics.median(xs), 2),
                xs[math.ceil(0.99 * len(xs)) - 1],
                xs[-1],
            )
    return result


def direction_counts(rows):
    """Summarize one two-way call, retaining unmatched publications.

    Compare the three consecutive intervals of *one* original transfer
    only when that original won the race. The longest interval is a
    location, not a causal diagnosis. Downlink includes delivery to JS.
    Both publishers contribute to the same distribution for each stage.
    The trial summary instead takes the worse of the two per-tab P99s.
    A first recovery is the first usable copy even when the original is
    missing. Slow early arrivals include repairs available within 350 ms.
    Repeat spans measure first to last transmission on repeated streams,
    including fresh fragments and probes. They can extend past receipt.
    down_repeat_to_wire measures out_last to wire for such streams.
    """
    counts = dict.fromkeys("""
        published drawn wire complete expired dropped up_observed tx_observed
        up_repeated down_repeated up_repeat_bytes down_repeat_bytes down_repeats
        recovered recovered_first slow slow_early slow_repair slow_up slow_sfu
        slow_down slow_tied slow_unknown slow_up_repeated slow_down_repeated
    """.split(), 0)
    stages = {f"{a}_to_{b}": [] for a, b in DIRECTION_STAGES}
    stages.update(up_repeat_span=[], tx_repeat_span=[], down_repeat_to_wire=[])
    seen = set()
    call = None
    for row in rows:
        if not seen:
            call = row.get("call")
        if call != row.get("call"):
            raise ValueError("Select one call per input with --call")
        if (row.get("publisher") not in ("sender1", "sender2") or not row.get("publish_ms")
                or "wire_ms" not in row or "recovered_ms" not in row):
            raise ValueError("Expected a current --media-trace CSV")
        key = (row["publisher"], int(row["group_id"]), int(row["object_id"]))
        if key in seen or min(key[1:]) < 0:
            raise ValueError("Invalid or duplicate media object")
        seen.add(key)
        for field, value in row.items():
            if field and field.endswith("_ms") and value and not math.isfinite(float(value)):
                raise ValueError("Non-finite timestamp")
        counts["published"] += 1
        for label, field in (("expired", "expire_ms"), ("dropped", "drop_ms"),
                             ("up_observed", "uplink_repeat_bytes"), ("tx_observed", "tx_repeat_bytes")):
            counts[label] += bool(row.get(field))
        up = int(row.get("uplink_repeat_bytes") or 0)
        down = int(row.get("tx_repeat_bytes") or 0)
        repeats = int(row.get("tx_repeats") or 0)
        if min(up, down, repeats) < 0 or bool(down) != bool(repeats):
            raise ValueError("Invalid STREAM repeat counters")
        counts["up_repeat_bytes"] += up
        counts["down_repeat_bytes"] += down
        counts["down_repeats"] += repeats
        counts["up_repeated"] += up > 0
        counts["down_repeated"] += down > 0

        segments = {f"{a}_to_{b}": elapsed(row, a, b) for a, b in DIRECTION_STAGES}
        if up:
            segments["up_repeat_span"] = elapsed(row, "uplink_first", "uplink_last")
        if down:
            segments["tx_repeat_span"] = elapsed(row, "tx_first", "tx_last")
            segments["down_repeat_to_wire"] = segments["out_last_to_wire"]
        for name, ms in segments.items():
            if ms is not None:
                stages[name].append(ms)
        parts = (segments["publish_to_in_last"], segments["in_last_to_out_last"],
                 segments["out_last_to_wire"])
        counts["complete"] += None not in parts
        draw = segments["publish_to_draw"]
        wire = segments["publish_to_wire"]
        repair = segments["publish_to_recovered"]
        arrival = segments["publish_to_received"]
        counts["drawn"] += draw is not None
        counts["wire"] += wire is not None
        counts["recovered"] += repair is not None
        first = repair is not None and arrival == repair and (wire is None or repair < wire)
        counts["recovered_first"] += first
        if draw is None or draw <= 350:
            continue
        counts["slow"] += 1
        if arrival is None:
            counts["slow_unknown"] += 1
        elif arrival <= 350:
            counts["slow_early"] += 1
        elif first:
            counts["slow_repair"] += 1
        elif arrival != wire or None in parts or repair == wire:
            counts["slow_unknown"] += 1
        elif parts.count(max(parts)) > 1:
            counts["slow_tied"] += 1
        else:
            leg = ("up", "sfu", "down")[parts.index(max(parts))]
            counts["slow_" + leg] += 1
            if (leg == "up" and up) or (leg == "down" and down):
                counts["slow_" + leg + "_repeated"] += 1
    if not seen:
        raise ValueError("No matching media samples")
    for label, values in stages.items():
        counts[label + "_n"] = len(values)
        counts[label + "_p99_ms"] = sorted(values)[math.ceil(.99 * len(values)) - 1] if values else None
    return counts


def frame_counts(rows, threshold=350):
    """Count visible progress in --frame-trace publication order, one call per file.

    A later delta can draw while the original reference is still in transit.
    Only count it once, even if two recovered references overlap. Missing
    wire timestamps provide no lower bound on the original's arrival.
    """
    counts = Counter(dict(published=0, drawn=0, slow_draws=0, arrived_by_threshold=0,
                          recovered=0, decoded_before_wire=0, drawn_before_wire=0,
                          following_draws_before_wire=0))
    windows = {}
    for row in rows:
        lane = row.get("call"), row["sender"]
        published = float(row["publish_ms"])
        if not math.isfinite(published) or row["keyframe"] not in ("0", "1"):
            raise ValueError("Invalid frame publication")
        last, intervals = windows.get(lane, (published, []))
        if published < last:
            raise ValueError("Expected one ordered frame trace per call")
        if row["keyframe"] == "1":
            intervals = []
        windows[lane] = published, intervals
        counts["published"] += 1
        draw = elapsed(row, "publish", "draw")
        received = elapsed(row, "publish", "received")
        if draw is not None:
            counts["drawn"] += 1
            if draw > threshold:
                counts["slow_draws"] += 1
                if received is not None and received <= threshold:
                    counts["arrived_by_threshold"] += 1
            if any(start <= float(row["draw_ms"]) < end for start, end in intervals):
                counts["following_draws_before_wire"] += 1
        recovered = elapsed(row, "publish", "recovered")
        if recovered is None:
            continue
        counts["recovered"] += 1
        wire = elapsed(row, "publish", "wire")
        decoded = elapsed(row, "publish", "decoded")
        if wire is not None and decoded is not None and recovered <= decoded < wire:
            counts["decoded_before_wire"] += 1
            intervals.append((float(row["decoded_ms"]), float(row["wire_ms"])))
            if draw is not None and decoded <= draw < wire:
                counts["drawn_before_wire"] += 1
    return counts


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("paths", type=Path, nargs="+")
    p.add_argument("--call", help="Filter a combined CSV on its call column")
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--frames", action="store_true",
                      help="Count draws over 350 ms and recoveries before original receipt in --frame-trace files")
    mode.add_argument("--directions", action="store_true",
                      help="Emit one CSV row per --media-trace file with stage coverage and slow draw attribution")
    args = p.parse_args(argv)
    all_rows = []
    frames = Counter()
    directions = {}
    for path in args.paths:
        read = gzip.open if path.suffix == ".gz" else open
        with read(path, "rt", newline="", encoding="utf-8") as f:
            rows = (
                r
                for r in csv.DictReader(f)
                if not args.call or r.get("call") == args.call
            )
            if args.frames:
                frames.update(frame_counts(rows))
            elif args.directions:
                trial = path.name.removesuffix(".gz").removesuffix(".csv").removesuffix(".media")
                if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", trial) or trial in directions:
                    p.error("Use unique plain trial names")
                try:
                    directions[trial] = direction_counts(rows)
                except (KeyError, TypeError, ValueError) as exc:
                    p.error(f"{trial}: {exc}")
            else:
                all_rows.extend(rows)
    if directions:
        writer = csv.DictWriter(sys.stdout, fieldnames=["trial", *next(iter(directions.values()))],
                                lineterminator="\n")
        writer.writeheader()
        for trial, counts in directions.items():
            writer.writerow(dict(trial=trial, **counts))
        return
    if args.frames and frames["published"]:
        for key, value in frames.items():
            print(key, value)
        return
    if not all_rows:
        p.error("No matching media samples")
    print("type stage pairs median_ms p99_ms max_ms")
    for name, condition in (
        ("idr", lambda r: r["keyframe"] == "1"),
        ("first_delta", lambda r: r["keyframe"] == "0" and r["object_id"] == "1"),
        ("delta", lambda r: r["keyframe"] == "0"),
    ):
        rows = [r for r in all_rows if condition(r)]
        if not rows:
            continue
        for key, stats in summarize(rows).items():
            print(name, key, *stats)
        for k in ("uplink_repeat_bytes", "tx_repeat_bytes", "drop_ms", "expire_ms"):
            observed = [float(r[k]) for r in rows if r.get(k)]
            print(
                name,
                k,
                "observed",
                len(observed),
                "nonzero",
                sum(x != 0 for x in observed),
                "of",
                len(rows),
            )


if __name__ == "__main__":
    main()
