"""Join one impaired two-publisher Chrome call to SFU and QUIC stream observations.

Only emit numeric metadata for the two test cameras. Never pair by arrival
order or proximity. Sender and receiver have separate QUIC connections.
"""

from collections import defaultdict
import csv
import re

from chrome_quic_trace import read_sessions


_MEDIA = re.compile(
    r"LUNA_MEDIA (\d+) ([12]) (\d+) (\d+) (in_first|in_last|out_first|out_last|drain|drop|expire) (\d+)"
)
_TX = re.compile(r"LUNA_TX ([12]) (\d+) (\d+) (\d+) (\d+) (\d+) (\d+) (\d+) (\d+)")
_TIMES = (
    "publish",
    "written",
    "uplink_first",
    "uplink_last",
    "in_first",
    "in_last",
    "out_first",
    "out_last",
    "tx_first",
    "tx_last",
    "downlink_first",
    "received",
    "draw",
    "drain",
    "drop",
    "expire",
    "wire",
    "recovered",
)
_FIELDS = (
    "publisher",
    "group_id",
    "object_id",
    "keyframe",
    "bytes",
    "in_flight",
    *(name + "_ms" for name in _TIMES),
    "uplink_repeat_bytes",
    "uplink_lost_packets",
    "tx_bytes",
    "tx_repeat_bytes",
    "tx_repeats",
)


def _sfu(log):
    groups = defaultdict(dict)
    owners = {}

    def stream(sender, gid, oid, key, sid):
        # NetLog byte ranges belong to a stream, so importing the same SID
        # for two objects would count retransmissions twice. The two tabs
        # may independently use the same stream numbers in each direction.
        group = groups[sender, gid, oid]
        owner = owners.setdefault((sender, key, sid), (gid, oid))
        if owner != (gid, oid) or group.setdefault(key, sid) != sid:
            raise ValueError("Ambiguous SFU media stream")
        return group

    for line in log.splitlines():
        if match := _MEDIA.fullmatch(line):
            at, sender, gid, oid, stage, sid = match.groups()
            key = "in_sid" if stage.startswith("in_") else "out_sid"
            group = stream(int(sender), int(gid), int(oid), key, int(sid))
            if stage in group:
                raise ValueError("Ambiguous SFU media stream")
            group[stage] = int(at)
        elif match := _TX.fullmatch(line):
            sender, gid, oid, sid, first, last, size, repeated, count = map(
                int, match.groups()
            )
            group = stream(sender, gid, oid, "out_sid", sid)
            if "tx_first" in group:
                raise ValueError("Ambiguous SFU transmission")
            group.update(
                tx_first=first,
                tx_last=last,
                tx_bytes=size,
                tx_repeat_bytes=repeated,
                tx_repeats=count,
            )
    return groups


def _upload(packets):
    """Count overlap by byte range including split, merged and reordered retransmissions."""
    streams = defaultdict(list)
    for at, frames, losses in packets:
        packet_streams = set()
        for sid, start, end in frames:
            if sid % 4 == 2:
                streams[sid].append(
                    (start, end, at, int(bool(losses) and sid not in packet_streams))
                )
                packet_streams.add(sid)
    result = {}
    for sid, spans in streams.items():
        end, repeats = 0, 0
        for lo, hi, _, _ in sorted(spans):
            repeats += max(0, min(end, hi) - lo)
            end = max(end, hi)
        result[sid] = dict(
            uplink_first=spans[0][2],
            uplink_last=spans[-1][2],
            uplink_repeat_bytes=repeats,
            uplink_lost_packets=sum(s[3] for s in spans),
        )
    return result


def _index(items):
    by_pts = dict(items)
    if len(by_pts) != len(items):
        raise ValueError("Ambiguous receive timestamp")
    return by_pts


def write_media_trace(path, trace, log, netlog=None):
    groups = _sfu(log)
    start, end = trace["start_ms"], trace["end_ms"]
    uplink, downlink = [{}, {}], [{}, {}]
    if netlog:
        incoming = {}
        uplink = [
            _upload(p)
            for p in read_sessions(netlog, trace["endpoint"], incoming=incoming)
        ]
        downlink = list(incoming.values())
    rows = []
    for i, frames in enumerate(trace["frames"]):
        # Sender 1 joins first and receives sender 2. Both can use identical
        # stream numbers, group IDs, object IDs and capture timestamps.
        received = _index(trace["received"][1 - i])
        wire = _index(trace["wire"][1 - i]) if "wire" in trace else received
        recovered = _index(trace["recovered"][1 - i]) if "recovered" in trace else {}
        draws = _index(trace["draws"][1 - i])
        seen, timestamps = set(), set()
        for frame in frames:
            if not start <= frame["publish"] <= end:
                continue
            gid, oid, pts = frame["group"], frame["obj"], frame["pts"]
            if any(
                type(v) is not int or v < 0
                for v in (gid, oid, pts, frame["bytes"], frame["inFlight"])
            ):
                raise ValueError("Invalid frame metadata")
            if (gid, oid) in seen or pts in timestamps:
                raise ValueError("Ambiguous frame identity")
            seen.add((gid, oid))
            timestamps.add(pts)
            sf = groups.get((i + 1, gid, oid), {})
            up = uplink[i].get(sf.get("in_sid"), {})
            rx = downlink[1 - i].get(sf.get("out_sid"))
            data = dict(
                publish=frame["publish"],
                written=frame.get("written"),
                received=received.get(pts),
                wire=wire.get(pts),
                recovered=recovered.get(pts),
                draw=draws.get(pts),
                downlink_first=rx,
                **sf,
                **up,
            )
            if up and up["uplink_first"] < frame["publish"] - 5:
                raise ValueError("Cannot match Chrome stream to SFU ingress")
            row = dict(
                publisher=f"sender{i + 1}",
                group_id=gid,
                object_id=oid,
                keyframe=int(frame["key"]),
                bytes=frame["bytes"],
                in_flight=frame["inFlight"],
            )
            for field in _TIMES:
                at = data.get(field)
                if at is not None:
                    row[field + "_ms"] = round(at - start, 2)
            for field in _FIELDS:
                if field in data:
                    row[field] = data[field]
            rows.append(row)
    with path.open("x", newline="", encoding="utf-8") as out:
        writer = csv.DictWriter(out, _FIELDS, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    if not any("in_first_ms" in r for r in rows):
        raise ValueError("No matching SFU media events. Check image and log retention.")
    if netlog and not any("uplink_first_ms" in r for r in rows):
        raise ValueError("No matching Chrome QUIC uploads")
