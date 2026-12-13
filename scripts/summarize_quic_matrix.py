#!/usr/bin/env python3
"""Export the four-engine native netem suites from bench_netem_matrix.sh.

    python3 scripts/summarize_quic_matrix.py RUN_DIR --csv cells.csv --summary groups.csv

Select --suite loss, classic, full or sweep while other suites are running.
Missing, duplicate or mismatched cases invalidate the export. A recorded
benchmark error remains a case with unknown delivery, never a measured zero.

Group expected, received and missing count measured cases only. Delivery
is weighted by their expected frames. Throughput is
aggregate verified payload over media time including drain (wall time also
includes setup). Medians are across cases, including partial deliveries.
P99 medians are medians of per-case percentiles, never pooled percentiles.
Worst subscriber P99 is the maximum across cases and subscribers. Full
and sweep summarize mixed workloads per engine. Use the individual cells
to compare identical workloads. Blank counters mean unavailable.
"""

import argparse
from collections import defaultdict
import csv
from itertools import product
import json
import math
from pathlib import Path
from statistics import median
import sys


ENGINES = ("moonquic", "msquic", "quiche", "picoquic")
SUITES = ("loss", "classic", "full", "sweep")
SEEDS = (20261209, 20261210, 20261211)
FRAMES = dict(loss=500, classic=125, full=20, sweep=20)
NETWORKS = {
    "clean": (0, 0, 0, 0),
    "loss1_rtt30": (1, 30, 5, 0),
    **{f"loss{p}_rtt60_reord2": (p, 60, 8, 2) for p in (5, 10, 20)},
}
SWEEP = {f"loss{p}_rtt{r}": (p, r, 0, 0) for p, r in product((0, 1, 3, 5), (10, 50, 100, 200))}
CLASSIC = (
    ("bbr", "clean", 1), ("bbr", "clean", 10), ("bbr", "loss1_rtt30", 10),
    ("bbr", "loss5_rtt60_reord2", 10), ("default", "clean", 10),
    ("default", "loss5_rtt60_reord2", 10),
)
LOSS = tuple(("bbr", name, 10) for name, network in NETWORKS.items() if network[0] >= 5)
NETWORK_FIELDS = ("loss_pct", "rtt_ms", "jitter_ms", "reorder_pct")
CELL_FIELDS = ("profile", "subs", "bitrate_mbps", "sframe")
CC = ("bbr", "cubic", "newreno")
SERVER = ("server_cpu_ms", "server_rss_kb", "pacer_drops_delta", "udp_rcvbuf_errors_delta")
COUNTERS = ("auth_errors", "initial_restarts", "setup_retries", "closed_early", "scheduled_over_1s")
TIMES = ("publish_ms", "blocked_ms", "media_elapsed_ms", "elapsed_ms")
LATENCY = ("first_frame_p50_ms", "e2e_p50_ms", "e2e_p95_ms", "e2e_p99_ms",
           "scheduled_p99_ms", "scheduled_max_ms")
TRANSPORT = ("publish_lag_p99_ms", "worst_subscriber_p99_ms")
COLUMNS = (
    "suite", "source", "cell", "seed", "server_quic_engine", "requested_cc",
    "server_quic_cc", "quic_cc", *CELL_FIELDS, *NETWORK_FIELDS, "frames",
    "outcome", "expected", "received", "missing", "delivery_pct", "received_under_1s", *COUNTERS,
    "offered_mbps", "rx_mbps", "wall_rx_mbps", *LATENCY, *TRANSPORT,
    *TIMES, *SERVER, "metrics_status",
)


def plan(suite, seeds):
    """Use the planned dimensions, so a missing file cannot improve results."""
    if suite in ("loss", "classic"):
        workloads = LOSS if suite == "loss" else CLASSIC
        for (cc, profile, subs), engine, seed in product(workloads, ENGINES, seeds):
            source = f"{engine}-{cc}-{profile}-{subs}-{seed}.json"
            yield source, engine, cc, seed, {(profile, subs, 10, True)}
    else:
        if suite == "full":
            profiles = ("clean", "loss1_rtt30", "loss5_rtt60_reord2")
            cells = set(product(profiles, (1, 10, 100), (2, 10), (False, True)))
        else:
            cells = {(name, 10, 2, False) for name in SWEEP}
        for engine in ENGINES:
            yield f"{suite}-{engine}.json", engine, None, seeds[0], cells


def require(condition, message):
    if not condition:
        raise ValueError(message)


def number(obj, key, *, integer=False, optional=False):
    value = obj.get(key)
    if optional and value is None:
        return None
    valid = type(value) is int or (not integer and type(value) is float and math.isfinite(value))
    require(valid and 0 <= value < 2**63, f"invalid {key}")
    return value


def measure(obj, case):
    """Only export known numeric fields and enums. Raw errors may contain secrets."""
    require(obj.get("server_quic_engine") == case["server_quic_engine"], "engine mismatch")
    actual = obj.get("server_quic_cc")
    require(actual in CC and case["requested_cc"] in (None, "default", actual), "server CC mismatch")
    require(obj.get("metrics_status") in ("ok", "partial", "unavailable"), "invalid metrics status")
    case.update(server_quic_cc=actual, metrics_status=obj["metrics_status"])
    for key in SERVER:
        case[key] = number(obj, key, integer=True, optional=True)
    case["expected"] = case["frames"] * case["subs"]
    if "error" in obj:
        case["outcome"] = "error"
        return case

    require(obj.get("quic_cc") in CC, "invalid client CC")
    case["quic_cc"] = obj["quic_cc"]
    expected = case["expected"]
    received = number(obj, "received", integer=True)
    require(number(obj, "expected", integer=True) == expected >= received, "invalid delivery counts")
    pct = 100 * received / expected
    require(math.isclose(number(obj, "delivery_pct"), pct, abs_tol=1e-6), "delivery rate mismatch")
    case.update(received=received, missing=expected - received, delivery_pct=pct)
    for key in COUNTERS:
        case[key] = number(obj, key, integer=True, optional=key in ("initial_restarts", "scheduled_over_1s"))
    slow = case["scheduled_over_1s"]
    if slow is not None:
        require(slow <= received, "invalid slow frame count")
        case["received_under_1s"] = received - slow
    case["outcome"] = ("auth_failed" if case["auth_errors"] else "empty" if not received
                       else "partial" if received < expected else "complete")
    for key in (*TIMES, "offered_mbps"):
        case[key] = number(obj, key)
    require(case["media_elapsed_ms"] > 0 and case["elapsed_ms"] > 0, "invalid timing")
    # At 50 fps both 2 and 10 Mbps use an integral payload byte count.
    payload_kbits = received * case["bitrate_mbps"] * 1000 / 50
    case["rx_mbps"] = payload_kbits / case["media_elapsed_ms"]
    case["wall_rx_mbps"] = payload_kbits / case["elapsed_ms"]
    require(math.isfinite(case["rx_mbps"]) and math.isfinite(case["wall_rx_mbps"]), "invalid goodput")
    if received:
        for key in LATENCY:
            case[key] = number(obj, key)
        transport = obj.get("transport", {})
        require(isinstance(transport, dict), "invalid transport")
        for key in TRANSPORT:
            case[key] = number(transport, key, optional=True)
    return case


def read_cases(root, suite, seeds=SEEDS):
    directory = root / suite if suite in ("loss", "classic") else root
    for source, engine, cc, seed, cells in plan(suite, seeds):
        try:
            data = json.loads((directory / source).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            raise ValueError(f"{suite}/{source}: missing or unreadable JSON") from None
        try:
            require(isinstance(data, dict) and data.get("schema_version") == 2
                    and data.get("fps") == 50 and data.get("receive_tail_ms") == 8000
                    and data.get("seed") in (seed, str(seed)), "unexpected schema, timing or seed")
            require(isinstance(data.get("results"), list), "missing results")
            remaining = cells.copy()
            for index, obj in enumerate(data["results"], 1):
                require(isinstance(obj, dict) and isinstance(obj.get("profile"), str)
                        and type(obj.get("sframe")) is bool, "invalid cell")
                profile = obj["profile"]
                cell = (profile, number(obj, "subs", integer=True),
                        number(obj, "bitrate_mbps", integer=True), obj["sframe"])
                require(cell in remaining, "unexpected or duplicate cell")
                remaining.remove(cell)
                network = (SWEEP if suite == "sweep" else NETWORKS)[profile]
                require(tuple(number(obj, k, integer=True) for k in NETWORK_FIELDS) == network
                        and obj.get("frames") == FRAMES[suite], "network or frame count mismatch")
                case = dict(suite=suite, source=source, cell=index, seed=seed,
                            server_quic_engine=engine, requested_cc=cc, frames=FRAMES[suite])
                case.update(zip(CELL_FIELDS, cell))
                case.update(zip(NETWORK_FIELDS, network))
                yield measure(obj, case)
            require(not remaining, f"missing {len(remaining)} cells")
        except ValueError as exc:
            raise ValueError(f"{suite}/{source}: {exc}") from None


def summarize(cases):
    groups = defaultdict(list)
    for row in cases:
        mixed = row["suite"] in ("full", "sweep")
        groups[row["suite"], row["server_quic_engine"], row["requested_cc"], row["server_quic_cc"],
               None if mixed else row["profile"], None if mixed else row["subs"]].append(row)
    for (suite, engine, cc, actual, profile, subs), rows in groups.items():
        measured = [r for r in rows if r["outcome"] != "error"]
        observed = [r for r in measured if r["received"]]
        clients = sorted({r["quic_cc"] for r in measured})
        summary = dict(suite=suite, server_quic_engine=engine, requested_cc=cc,
                       server_quic_cc=actual, quic_cc="+".join(clients), profile=profile, subs=subs,
                       cases=len(rows), measured=len(measured), latency_cases=len(observed))
        for outcome in ("complete", "partial", "auth_failed", "empty", "error"):
            summary[outcome] = sum(r["outcome"] == outcome for r in rows)
        for key in ("expected", "received", "missing", *COUNTERS):
            if measured and all(r[key] is not None for r in measured):
                summary[key] = sum(r[key] for r in measured)
            else:
                summary[key] = None
        summary["delivery_pct"] = 100 * summary["received"] / summary["expected"] if measured else None
        for key in ("rx_mbps", "wall_rx_mbps", "e2e_p99_ms", "scheduled_p99_ms"):
            values = [r[key] for r in measured if key in r]
            summary[key + "_median"] = median(values) if values else None
        for key in ("scheduled_max_ms", "worst_subscriber_p99_ms"):
            values = [r[key] for r in observed]
            summary[key] = max(values) if values and None not in values else None
        yield summary


def write_csv(fp, rows, columns):
    def compact(value):
        if isinstance(value, float):
            return f"{value:.5f}".rstrip("0").rstrip(".")
        if isinstance(value, bool):
            return str(value).lower()
        return value

    writer = csv.DictWriter(fp, fieldnames=columns, lineterminator="\n")
    writer.writeheader()
    for row in rows:
        writer.writerow({k: compact(v) for k, v in row.items()})


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("root", type=Path)
    parser.add_argument("--csv", type=Path, required=True, help="per-case CSV")
    parser.add_argument("--summary", type=Path, help="group CSV (default stdout)")
    parser.add_argument("--suite", action="append", choices=SUITES, help="repeatable, default all")
    parser.add_argument("--seeds", nargs="+", type=int, default=SEEDS,
                        help="loss/classic seeds, first also used for full/sweep")
    args = parser.parse_args()
    if len(set(args.seeds)) != len(args.seeds) or min(args.seeds) < 0:
        parser.error("expected distinct nonnegative seeds")
    if args.summary and args.summary.resolve() == args.csv.resolve():
        parser.error("choose distinct CSV paths")
    try:
        cases = [r for suite in dict.fromkeys(args.suite or SUITES) for r in read_cases(args.root, suite, args.seeds)]
    except ValueError as exc:
        parser.error(str(exc))
    groups = list(summarize(cases))
    with args.csv.open("w", encoding="utf-8", newline="") as fp:
        write_csv(fp, cases, COLUMNS)
    if args.summary:
        with args.summary.open("w", encoding="utf-8", newline="") as fp:
            write_csv(fp, groups, groups[0].keys())
    else:
        write_csv(sys.stdout, groups, groups[0].keys())


if __name__ == "__main__":
    main()
