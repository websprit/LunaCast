"""Report per-leg timings for bench_chrome_k8s.py --group-trace CSVs.

Process each publisher and call independently. Control messages share a
reliable ordered stream in each direction, with independent request IDs.
Never infer a one-to-one mapping across an incomplete stream.
"""

import argparse
from collections import Counter, defaultdict
import csv
import gzip
import math
from pathlib import Path
import statistics
from typing import NamedTuple


class Event(NamedTuple):
    ms: float
    name: str
    value: str


def intervals(events):
    by_name = defaultdict(list)
    samples = defaultdict(list)
    for event in events:
        by_name[event.name].append(event)

    def fifo(left, right):
        if len(left) == len(right) and all(a.ms <= b.ms for a, b in zip(left, right)):
            return zip(left, right)
        return ()

    def record(stage, start, end):
        samples[stage].append(round(end.ms - start.ms, 1))

    requests = by_name["request"]
    if Counter(e.value for e in requests) == Counter(e.value for e in by_name["request_ok"]):
        # NetLog clock conversion and timestamps are in whole milliseconds.
        # Preserve raw stamps in the CSV and bound small clock inversions
        # only for interval reporting. Exclude inconsistent joins.
        first = {e.value: e.ms for e in by_name["quic_first"]}
        unique = len(first) == len(by_name["quic_first"]) == len(requests)
        repeats = {}
        for e in by_name["quic_repeat"]:
            repeats.setdefault(e.value, e.ms)
        for a, b in fifo(requests, by_name["receive"]):
            record("request_to_sfu", a, b)
            sent = first.get(a.value)
            if unique and sent is not None and a.ms - 5 <= sent <= b.ms:
                sent = max(a.ms, sent)
                samples["request_to_first_send"].append(round(sent - a.ms, 1))
                samples["first_send_to_sfu"].append(round(b.ms - sent, 1))
                repeat = repeats.get(a.value)
                if repeat is not None and sent <= repeat < b.ms:
                    samples["first_send_to_repeat_before_sfu"].append(round(repeat - sent, 1))
    for a, b in fifo(by_name["receive"], by_name["enqueue"]):
        record("sfu_to_enqueue", a, b)

    # Only compare direct feedback in streams with no other update source.
    if not any(by_name[k] for k in ("dynacast", "publisher_pause", "publisher_resume")):
        for a, b in fifo(by_name["enqueue"], by_name["publisher_request"]):
            record("enqueue_to_publisher", a, b)

    # A burst of requests may produce a single IDR. Count only isolated
    # requests followed by a forced encode before the next periodic IDR.
    waiting = []
    encodes = []
    for e in events:
        if e.name in ("publisher_request", "publisher_resume"):
            waiting.append(e)
        elif e.name in ("encode_forced", "encode_periodic"):
            encodes.append(e)
            if e.name == "encode_forced" and len(waiting) == 1 and waiting[0].name == "publisher_request":
                record("publisher_to_forced", waiting[0], e)
            waiting.clear()
    for a, b in fifo(encodes, by_name["publish_idr"]):
        if a.name == "encode_forced":
            record("forced_to_publish", a, b)

    # Media streams can reorder. Pair on actual group IDs only.
    published = defaultdict(list)
    received = defaultdict(list)
    for e in by_name["publish_idr"]:
        published[e.value].append(e)
    for e in by_name["receive_idr"]:
        received[e.value].append(e)
    for group, starts in published.items():
        if len(starts) == len(received[group]) == 1 and starts[0].ms <= received[group][0].ms:
            record("publish_to_receive", starts[0], received[group][0])
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("traces", nargs="+", type=Path)
    parser.add_argument("--call", help="Select a call in a combined event CSV")
    args = parser.parse_args()
    counts = Counter()
    samples = defaultdict(list)
    for path in args.traces:
        streams = defaultdict(list)
        open_trace = gzip.open if path.suffix == ".gz" else open
        with open_trace(path, "rt", newline="", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                if args.call and row.get("call") != args.call:
                    continue
                e = Event(float(row["offset_ms"]), row["event"], row["value"])
                if not math.isfinite(e.ms):
                    parser.error(f"{path} has a non-finite timestamp")
                streams[row.get("call"), row["publisher"]].append(e)
                counts[e.name] += 1
        for events in streams.values():
            if any(a.ms > b.ms for a, b in zip(events, events[1:])):
                parser.error(f"{path} has out-of-order events")
            for leg, times in intervals(events).items():
                samples[leg].extend(times)
    if not counts:
        parser.error("No matching events")
    print(" ".join(f"{name}={n}" for name, n in sorted(counts.items())))
    print("stage pairs median_ms p99_ms max_ms")
    for leg, times in sorted(samples.items()):
        times.sort()
        p99 = times[math.ceil(0.99 * len(times)) - 1]
        print(leg, len(times), f"{statistics.median(times):.2f}", p99, times[-1])


if __name__ == "__main__":
    main()
