#!/usr/bin/env python3
"""Export one sanitized Chrome netem trial per explicitly named .log and sibling .exit.

The two tabs are opposite receive directions. Use the lower match rate, live
FPS, published video payload kbps and quality scores, and the higher latency
and gap. Counts of stalls, decoded resolutions, quality samples, FEC,
repair and temporal events sum both tabs. Missing pairs leave metrics blank.
FEC counters span the two snapshots (including the drain). Budget enforcement
uses each publisher's lifetime parity/video byte ratio, before rounding.
Repair overhead uses total received repair bytes / total received video bytes.
KEY and SLIDING reports use cumulative parity and video bytes. Enforce
each 8% limit per sender, and export combined and worst sender overhead.
"""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import re

from bench_chrome_k8s import KEY_RECOVERY_MODES, NETEM_PROFILES, key_recovery_error
from e2e_chrome_meeting import (
    ADAPTIVE_COUNTERS, ADAPTIVE_PRESETS, KEY_BUDGET_COUNTERS, KEY_FEC_COUNTERS, KEY_FEC_MODES,
    IDR_COUNTERS, SLIDING_COUNTERS, key_counters_ok, key_hold_lead, sliding_counters_ok,
)

TABS = ("sender1", "sender2")
REPAIR_KEYS = """
requests timedOut responses recovered duplicates late invalid served missed
videoBytes servedBytes receivedBytes receivedVideoBytes targeted merged earlyRefresh fallback
""".split()
SELECTIVE_KEYS = ("useful", "cancelled", "lowYieldSkipped", "deadlineSkipped", "pressureSkipped")
REFRESH_KEYS = ("multiRefresh", "referenceRefresh")
KEY_METRICS = KEY_BUDGET_COUNTERS + KEY_FEC_COUNTERS + ("held", "heldRecovered")
TEMPORAL_KEYS = ("encoded", "base", "enhancement", "skipped", "invalid")


def column(prefix, key):
    name = re.sub(r"([A-Z])", r"_\1", key).lower()
    return name if name.startswith(prefix + "_") else prefix + "_" + name


FIELDS = """
trial profile seed loss_pct rtt_ms jitter_ms reorder_pct server_quic_engine server_quic_cc
media_policy camera_resolution camera_pacing video_delivery_ms measure_quality fec_pct fec_hold fec_window
repair_ms refresh_ms repair_hold temporal_layers key_recovery key_hold
defaults_used chrome sample_ms tail_ms require_output exit_code result strict_ok output_ok
handshake_reports first_ready ready_max_ms join_max_ms
video_matched_pct video_live_fps video_kbps video_draw_p99_ms max_video_gap_ms max_audio_gap_ms
audio_matched_pct audio_queue_p99_ms video_stalls_1s audio_stalls_1s video_stalls_1s_max audio_stalls_1s_max
decoded_720p decoded_540p decoded_360p decoded_other quality_reports quality_samples quality_references
quality_psnr_db quality_ssim fec_reports fec_ready fec_budget_ok fec_lifetime_overhead_max_pct
fec_video_bytes fec_parity_bytes fec_payload_bytes fec_parity_sent fec_parity_received
fec_recovered_key fec_recovered_delta fec_recovered_p5 fec_duplicates fec_late fec_invalid fec_held fec_held_recovered fec_held_expired
fec_pressure_skipped repair_reports repair_overhead_pct repair_useful_pct
""".split()
FIELDS += [column("repair", key) for key in (*REPAIR_KEYS, *SELECTIVE_KEYS, *ADAPTIVE_COUNTERS)]
FIELDS += ["key_reports", "key_budget_ok", "key_overhead_pct", "key_overhead_max_pct"]
FIELDS += [column("key", key) for key in KEY_METRICS + IDR_COUNTERS]
FIELDS += ["key_draw_lead_min_ms", "key_draw_lead_max_ms"]
FIELDS += ["idr_promote", "idr_demote", "idr_retry", "key_ack_skipped", "key_oversized"]
FIELDS += ["sliding_reports", "sliding_budget_ok", "sliding_overhead_pct", "sliding_overhead_max_pct"]
FIELDS += [column("sliding", key) for key in SLIDING_COUNTERS]
FIELDS += ["temporal_reports", *(column("temporal", key) for key in TEMPORAL_KEYS), "sha256"]
FIELDS += ["video_drawn_before_350ms_pct"]
FIELDS += ["video_publish_gap_max_ms", "uplink_close_ms", "uplink_held", "uplink_peak", "uplink_probes",
           "uplink_write_gap_max_ms"]
FIELDS += [column("repair", key) for key in ("singleSuccessor", *REFRESH_KEYS)]
FIELDS += ["isolated_draw_max_ms"]
# Earlier versions of the benchmark had fixed settings before logging these flags.
DEFAULTS = dict(camera_resolution="720p", camera_pacing=False, video_delivery_ms=500,
                media_policy="off", measure_quality=False, fec_pct=0, fec_window=0,
                repair_ms=0, refresh_ms=0, repair_hold=None, temporal_layers=1, key_recovery="off", key_hold=0)


def number(value, *, integer=False, low=0, high=2**64-1):
    if (type(value) not in (int, float) or (integer and type(value) is not int)
            or not low <= value <= high or not math.isfinite(value)):
        raise ValueError("invalid metric")
    return value


def flag(value):
    if type(value) is not bool:
        raise ValueError("invalid flag")
    return int(value)


def pair(items, key, reduce, **bounds):
    if len(items) != 2 or any(item.get(key) is None for item in items):
        return None
    return reduce(number(item[key], **bounds) for item in items)


def profile(row, data):
    name = data["profile"]
    if name not in NETEM_PROFILES or any(type(data[k]) is not int or data[k] != v
                                         for k, v in NETEM_PROFILES[name].items()):
        raise ValueError("unknown or conflicting profile")
    config = {**DEFAULTS, **data}
    row["uplink_close_ms"] = number(config.get("uplink_close_ms", 0), integer=True)
    if row["uplink_close_ms"] not in (0, 660, 980):
        raise ValueError("unknown uplink hold duration")
    for field, options in {
        "server_quic_engine": ("moonquic", "msquic", "quiche", "picoquic"),
        "server_quic_cc": ("newreno", "bbr", "cubic"),
        "media_policy": ("off", "priority", "expire", "both", "keyframe"),
        "camera_resolution": ("720p", "540p", "360p", "adaptive", "adaptive-ramp"),
        "fec_hold": (None, "key", "delta", "p5"),
        "repair_hold": (None, "subscriber", "publisher", "isolated"),
        "key_recovery": KEY_RECOVERY_MODES,
    }.items():
        if config.get(field) not in options:
            raise ValueError("invalid setting")
        row[field] = config.get(field)
    row.update(profile=name, seed=number(data["seed"], integer=True),
               camera_pacing=flag(config["camera_pacing"]), measure_quality=flag(config["measure_quality"]),
               video_delivery_ms=number(config["video_delivery_ms"], integer=True, high=60000),
               fec_pct=number(config["fec_pct"], integer=True, high=25),
               fec_window=number(config["fec_window"], integer=True, high=4),
               repair_ms=number(config["repair_ms"], integer=True, high=240),
               refresh_ms=number(config["refresh_ms"], integer=True, high=320),
               temporal_layers=number(config["temporal_layers"], integer=True, low=1, high=3),
               key_hold=number(config["key_hold"], integer=True, high=3),
               defaults_used="|".join(k for k in DEFAULTS if k not in data))
    if (row["fec_window"] not in (0, 4) or ((row["fec_window"] or row["fec_hold"]) and not row["fec_pct"])
            or (row["fec_hold"] and (row["fec_hold"] == "p5") != bool(row["fec_window"]))):
        raise ValueError("incompatible FEC options")
    if (0 < row["repair_ms"] < 40 or ((row["repair_hold"] or row["refresh_ms"]) and not row["repair_ms"])
            or (row["refresh_ms"] and row["refresh_ms"] <= row["repair_ms"])):
        raise ValueError("incompatible repair options")
    error = key_recovery_error(row["key_recovery"], row["key_hold"], repair_ms=row["repair_ms"],
                               camera_resolution=row["camera_resolution"], fec_pct=row["fec_pct"],
                               temporal_layers=row["temporal_layers"], repair_hold=row["repair_hold"])
    if error:
        raise ValueError(error)
    if row["media_policy"] != "off" and row["server_quic_engine"] != "moonquic":
        raise ValueError("media scheduling requires MoonQUIC")
    for field in ("loss-pct", "rtt-ms", "jitter-ms", "reorder-pct"):
        row[field.replace("-", "_")] = data[field]


def output(row, data):
    videos = [data[t]["video"] for t in TABS]
    draws = [v["output"] for v in videos]
    queues = [data[t]["audio"]["output"] for t in TABS]
    ok = True
    for kind, event, key, fps, streams in (("video", "draw", "drawn", 10, draws),
                                            ("audio", "queue", "queued", 25, queues)):
        for t, stream in zip(TABS, streams):
            published = number(data[t][kind]["published"], integer=True)
            matched = number(stream["matched_" + key], integer=True, high=published)
            live = number(stream[event + "_callbacks"], integer=True)
            expected = round(100 * matched / published, 2) if published else None
            if stream["matched_" + event + "_pct"] != expected:
                raise ValueError("inconsistent output match")
            if min(matched, live) < fps * (row["sample_ms"] // 1000):
                ok = False
        row[kind + "_matched_pct"] = pair(streams, f"matched_{event}_pct", min, high=100)
        row[f"{kind}_{event}_p99_ms"] = pair(streams, f"matched_publish_to_{event}_p99_ms", max)
        gap = row[f"max_{kind}_gap_ms"] = pair(streams, event + "_gap_max_ms", max)
        stalls = row[kind + "_stalls_1s"] = pair(streams, event + "_stalls_1s", sum, integer=True)
        row[kind + "_stalls_1s_max"] = pair(streams, event + "_stalls_1s", max, integer=True)
        if gap is None or gap >= 1000 or stalls != 0 or row[f"{kind}_{event}_p99_ms"] is None:
            ok = False
    row["video_publish_gap_max_ms"] = pair(videos, "publish_gap_max_ms", max)
    if row["uplink_close_ms"] or any("uplink" in v for v in videos):
        counters = [v["uplink"] for v in videos]
        if not row["uplink_close_ms"] or any(
                number(c["hold_ms"], integer=True) != row["uplink_close_ms"] for c in counters):
            raise ValueError("inconsistent uplink experiment")
        for field, combine in (("held", sum), ("peak", max), ("probes", sum)):
            row["uplink_" + field] = combine(number(c[field], integer=True) for c in counters)
        write_gap = row["uplink_write_gap_max_ms"] = pair(counters, "write_gap_max_ms", max)
        if (any(not c["held"] or c["peak"] < 25 or not c["probes"] for c in counters)
                or write_gap is None or write_gap >= 320
                or row["video_publish_gap_max_ms"] is None or row["video_publish_gap_max_ms"] >= 320):
            ok = False
    # Older reports contain only the latency of matched outputs. Never
    # infer how many frames arrived on time from their rounded P99.
    if any("drawn_before_350ms" in stream for stream in draws):
        coverage = []
        for video, stream in zip(videos, draws):
            timely = number(stream["drawn_before_350ms"], integer=True, high=stream["matched_drawn"])
            if video["published"]:
                coverage.append(100 * timely / video["published"])
        if len(coverage) == len(TABS):
            row["video_drawn_before_350ms_pct"] = round(min(coverage), 3)
    row.update(output_ok=int(ok), video_kbps=pair(videos, "published_payload_kbps", min),
               video_live_fps=round(min(v["draw_callbacks"] for v in draws) * 1000 / row["sample_ms"], 4))
    if all("decoded_resolutions" in v for v in videos):
        for v in videos:
            resolutions = v["decoded_resolutions"]
            if sum(number(n, integer=True) for n in resolutions.values()) != v["decoded"]:
                raise ValueError("inconsistent resolution totals")
        total = sum(v["decoded"] for v in videos)
        for h, res in ((720, "1280x720"), (540, "960x540"), (360, "640x360")):
            count = sum(v["decoded_resolutions"].get(res, 0) for v in videos)
            row[f"decoded_{h}p"] = count
            total -= count
        row["decoded_other"] = total


def parity_metrics(row, reports, prefix, counters):
    for key in counters:
        row[column(prefix, key)] = sum(number(r[key], integer=True) for r in reports)
    totals = [(r["parityBytes"], r["videoBytes"]) for r in reports]
    if all(v for _, v in totals):
        row[prefix + "_overhead_pct"] = round(100 * row[prefix + "_parity_bytes"] / row[prefix + "_video_bytes"], 4)
        row[prefix + "_overhead_max_pct"] = round(max(100 * p / v for p, v in totals), 4)
    if row["key_recovery"] in KEY_FEC_MODES:
        row[prefix + "_budget_ok"] = int(all(v and 100 * p <= 8 * v for p, v in totals))


def key_experiment(row, reports, holds):
    extra = IDR_COUNTERS if row["key_recovery"] == "idr" else ()
    parity_metrics(row, reports, "key", KEY_METRICS + extra)
    if extra:
        for key in ("ackSkipped", "keyOversized"):
            if any(key in r for r in reports):
                row[column("key", key)] = sum(number(r[key], integer=True) for r in reports)
    if not all(key_counters_ok(r, row["key_recovery"], row["key_hold"]) for r in reports):
        return False
    if row["key_hold"]:
        leads = [key_hold_lead(h, row["key_hold"]) for h in holds]
        if len(leads) != 2 or None in leads:
            return False
        row.update(key_draw_lead_min_ms=round(min(leads), 3), key_draw_lead_max_ms=round(max(leads), 3))
    return True


def experiments(row, quality, fec, repair, temporal, keys, holds, sliding, isolated):
    row.update(quality_reports=len(quality), fec_reports=len(fec), repair_reports=len(repair),
               temporal_reports=len(temporal), key_reports=len(keys), sliding_reports=len(sliding))
    ok = (len(quality) == 2 * row["measure_quality"] and len(fec) == 2 * bool(row["fec_pct"])
          and len(repair) == 2 * bool(row["repair_ms"]) and len(temporal) == 2 * (row["temporal_layers"] > 1)
          and len(keys) == 2 * (row["key_recovery"] != "off") and len(holds) == 2 * bool(row["key_hold"])
          and len(sliding) == 2 * (row["key_recovery"] == "sliding")
          and len(isolated) == 2 * (row["repair_hold"] == "isolated"))
    if row["repair_hold"] == "isolated":
        for sample in isolated:
            times = [number(sample[k]) for k in ("successor", "request", "authenticated", "decoded",
                                                 "nextDraw", "release", "original", "duplicate")]
            if times != sorted(times) or sample["nextDraw"] >= min(340, sample["release"]):
                ok = False
        if any(not r.get("singleSuccessor") for r in repair):
            ok = False
        row["isolated_draw_max_ms"] = pair(isolated, "nextDraw", max)
    if len(quality) == 2:
        row.update(quality_samples=pair(quality, "samples", sum, integer=True),
                   quality_references=pair(quality, "references", sum, integer=True),
                   quality_psnr_db=pair(quality, "psnr_db", min, high=100),
                   quality_ssim=pair(quality, "ssim", min, low=-1, high=1))
        if (row["quality_psnr_db"] is None or row["quality_ssim"] is None
                or any(not 0 < q["samples"] <= q["references"] or (q["width"], q["height"]) != (320, 180)
                       for q in quality)):
            ok = False
    if len(fec) == 2:
        row["fec_ready"] = sum(flag(f["ready"]) for f in fec)
        for key in ("videoBytes", "parityBytes", "payloadBytes", "paritySent", "parityReceived",
                    "recoveredKey", "recoveredDelta", "duplicates", "late", "invalid", "heldRecovered",
                    "held", "heldExpired", "recoveredP5", "pressureSkipped"):
            row[column("fec", key)] = pair(fec, key, sum, integer=True)
        totals = [(number(f["lifetimeParityBytes"], integer=True),
                   number(f["lifetimeVideoBytes"], integer=True)) for f in fec]
        row["fec_budget_ok"] = int(all(v and 100 * p <= row["fec_pct"] * v for p, v in totals))
        if all(v for p, v in totals):
            row["fec_lifetime_overhead_max_pct"] = round(max(100 * p / v for p, v in totals), 4)
        if (not row["fec_budget_ok"] or row["fec_ready"] != 2 or row["fec_invalid"] != 0
                or any(not f["parityReceived"] or (row["fec_hold"] and not (f["heldRecovered"] and f["duplicates"]))
                       or (row["fec_hold"] == "p5" and not f.get("recoveredP5")) for f in fec)):
            ok = False
    if len(repair) == 2:
        for key in REPAIR_KEYS:
            row[column("repair", key)] = sum(number(r[key], integer=True) for r in repair)
        # Before selective FETCH, none of these counters were recorded.
        if row["key_recovery"] != "off" or any(k in r for r in repair for k in SELECTIVE_KEYS):
            for key in SELECTIVE_KEYS:
                row[column("repair", key)] = sum(number(r[key], integer=True) for r in repair)
            if row["repair_requests"]:
                row["repair_useful_pct"] = round(100 * row["repair_useful"] / row["repair_requests"], 4)
        if row["key_recovery"] in ADAPTIVE_PRESETS:
            for key in ADAPTIVE_COUNTERS:
                row[column("repair", key)] = sum(number(r[key], integer=True) for r in repair)
            if any(sum(r[k] for k in ADAPTIVE_COUNTERS) > r["requests"] for r in repair):
                ok = False
            # These overlap the existing timing counters. Earlier reports
            # have neither, or only the single-successor FETCH observation.
            if any("singleSuccessor" in r for r in repair):
                row["repair_single_successor"] = sum(number(r["singleSuccessor"], integer=True) for r in repair)
                if any(r["singleSuccessor"] > r["requests"] for r in repair):
                    ok = False
            if any(k in r for r in repair for k in REFRESH_KEYS):
                for key in REFRESH_KEYS:
                    row[column("repair", key)] = sum(number(r[key], integer=True) for r in repair)
                if any(sum(r[k] for k in REFRESH_KEYS) > min(r["targeted"], r["earlyRefresh"]) for r in repair):
                    ok = False
        video = row["repair_received_video_bytes"]
        if video:
            row["repair_overhead_pct"] = round(100 * row["repair_received_bytes"] / video, 4)
        if any(r["invalid"] or (row["repair_hold"] and not (r["recovered"] and r["duplicates"]))
               or (row["repair_hold"] == "publisher" and not r["served"]) for r in repair):
            ok = False
    if len(keys) == 2 and not key_experiment(row, keys, holds):
        ok = False
    if len(sliding) == 2:
        parity_metrics(row, sliding, "sliding", SLIDING_COUNTERS)
        if not all(sliding_counters_ok(r) for r in sliding):
            ok = False
    if len(temporal) == 2:
        for key in TEMPORAL_KEYS:
            row[column("temporal", key)] = sum(number(t[key], integer=True) for t in temporal)
        if any(t["invalid"] or not t["encoded"] or not t["base"] or not t["enhancement"] for t in temporal):
            ok = False
    return ok


def parse(row, lines):
    # Never export exception text, snapshots, URLs, unknown JSON or caller-controlled labels.
    records = {}
    extras = ("QUALITY", "FEC", "REPAIR", "TEMPORAL", "KEY", "KEY_HOLD", "SLIDING", "ISOLATED")
    tabs = {k: {} for k in ("HANDSHAKE", *extras)}
    for line in lines:
        if not line.startswith("CHROME_NETEM_"):
            continue
        tag, _, body = line[len("CHROME_NETEM_"):].partition(" ")
        if tag in tabs:
            if tag == "HANDSHAKE":
                item = json.loads(body)
                uid = item["uid"]
            else:
                uid, _, raw = body.partition(" ")
                item = json.loads(raw)
            if uid not in TABS or uid in tabs[tag]:
                raise ValueError("unexpected or duplicate peer")
            tabs[tag][uid] = item
        elif tag in ("PROFILE", "SFRAME_OK", "SFRAME_FAILED", "IDR_PRIORITY"):
            if tag in records:
                raise ValueError("duplicate report")
            records[tag] = json.loads(body)
    if "PROFILE" not in records:
        return "missing_profile"
    profile(row, records["PROFILE"])
    if "IDR_PRIORITY" in records:
        if row["media_policy"] != "keyframe":
            raise ValueError("unexpected keyframe scheduling evidence")
        for stage in ("promote", "demote", "retry"):
            row["idr_" + stage] = number(records["IDR_PRIORITY"][stage], integer=True)
    hs = list(tabs["HANDSHAKE"].values())
    row.update(handshake_reports=len(hs), ready_max_ms=pair(hs, "ready_ms", max),
               join_max_ms=pair(hs, "join_ms", max), first_ready=sum(
                   h["joined"] is True and h["attempts"] == 1 and h["rejections"] == 0
                   and len(h["opens"]) == 1 and h["opens"][0]["status"] == "ready" for h in hs))
    extras_ok = experiments(row, *(list(tabs[k].values()) for k in extras))
    if "SFRAME_OK" in records and "SFRAME_FAILED" in records:
        raise ValueError("ambiguous reports")
    failed = "SFRAME_FAILED" in records
    report = records.get("SFRAME_FAILED" if failed else "SFRAME_OK")
    if report is None:
        return "no_report"
    row.update(sample_ms=number(report["sample_ms"], integer=True, low=1),
               tail_ms=number(report["tail_ms"], integer=True), require_output=flag(report["require_output"]))
    data = report["measurements"] if failed else report
    if not all(t in data for t in TABS):
        return "incomplete_pair"
    output(row, data)
    if failed:
        return "failed_report"
    if not row["require_output"] or row["tail_ms"] != 1000 or row["sample_ms"] < 5000:
        return "non_strict_sample"
    if not row["output_ok"]:
        return "output_failed"
    if not extras_ok:
        return "experiment_failed"
    if (row["first_ready"] != 2 or row["exit_code"] != 0 or "CHROME_MEETING_E2E_OK" not in lines
            or "ALL_CHROME_WEBTRANSPORT_E2E_PASSED" not in lines):
        return "session_or_e2e_failed"
    return "pass"


def summarize(path):
    row = dict(trial=path.stem, strict_ok=0, exit_code=None, handshake_reports=0, first_ready=0)
    try:
        status = path.with_suffix(".exit")
        if status.is_file():
            row["exit_code"] = number(int(status.read_text().strip()), integer=True, low=-255, high=255)
        if not path.is_file():
            row["result"] = "missing_log"
            return row
        raw = path.read_bytes()
        row["sha256"] = hashlib.sha256(raw).hexdigest()
        text = raw.decode(errors="replace")
        version = re.search(r"\bChrome/([0-9]{1,4}(?:\.[0-9]{1,8}){3})\b", text)
        if version:
            row["chrome"] = version[1]
        result = parse(row, text.splitlines())
        row["result"] = result if row["exit_code"] is not None else "missing_exit"
        row["strict_ok"] = int(row["result"] == "pass")
    except (KeyError, ValueError, TypeError, IndexError, AttributeError, OSError, RecursionError):
        row["result"] = "invalid"
    return row


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("logs", type=Path, nargs="+", help="Explicit .log paths with unique plain trial labels")
    parser.add_argument("--csv", type=Path, required=True, help="New CSV output path")
    args = parser.parse_args(argv)
    if any(not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\.log", p.name) for p in args.logs):
        parser.error("Expected named trial .log files")
    if len({p.stem for p in args.logs}) != len(args.logs):
        parser.error("Trial labels must be unique")
    rows = [summarize(p) for p in args.logs]
    with args.csv.open("x", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=FIELDS, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    print("trials", len(rows), "strict_ok", sum(r["strict_ok"] for r in rows))


if __name__ == "__main__":
    main()
