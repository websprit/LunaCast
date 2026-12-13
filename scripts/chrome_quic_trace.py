"""Extract only benchmark control-stream timings from Chrome's temporary NetLog."""

from collections import defaultdict
import json


def read_sessions(path, url):
    # Chrome writes one event per line. A long call can produce hundreds of
    # megabytes, so keep only client-initiated bidirectional STREAM metadata.
    sessions = {}
    pending = defaultdict(list)
    packets = {}
    with path.open(encoding="utf-8") as f:
        header = f.readline().strip()
        if not header.startswith('{"constants":') or not f.readline().strip().endswith('['):
            raise ValueError("Unsupported NetLog format")
        constants = json.loads(header.removeprefix('{"constants":').rstrip(','))
        types = constants["logEventTypes"]
        epoch = int(constants["timeTickOffset"])
        alive = types["QUIC_SESSION_WEBTRANSPORT_CLIENT_ALIVE"]
        frame = types["QUIC_SESSION_STREAM_FRAME_SENT"]
        merged = types.get("QUIC_SESSION_STREAM_FRAME_COALESCED")
        sent = types["QUIC_SESSION_PACKET_SENT"]
        lost = types["QUIC_SESSION_PACKET_LOST"]
        for line in f:
            ended = line.rstrip().endswith((']', '],'))
            raw = line.strip().rstrip(',').removesuffix(']')
            if not raw:
                if ended:
                    break
                continue
            e = json.loads(raw)
            kind = e["type"]
            source = e["source"]["id"]
            params = e.get("params", {})
            if kind == alive and params.get("url") == url:
                sessions[source] = []
            elif source in sessions:
                at = epoch + int(e["time"])
                if kind == frame or kind == merged:
                    sid = int(params["stream_id"])
                    if sid > 0 and sid % 4 == 0 and int(params["length"]) > 0:
                        start = int(params["offset"])
                        if kind == merged:
                            if not pending[source] or pending[source][-1][:2] != (sid, start):
                                raise ValueError("Unmatched coalesced STREAM frame")
                            pending[source].pop()
                        pending[source].append((sid, start, start + int(params["length"])))
                elif kind == sent and pending[source]:
                    # Frame events precede the packet carrying them. A packet
                    # may contain multiple streams, or several byte ranges.
                    number = int(params["packet_number"])
                    packet = (at, pending.pop(source), [])
                    sessions[source].append(packet)
                    packets[source, number] = packet
                elif kind == lost:
                    packet = packets.get((source, int(params["packet_number"])))
                    if packet:
                        packet[2].append(at)
            if ended:
                break
        else:
            raise ValueError("Incomplete NetLog")
    if len(sessions) != 2:
        raise ValueError("Need exactly two WebTransport sessions to the impaired endpoint")
    return list(sessions.values())


def control_events(path, trace):
    """Match each REQUEST_UPDATE by its last byte, never by nearest timestamp."""
    sessions = read_sessions(path, trace["endpoint"])
    events = []
    # verify_netem_call joins sender1, then sender2. Each requests the opposite
    # publisher. Reject extra connections, reopened subscriptions and failed writes.
    for index, publisher in enumerate(("sender2", "sender1")):
        writes = trace["writes"][index]
        requests = [(at, seq) for at, src, kind, seq in trace["events"]
                    if src == publisher and kind == "request"]
        if not requests:
            continue
        ok = [seq for _, src, kind, seq in trace["events"] if src == publisher and kind == "request_ok"]
        if len(writes) != len(requests) + 1 or sorted(ok) != [seq for _, seq in requests]:
            raise ValueError("Cannot match all control writes")
        # Single-session HTTP/3 in Chrome uses stream 0 for CONNECT, then
        # a three-byte WebTransport prefix (0x41 and session ID 0) per bidi.
        sid = writes[0][0] + 4
        if any(stream + 4 != sid or size <= 0 for stream, size in writes):
            raise ValueError("Ambiguous control stream")
        spans = [(lo, hi, at, losses) for at, frames, losses in sessions[index]
                 for stream, lo, hi in frames if stream == sid]
        covered = 0
        for lo, hi, _, _ in sorted(spans):
            if lo > covered:
                raise ValueError("Gap in WebTransport stream layout")
            covered = max(hi, covered)
        if covered != 3 + sum(w[1] for w in writes):
            raise ValueError("Unrecognized WebTransport stream layout or incomplete capture")
        end = 3 + writes[0][1]
        for (at, seq), (_, length) in zip(requests, writes[1:]):
            end += length
            attempts = [(t, losses) for lo, hi, t, losses in spans if lo < end <= hi]
            if not attempts or attempts[0][0] < at - 5:
                raise ValueError("Cannot safely pair NetLog and browser clocks")
            for i, (t, losses) in enumerate(attempts):
                events.append((t, publisher, "quic_repeat" if i else "quic_first", seq))
                for when in losses:
                    events.append((when, publisher, "quic_lost", seq))
    return events
