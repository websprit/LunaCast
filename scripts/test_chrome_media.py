"""Do not let adjacent frames, parallel sessions or missing events bias a timeline."""

import csv
import gzip
import io
import json
from pathlib import Path
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from chrome_media_trace import write_media_trace
from bench_chrome_k8s import main
from summarize_chrome_media import direction_counts, durations, frame_counts, main as report, summarize


class DirectionTests(unittest.TestCase):
    def row(self, oid, sender="sender1", **times):
        data = dict(publish=0, in_last=210, out_last=230, wire=400, recovered="",
                    received=400, draw=410)
        return dict(publisher=sender, group_id="3", object_id=str(oid),
                    **{k + "_ms": str(v) for k, v in {**data, **times}.items()})

    def test_slow_categories_partition_draws_on_one_original_only(self):
        rows = [
            self.row(1),  # up
            self.row(1, "sender2", in_last=60, out_last=70),  # down, same group/object
            self.row(2, in_last=60, out_last=300),  # SFU
            self.row(3, in_last=190, out_last=210),  # equal up and down
            self.row(4, recovered=350, received=350),  # waited after repair
            self.row(5, recovered=361, received=361),  # late repair
            self.row(6, in_last="", wire="", recovered=375, received=375),
            self.row(7, out_last=""),  # missing SFU egress
            self.row(8, wire=330, received=330, draw=350),  # exact boundary
            self.row(9, draw=""),  # no draw
        ]
        d = direction_counts(rows)
        self.assertEqual([d[k] for k in ("published", "drawn", "wire", "complete", "recovered_first")],
                         [10, 9, 9, 8, 3])
        keys = ("up", "sfu", "down", "tied", "early", "repair", "unknown")
        self.assertEqual(d["slow"], 8)
        self.assertEqual([d["slow_" + k] for k in keys], [1, 1, 1, 1, 1, 2, 1])
        self.assertEqual(d["out_last_to_wire_n"], 8)
        self.assertEqual(d["out_last_to_wire_p99_ms"], 330)
        self.assertIsNone(d["tx_repeat_span_p99_ms"])
        self.assertEqual(d["tx_observed"], 0)

    def test_transmission_may_repeat_after_original_receipt(self):
        up = dict(self.row(1, uplink_first=1, uplink_last=224), uplink_repeat_bytes="42")
        down = dict(self.row(2, in_last=90, out_last=95, tx_first=99, tx_last=470),
                    tx_repeats="3", tx_repeat_bytes="201", uplink_repeat_bytes="0")
        unused = dict(self.row(3, draw=""), tx_repeat_bytes="0", tx_repeats="0")
        d = direction_counts([up, down, unused])
        self.assertEqual((d["up_observed"], d["tx_observed"]), (2, 2))
        self.assertEqual((d["slow_up_repeated"], d["slow_down_repeated"]), (1, 1))
        self.assertEqual((d["up_repeat_span_p99_ms"], d["tx_repeat_span_p99_ms"]), (223, 371))
        self.assertEqual((d["down_repeat_to_wire_p99_ms"], d["down_repeats"]), (305, 3))
        self.assertEqual((d["up_repeat_bytes"], d["down_repeat_bytes"]), (42, 201))

    def test_fail_closed_on_bad_identity_counters_and_clocks(self):
        a = self.row(1)
        self.assertEqual(direction_counts([self.row(2, in_last=-5)])["publish_to_in_last_p99_ms"], 0)
        for bad in ([], [a, a], [a, dict(self.row(3), call="other")],
                    [dict(a, tx_repeats="-1")], [dict(a, uplink_repeat_bytes="-23")],
                    [self.row(1, in_last=-6)], [self.row(2, tx_last="nan")],
                    [self.row(1, out_last=405, wire=390)]):
            with self.subTest(rows=bad), self.assertRaises(ValueError):
                direction_counts(bad)

    def test_direction_csv_one_line_per_file_without_untrusted_columns(self):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "routeA0.media.csv"
            q = Path(tmp) / "routeB0.media.csv.gz"
            for path, op, seat in [(p, open, 0), (q, gzip.open, 1)]:
                with op(path, "wt", newline="") as f:
                    row = dict(self.row(0), not_for_export="secret")
                    writer = csv.DictWriter(f, fieldnames=row.keys())
                    writer.writeheader()
                    writer.writerow(row)
                    if seat:
                        writer.writerow(self.row(1))
            with redirect_stdout(io.StringIO()) as output:
                report(["--directions", str(p), str(q)])
            self.assertNotIn("secret", output.getvalue())
            rows = list(csv.DictReader(io.StringIO(output.getvalue())))
            self.assertEqual([(r["trial"], r["published"]) for r in rows],
                             [("routeA0", "1"), ("routeB0", "2")])
            self.assertEqual(rows[0]["up_repeat_span_p99_ms"], "")
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                report(["--directions", str(p), str(p)])


class FrameCountTests(unittest.TestCase):
    def test_recovered_reference_and_later_draws_stay_in_one_chain(self):
        def row(at, key="0", sender="sender1", **times):
            return dict(sender=sender, publish_ms=str(at), keyframe=key,
                        **{k + "_ms": str(v) for k, v in times.items()})

        counts = frame_counts([
            row(0, recovered=300, wire=800, decoded=301),
            row(10, recovered=310, wire=720, decoded=311, draw=312),
            row(20, received=350, draw=380),
            row(30, sender="sender2", received=400, draw=401),
            row(40, key="1", draw=420),
            row(50, recovered=430, decoded=431, draw=432),
            row(60, recovered=460, decoded=461, wire=100, draw=462),
        ])
        self.assertEqual(counts, dict(published=7, drawn=6, slow_draws=5,
                         arrived_by_threshold=1, recovered=4, decoded_before_wire=2,
                         drawn_before_wire=1, following_draws_before_wire=2))

    def test_never_join_unsorted_calls(self):
        frame = dict(sender="sender1", keyframe="0", publish_ms="3")
        with self.assertRaisesRegex(ValueError, "ordered"):
            frame_counts([frame, dict(frame, publish_ms="2")])


class MediaTraceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "media.csv"
        self.trace = dict(
            start_ms=1000,
            end_ms=1400,
            endpoint="test",
            frames=[
                [
                    dict(
                        group=5,
                        obj=0,
                        pts=91,
                        key=True,
                        bytes=90,
                        inFlight=1,
                        publish=1001,
                        written=1002,
                    ),
                    dict(
                        group=5,
                        obj=1,
                        pts=93,
                        key=False,
                        bytes=30,
                        inFlight=1,
                        publish=1300,
                    ),
                ],
                [
                    dict(
                        group=5,
                        obj=0,
                        pts=91,
                        key=True,
                        bytes=91,
                        inFlight=1,
                        publish=1001,
                    )
                ],
            ],
            received=[[[91, 1250]], [[91, 1140]]],
            draws=[[], [[91, 1142]]],
        )
        self.log = (
            "ignore tokens\nLUNA_MEDIA 1010 1 5 0 in_first 6\n"
            "LUNA_MEDIA 1100 1 5 0 in_last 6\nLUNA_MEDIA 1012 1 5 0 out_first 7\n"
            "LUNA_MEDIA 1102 1 5 0 out_last 7\nLUNA_MEDIA 1180 1 5 0 drain 7\n"
            "LUNA_MEDIA 1150 2 5 0 in_first 6\nLUNA_MEDIA 1011 1 5 0 out_first 3 secret\n"
            "LUNA_TX 1 5 0 7 1013 1105 100 50 1\n"
        )

    def read(self):
        with self.path.open() as f:
            return list(csv.DictReader(f))

    def test_identity_not_proximity_and_partial_coverage(self):
        write_media_trace(self.path, self.trace, self.log)
        a, b, c = self.read()
        self.assertEqual(
            [
                float(a[x + "_ms"])
                for x in (
                    "in_first",
                    "out_first",
                    "in_last",
                    "out_last",
                    "tx_first",
                    "tx_last",
                    "drain",
                    "received",
                    "draw",
                )
            ],
            [10, 12, 100, 102, 13, 105, 180, 140, 142],
        )
        self.assertEqual(a["tx_repeat_bytes"], "50")
        self.assertEqual(b["received_ms"], "")
        self.assertEqual(b["in_first_ms"], "")
        self.assertEqual(float(c["received_ms"]), 250)
        self.assertEqual(c["draw_ms"], "")
        self.assertNotIn("secret", self.path.read_text())

    def test_ambiguous_physical_stream_does_not_join(self):
        with self.assertRaises(ValueError):
            write_media_trace(
                self.path, self.trace, self.log + "LUNA_MEDIA 1101 1 5 0 in_last 10\n"
            )
        self.assertFalse(self.path.exists())

    def test_stream_reuse_cannot_charge_two_frames_for_one_transfer(self):
        for line in (
            "LUNA_MEDIA 1300 1 5 1 in_first 6",
            "LUNA_MEDIA 1300 1 5 1 out_first 7",
            "LUNA_TX 1 5 1 7 1310 1315 80 20 1",
        ):
            with self.subTest(line=line), self.assertRaisesRegex(ValueError, "stream"):
                write_media_trace(self.path, self.trace, self.log + line + "\n")
            self.assertFalse(self.path.exists())

    def test_fec_arrival_does_not_measure_the_original_stream(self):
        # Repair precedes the end of the original transmission. One original
        # never arrives, while the other makes it after the repaired draw.
        self.trace.update(
            wire=[[[91, 1250]], [[91, 1160]]],
            recovered=[[], [[91, 1080], [93, 1350]]],
            received=[[[91, 1250]], [[91, 1080], [93, 1350]]],
            draws=[[], [[91, 1090], [93, 1360]]],
        )
        log = self.log + "LUNA_MEDIA 1370 1 5 1 out_last 11\nLUNA_MEDIA 1380 1 5 1 expire 11\n"
        write_media_trace(self.path, self.trace, log)
        a, b, c = self.read()
        self.assertEqual([float(a[k + "_ms"]) for k in ("wire", "received", "recovered")],
                         [160, 80, 80])
        self.assertEqual(b["wire_ms"], "")
        self.assertEqual(float(b["expire_ms"]), 380)
        self.assertEqual(c["recovered_ms"], "")
        stats = summarize([a, b, c])
        self.assertEqual(stats["out_last_to_wire"], (1, 58, 58, 58))
        self.assertEqual(stats["received_to_draw"], (2, 10, 10, 10))
        self.assertEqual(stats["publish_to_recovered"], (2, 64.5, 79, 79))
        self.assertNotIn("out_last_to_received", stats)

    def test_old_csv_keeps_legacy_stages_separate_from_wire(self):
        write_media_trace(self.path, self.trace, self.log)
        row = self.read()[0]
        legacy = {k: v for k, v in row.items() if k not in {"wire_ms", "recovered_ms", "expire_ms"}}
        stats = summarize([legacy])
        self.assertEqual(stats["out_last_to_received"], (1, 38, 38, 38))
        self.assertNotIn("out_last_to_wire", stats)
        mixed = summarize([row, legacy])
        self.assertEqual(mixed["out_last_to_wire"][0], 1)
        self.assertEqual(mixed["out_last_to_received"][0], 1)
        self.assertEqual(mixed["publish_to_received"][0], 2)

    def test_no_sfu_trace_is_not_a_success(self):
        with self.assertRaisesRegex(ValueError, "SFU"):
            write_media_trace(self.path, self.trace, "")
        self.assertEqual(len(self.read()), 3)

    def test_netlog_media_repeats_no_cross_session_or_pure_fin(self):
        types = [
            "WEBTRANSPORT_CLIENT_ALIVE",
            "STREAM_FRAME_SENT",
            "PACKET_SENT",
            "PACKET_LOST",
            "STREAM_FRAME_COALESCED",
            "STREAM_FRAME_RECEIVED",
        ]
        head = dict(
            timeTickOffset=1000,
            logEventTypes={"QUIC_SESSION_" + k: i for i, k in enumerate(types)},
        )
        ev = []

        def add(t, k, src=8, **kw):
            ev.append(
                json.dumps(dict(source=dict(id=src), time=str(t), type=k, params=kw))
            )

        add(0, 0, url="test")
        add(0, 0, 9, url="test")
        add(2, 1, stream_id=6, offset=0, length=50)
        add(3, 2, packet_number=1)
        add(4, 1, stream_id=6, offset=50, length=50)
        add(5, 2, packet_number=2)
        add(6, 1, stream_id=6, offset=100, length=0)
        add(7, 2, packet_number=3)
        add(8, 3, packet_number=2)
        add(12, 1, stream_id=6, offset=50, length=50)
        add(13, 2, packet_number=4)
        add(35, 5, 9, stream_id=7, offset=0, length=40)
        add(38, 5, 8, stream_id=7, offset=0, length=35)
        netlog = self.path.with_suffix(".json")
        netlog.write_text(
            '{"constants":'
            + json.dumps(head)
            + ',\n"events": [\n'
            + ",\n".join(ev)
            + '],\n"polledData":{}}'
        )
        write_media_trace(self.path, self.trace, self.log, netlog)
        a, b, c = self.read()
        self.assertEqual(
            [
                float(a[k + "_ms"])
                for k in ("uplink_first", "uplink_last", "downlink_first")
            ],
            [3, 13, 35],
        )
        self.assertEqual(a["uplink_repeat_bytes"], "50")
        self.assertEqual(a["uplink_lost_packets"], "1")
        self.assertEqual(c["uplink_first_ms"], "")
        self.assertEqual(b["downlink_first_ms"], "")

    def test_intervals_are_paired_and_do_not_add_overlapping_stages(self):
        write_media_trace(self.path, self.trace, self.log)
        rows = self.read()
        result = summarize(rows)
        self.assertEqual(result["in_first_to_in_last"], (1, 90, 90, 90))
        self.assertEqual(result["in_first_to_out_first"], (1, 2, 2, 2))
        self.assertEqual(result["publish_to_received"], (2, 194, 249, 249))
        self.assertNotIn("tx_last_to_received", result)
        self.assertNotIn("tx_first_to_downlink_first", result)

    def test_clock_skew_and_nonfinite_timestamps(self):
        r = {"publish_ms": "100", "draw_ms": "95"}
        self.assertEqual(durations([r], "publish", "draw"), [0])
        for end in ["94", "NaN", "inf"]:
            with self.assertRaises(ValueError):
                durations([dict(r, draw_ms=end)], "publish", "draw")

    def test_invalid_experiments_stop_before_deploy(self):
        for flags, expected in [
            (["--camera-fec-pct", "26"], "0-25"),
            (["--camera-fec-hold", "key"], "0-25"),
            (
                ["--quic-engine", "quiche", "--quic-media-policy", "both"],
                "requires moonquic",
            ),
            (["--video-delivery-ms", "-1"], "0-60000"),
            (["--trace-quic"], "requires --group-trace"),
        ]:
            with (
                self.subTest(flags=flags),
                patch(
                    "sys.argv", ["test", "--namespace", "ns", "--image", "img", *flags]
                ),
                redirect_stderr(io.StringIO()) as err,
            ):
                with self.assertRaises(SystemExit):
                    main()
                self.assertIn(expected, err.getvalue())

    def test_expired_delta_and_generic_stream_reset_are_distinct(self):
        log = self.log + "LUNA_MEDIA 1350 1 5 1 expire 11\nLUNA_MEDIA 1370 2 5 0 drop 7\n"
        write_media_trace(self.path, self.trace, log)
        a, b, c = self.read()
        self.assertEqual((a["expire_ms"], a["drop_ms"]), ("", ""))
        self.assertEqual((float(b["expire_ms"]), b["drop_ms"]), (350, ""))
        self.assertEqual((float(c["drop_ms"]), c["expire_ms"]), (370, ""))

    def test_file_reuse(self):
        args = [
            "test",
            "--namespace",
            "ns",
            "--image",
            "img",
            "--media-trace",
            "same",
            "--frame-trace",
            "./same",
        ]
        with patch("sys.argv", args), redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit):
                main()
        self.assertIn("distinct", err.getvalue())


if __name__ == "__main__":
    unittest.main()
