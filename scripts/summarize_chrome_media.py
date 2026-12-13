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
import statistics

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


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("paths", type=Path, nargs="+")
    p.add_argument("--call", help="Filter a combined CSV on its call column")
    p.add_argument("--frames", action="store_true",
                   help="Count draws over 350 ms and recoveries before original receipt in --frame-trace files")
    args = p.parse_args()
    all_rows = []
    frames = Counter()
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
            else:
                all_rows.extend(rows)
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
