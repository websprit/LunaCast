"""Timing joins for scripts/summarize_chrome_groups.py."""

import contextlib
import gzip
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from chrome_quic_trace import control_events
from summarize_chrome_groups import Event, intervals, main


class QuicTraceTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.file = Path(self.tmp.name, "probe.json")
        self.trace = dict(endpoint="https://test/moq", writes=[[[16, 5], [16, 4]], []],
                          events=[(1004, "sender2", "request", 1), (1005, "sender2", "request_ok", 1)])
        self.types = {f"QUIC_SESSION_{k}": i for i, k in enumerate((
            "WEBTRANSPORT_CLIENT_ALIVE", "STREAM_FRAME_SENT", "PACKET_SENT",
            "PACKET_LOST", "STREAM_FRAME_COALESCED"))}
        self.events = []
        self.add(0, 0, source=5, url="https://unrelated")
        for source in (8, 9):
            self.add(0, 0, source=source, url=self.trace["endpoint"])
        self.add(1, 1, stream_id=20, offset=0, length=8)
        self.add(1, 2, packet_number=1)

    def add(self, at, kind, source=8, **params):
        self.events.append(dict(source=dict(id=source), time=str(at), type=kind, params=params))

    def extract(self):
        header = {"timeTickOffset": "1000", "logEventTypes": self.types}
        self.file.write_text('{"constants":' + json.dumps(header) + ',\n"events": [\n' +
                             ',\n'.join(map(json.dumps, self.events)) + '],\n"polledData":{}}')
        return control_events(self.file, self.trace)

    def test_last_byte_in_coalesced_frame_and_repeat_after_loss(self):
        self.add(8, 1, stream_id=20, offset=8, length=1)
        self.add(8, 4, stream_id=20, offset=8, length=4)
        self.add(8, 2, packet_number=2)
        self.add(9, 3, source=9, packet_number=2)
        self.add(10, 3, packet_number=2)
        self.add(11, 1, stream_id=20, offset=11, length=1)
        self.add(12, 2, packet_number=3)
        self.assertEqual(self.extract(), [
            (1008, "sender2", "quic_first", 1), (1010, "sender2", "quic_lost", 1),
            (1012, "sender2", "quic_repeat", 1)])

    def test_only_final_byte_qualifies_and_unrelated_loss_is_ignored(self):
        self.add(8, 1, stream_id=20, offset=8, length=3)
        self.add(8, 2, packet_number=2)
        self.add(9, 3, packet_number=2)
        self.add(11, 1, stream_id=20, offset=11, length=1)
        self.add(12, 2, packet_number=3)
        self.assertEqual(self.extract(), [(1012, "sender2", "quic_first", 1)])

    def test_allow_only_unobserved_suffix_after_browser_snapshot(self):
        self.trace["snapshots"] = [1020, 1020]
        self.add(8, 1, stream_id=20, offset=8, length=4)
        self.add(8, 2, packet_number=2)
        self.add(26, 1, stream_id=20, offset=12, length=4)
        self.add(26, 2, packet_number=3)
        self.assertEqual(self.extract(), [(1008, "sender2", "quic_first", 1)])
        self.trace["snapshots"] = [1100, 1100]
        with self.assertRaisesRegex(ValueError, "stream layout"):
            self.extract()


    def test_refuse_byte_holes_and_ambiguous_sessions(self):
        self.add(12, 1, stream_id=20, offset=10, length=2)
        self.add(12, 2, packet_number=3)
        with self.assertRaisesRegex(ValueError, "stream layout"):
            self.extract()
        self.add(20, 0, source=10, url=self.trace["endpoint"])
        with self.assertRaisesRegex(ValueError, "two WebTransport"):
            self.extract()

    def test_separate_first_send_from_repeat_after_receipt(self):
        events = [Event(1, "request", "1"), Event(1, "request_ok", "1"), Event(18, "quic_first", "1"),
                  Event(61, "receive", "10"), Event(82, "quic_repeat", "1"),
                  Event(210, "quic_first", "2"), Event(211, "request", "2"),
                  Event(211, "request_ok", "2"), Event(305, "quic_repeat", "2"), Event(338, "receive", "12")]
        result = intervals(events)
        self.assertEqual(result["request_to_first_send"], [17, 0])
        self.assertEqual(result["first_send_to_sfu"], [43, 127])
        self.assertEqual(result["first_send_to_repeat_before_sfu"], [94])


class TimingTests(unittest.TestCase):
    def test_combined_trace_keeps_calls_and_publishers_separate(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, "events.csv.gz")
            with gzip.open(path, "wt") as out:
                out.write("call,offset_ms,publisher,clock,event,value\n"
                          "A,10,sender1,chrome,publish_idr,2\n"
                          "A,12,sender2,chrome,receive_idr,2\n"
                          "A,20,sender1,chrome,receive_idr,2\n"
                          "B,1,sender1,chrome,publish_idr,2\n"
                          "B,30,sender1,chrome,receive_idr,2\n")
            for options, expected in [([], "2 19.50 29.0 29.0"), (["--call", "A"], "1 10.00 10.0 10.0")]:
                with patch("sys.argv", ["summary", str(path), *options]), contextlib.redirect_stdout(io.StringIO()) as log:
                    main()
                self.assertIn("publish_to_receive " + expected, log.getvalue())

    def test_ids_are_local_to_each_stage_and_idrs_can_reorder(self):
        events = [
            Event(-1, "request", "1"), Event(0, "request_ok", "1"),
            Event(41, "receive", "10"), Event(42, "enqueue", "23"),
            Event(90, "publisher_request", ""), Event(111, "encode_forced", "6"),
            Event(114, "publish_idr", "24"), Event(200, "encode_periodic", "7"),
            Event(201, "publish_idr", "25"), Event(300, "receive_idr", "25"),
            Event(321, "receive_idr", "24"),
        ]
        result = intervals(events)
        self.assertEqual(result["request_to_sfu"], [42])
        self.assertEqual(result["sfu_to_enqueue"], [1])
        self.assertEqual(result["enqueue_to_publisher"], [48])
        self.assertEqual(result["publisher_to_forced"], [21])
        self.assertEqual(result["forced_to_publish"], [3])
        self.assertCountEqual(result["publish_to_receive"], [207, 99])

    def test_incomplete_legs_do_not_shift_later_matches(self):
        events = [
            Event(0, "request", "1"), Event(1, "request_ok", "1"),
            Event(20, "request", "2"), Event(21, "request_ok", "2"),
            Event(50, "receive", "12"), Event(51, "enqueue", "3"),
            Event(55, "dynacast", "0"), Event(120, "publisher_request", ""),
            Event(130, "publisher_request", ""), Event(150, "encode_forced", "2"),
            Event(160, "publish_idr", "5"), Event(170, "publish_idr", "6"),
            Event(230, "receive_idr", "6"),
        ]
        result = intervals(events)
        for stage in ("request_to_sfu", "enqueue_to_publisher", "publisher_to_forced", "forced_to_publish"):
            self.assertFalse(result[stage])
        self.assertEqual(result["publish_to_receive"], [60])

    def test_no_repair_of_negative_times_or_duplicate_ids(self):
        events = [
            Event(0, "receive", "20"), Event(2, "request", "1"), Event(3, "request_ok", "1"),
            Event(10, "publish_idr", "4"), Event(11, "publish_idr", "4"),
            Event(99, "receive_idr", "4"),
        ]
        result = intervals(events)
        self.assertFalse(result["request_to_sfu"])
        self.assertFalse(result["publish_to_receive"])


if __name__ == "__main__":
    unittest.main()
