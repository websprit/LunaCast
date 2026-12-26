#!/usr/bin/env python3
"""Synthetic Chrome call probes. No browser or cluster required."""

import contextlib
import csv
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from bench_chrome_k8s import NETEM_PROFILES, main as bench_main, parse_args
from e2e_chrome_meeting import (
    KEY_BUDGET_COUNTERS, KEY_FEC_COUNTERS, capture_group_trace, netem_measurements, report_netem_call, report_netem_handshake,
    isolated_repair, verify_key_recovery, verify_netem_call, verify_netem_handshakes, verify_sliding,
    confirm_camera_inputs, wait_camera_layer, write_netem_frame_trace,
)


class SimulcastTests(unittest.TestCase):
    def test_camera_identity_and_layer_boundaries(self):
        layers = [dict(size=size) for size in ["1920x1080", "640x360", "1920x1080"]]
        source = [dict(id=i, track=name, key=True)
                  for i, name in enumerate(["video-1080p", "video-360p", "video-1080p"])]
        chunks = [dict(id=i, key=True) for i in range(3)]
        self.assertEqual(confirm_camera_inputs(source, chunks, layers), 3)
        for index in range(3):
            for rows in (source, chunks):
                rows[index]["key"] = False
                with self.assertRaisesRegex(RuntimeError, "keyframe"):
                    confirm_camera_inputs(source, chunks, layers)
                rows[index]["key"] = True
        for invalid in (chunks[:2], chunks[1:], [dict(id=4, key=True)], []):
            with self.assertRaises(RuntimeError):
                confirm_camera_inputs(source, invalid, layers)
        with self.assertRaisesRegex(RuntimeError, "Ambiguous"):
            confirm_camera_inputs(source + [dict(source[0], track="video-360p")], chunks, layers)
        # A later keyframe on the same layer cannot mask a delta at the switch.
        with self.assertRaisesRegex(RuntimeError, "keyframe"):
            confirm_camera_inputs(source, [chunks[0], dict(chunks[1], key=False), *chunks[1:]], layers)

    def test_resubscription_wrong_layer_and_decoder_stalls_cannot_pass(self):
        high = dict(size="1920x1080", draws=4)
        low = dict(size="640x360", draws=75)
        request = dict(stream="20", alias="2")
        probe = dict(requests=[request], aliases=["2"], layers=[high, low, high],
                     decoderErrors=[], maxGapMs=51)
        chunks = [dict(id=i, key=True) for i in range(3)]
        source = [dict(chunks[i], track=name)
                  for i, name in enumerate(["video-1080p", "video-360p", "video-1080p"])]
        with patch("e2e_chrome_meeting.eval_await", side_effect=[probe, chunks, source]):
            self.assertEqual(wait_camera_layer(None, "bob", 3, "alice")["matchedInputs"], 3)
        for change in (
            dict(requests=[request, dict(stream="24", alias="2")]),
            dict(aliases=["3"]), dict(aliases=["2", "3"]),
            dict(layers=[high, high, high]), dict(layers=[high, dict(low, draws=1), high]),
            dict(decoderErrors=["decode failed"]), dict(maxGapMs=1500),
        ):
            with self.subTest(change), patch("e2e_chrome_meeting.eval_await", return_value=dict(probe, **change)):
                with self.assertRaisesRegex(RuntimeError, "one subscription"):
                    wait_camera_layer(None, "bob", 3, "alice")


class KeyRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.reports = []
        self.probes = []
        for i in range(2):
            stats = dict.fromkeys(KEY_BUDGET_COUNTERS + KEY_FEC_COUNTERS, 0)
            stats.update(keyTargets=1, keyBytes=3100, keyParityTwo=1, protected=1, paritySent=2,
                         parityReceived=2, parityBytes=1600, videoBytes=20000, recovered=1, duplicates=1, partial=1)
            self.reports.append(stats)
            pts = 100 + i
            self.probes.append(dict(delayedKey=dict(pts=101-i, missing=2, bytes=1260, release=950),
                                    keyDuplicates=[pts], repairs=[[pts, 120]], wireVideo=[[pts, 960]],
                                    decoded=dict(video=[[pts, 130]]), output=dict(video=[[pts, 140]])))

    def verify(self):
        failures = []
        with contextlib.redirect_stdout(io.StringIO()):
            verify_key_recovery(["sender1", "sender2"], self.probes, self.reports, "full", 2, failures)
        return failures

    def test_held_idr_requires_the_opposite_peers_exact_timestamp_and_deduplication(self):
        self.assertFalse(self.verify())
        rx = self.probes[0]
        for key, bad in (("repairs", [[101, 120]]), ("decoded", dict(video=[])), ("output", dict(video=[[100, 950]])),
                         ("wireVideo", [[100, 949]]), ("keyDuplicates", [101])):
            with self.subTest(key=key), patch.dict(rx, {key: bad}):
                self.assertIn("sender1", self.verify()[0])
        for key in ("repairs", "wireVideo", "keyDuplicates"):
            with self.subTest(missing=key), patch.dict(rx):
                del rx[key]
                self.assertTrue(self.verify())

    def test_lifetime_evidence_must_be_complete_on_both_tabs(self):
        for key, bad in (("parityBytes", 1601), ("parityReceived", True), ("keyBytes", 0),
                         ("partial", 0), ("duplicates", 0), ("recovered", 0), ("invalid", -1)):
            with self.subTest(key=key), patch.dict(self.reports[1], {key: bad}):
                self.assertIn("sender2", self.verify()[0])
        del self.reports[1]["invalid"]
        self.assertTrue(self.verify())
        self.reports.pop()
        self.assertTrue(self.verify())


class RepairTests(unittest.TestCase):
    def test_isolated_repair_needs_a_single_successor_request_and_p6_draw_before_p7_release(self):
        probe = dict(delayed=5, isolated=dict(next=6, request=1142, duplicate=1844),
                     heldVideo=[[5, 1843], [7, 1340], [8, 1342]],
                     wireVideo=[[5, 1000], [6, 1042], [7, 1084], [8, 1126]],
                     repairs=[[5, 1190]], decoded=dict(video=[[5, 1191]]), output=dict(video=[[6, 1194]]))
        self.assertEqual(isolated_repair(probe), dict(successor=42, request=142, authenticated=190,
                                                     decoded=191, nextDraw=194, release=340, original=843, duplicate=844))
        for change in (dict(isolated=dict(next=6)), dict(heldVideo=[[5, 1843]]), dict(repairs=[[8, 1190]]),
                       dict(isolated=dict(next=6, request=1142)),
                       dict(heldVideo=[[5, 1843], [7, 1400]], output=dict(video=[[6, 1340]])),
                       dict(heldVideo=[[5, 1843], [7, 1194]]), dict(decoded=dict(video=[[5, 1189]]))):
            with self.subTest(change):
                self.assertIsNone(isolated_repair(dict(probe, **change)))

    def test_new_presets_are_exercised_without_a_key_recovery_override(self):
        for mode, preset, delay in (("adaptive", "adaptive-fetch", 100), ("sliding", "adaptive-sliding", 100),
                                    ("idr", "adaptive-idr", 100), ("adaptive", None, 80), ("sliding", None, 90)):
            with self.subTest(mode=mode, delay=delay), patch("e2e_chrome_meeting.create_page_session"), \
                    patch("e2e_chrome_meeting.wait_meeting_ready"), contextlib.redirect_stdout(io.StringIO()), \
                    patch("e2e_chrome_meeting.eval_await", side_effect=[RuntimeError("stop"), None]) as run:
                with self.assertRaisesRegex(RuntimeError, "stop"):
                    verify_netem_call(None, 1234, "code", "url", camera_resolution="adaptive-ramp",
                                      repair_ms=delay, key_recovery=mode)
                script = run.call_args_list[0].args[2]
                opts = json.loads(script.rsplit("})(", 1)[1][:-1])
                self.assertEqual(opts.get("lobbyPreset"), preset)
                self.assertEqual(opts.get("keyRecovery"), None if preset else mode)

    def test_sliding_repairs_require_the_same_pts_and_a_known_later_original(self):
        stats = dict(videoBytes=10000, parityBytes=800, paritySent=2, parityReceived=5, recovered=5,
                     overlappingSent=0, invalid=0, duplicates=0, pressureSkipped=0, budgetSkipped=0, expired=0)
        probe = dict(slidingFec=stats, slidingRepairs=[[n, 10] for n in range(5)],
                     received=dict(video=[[0, 40], [1, 40], [2, 40], [3, 40], [99, 40]]),
                     decoded=dict(video=[[0, 15], [1, 15], [2, 40], [3, 8], [4, 15]]),
                     output=dict(video=[[0, 20], [1, 45], [2, 42], [3, 12], [4, 16]]))
        errors = []
        with contextlib.redirect_stdout(io.StringIO()) as out:
            verify_sliding("sender1", probe, errors)
        self.assertFalse(errors)
        record = json.loads(out.getvalue().split(" ", 2)[2])
        self.assertEqual((record["decodedBeforeWire"], record["drawnBeforeWire"]), (2, 1))
        for bad in (dict(slidingFec=None), dict(slidingRepairs=[[1, 10]] * 5),
                    dict(slidingFec=dict(stats, parityBytes=801)), dict(slidingFec=dict(stats, invalid=True))):
            with self.subTest(bad=bad), contextlib.redirect_stdout(io.StringIO()):
                errors = []
                verify_sliding("sender1", dict(probe, **bad), errors)
                self.assertTrue(errors)

    def test_reject_conflicting_experiments_before_setup(self):
        full = "--repair-ms 100 --camera-resolution adaptive-ramp --key-recovery full"
        for options in [
            "--repair-ms 39", "--repair-ms 241", "--refresh-ms 200",
            "--repair-ms 100 --refresh-ms 100", "--repair-hold publisher",
            "--repair-ms 100 --camera-fec-pct 25", "--camera-fec-window 4",
            "--camera-fec-pct 25 --camera-fec-hold p5",
            "--camera-fec-window 4 --camera-fec-pct 25 --camera-fec-hold key",
            "--repair-fanout --profile loss1_rtt30", "--repair-fanout --sample-seconds 60",
            "--repair-fanout --temporal-layers 2", "--repair-fanout --netem-seed 123",
            "--repair-fanout sliding", "--repair-fanout adaptive --profile loss1_rtt30",
            "--key-recovery other", "--key-recovery selective --camera-resolution adaptive-ramp",
            "--key-recovery budget --repair-ms 100", "--key-hold 1",
            "--repair-ms 100 --camera-resolution adaptive-ramp --key-recovery budget --key-hold 2",
            full + " --key-hold 0", full + " --key-hold 3", full + " --temporal-layers 2",
            full + " --camera-fec-pct 25", full + " --key-hold 1 --repair-hold subscriber",
            full + " --repair-fanout",
            full + " --repair-hold isolated",
            "--repair-ms 100 --repair-hold isolated",
            "--key-recovery sliding --camera-resolution adaptive-ramp",
            "--key-recovery adaptive --repair-ms 100",
            full.replace("full", "sliding") + " --repair-hold publisher",
            full.replace("full", "sliding") + " --repair-hold subscriber",
        ]:
            argv = ["--namespace", "test", "--image", "test", *options.split()]
            with self.subTest(options=options), contextlib.redirect_stderr(io.StringIO()), \
                    self.assertRaises(SystemExit) as err:
                parse_args(argv)
            self.assertEqual(err.exception.code, 2)

    def test_key_recovery_modes_and_holds_pass_validation(self):
        base = ["--namespace", "test", "--image", "test"]
        for mode in ("full", "adaptive", "idr"):
            args = parse_args([*base, "--repair-fanout", mode, "--quic-media-policy", "keyframe"])
            self.assertEqual(args.repair_fanout, mode)
        defaults = parse_args(base)
        self.assertEqual((defaults.key_recovery, defaults.key_hold), ("off", 0))
        base += ["--camera-resolution", "adaptive-ramp", "--repair-ms", "100"]
        for mode, hold in (("off", 0), ("selective", 0), ("budget", 0), ("full", 0), ("full", 1), ("full", 2),
                           ("adaptive", 0), ("adaptive", 2), ("sliding", 0), ("sliding", 1), ("idr", 3)):
            with self.subTest(mode=mode, hold=hold):
                extra = ["--key-hold", str(hold)] if hold else []
                args = parse_args([*base, "--key-recovery", mode, *extra])
                self.assertEqual((args.key_recovery, args.key_hold), (mode, hold))
        args = parse_args([*base, "--key-recovery", "adaptive", "--repair-hold", "subscriber"])
        self.assertEqual(args.repair_hold, "subscriber")
        args = parse_args([*base, "--key-recovery", "adaptive", "--repair-hold", "isolated"])
        self.assertEqual(args.repair_hold, "isolated")

    def test_fanout_checks_order_and_identity_before_counting_replies(self):
        from chrome_repair_fanout import verify_repair_log
        events = ["upstream", "join", "join", "reply", "reply", "reply"]
        lines = [f"LUNA_REPAIR 123 1 9 5 {stage} 4 774" for stage in events]
        lines.append("LUNA_MEDIA 124 1 9 5 in_first 12")
        target = dict(group=9, object=5, bytes=752)
        with contextlib.redirect_stdout(io.StringIO()):
            verify_repair_log(target, "\n".join(lines))
        for bad in (lines[1:], lines[:-2] + lines[-2:][::-1], lines + [lines[0]],
                    lines[:-2] + [lines[-2].replace(" 9 5 ", " 9 6 "), lines[-1]]):
            with self.assertRaises(RuntimeError):
                verify_repair_log(target, "\n".join(bad))

    def test_cache_trace_totals_count_only_replies_as_sent_bytes(self):
        import bench_chrome_k8s as bench
        log = "LUNA_REPAIR 1 1 9 5 cache 4 774\nLUNA_REPAIR 1 1 9 5 reply 4 774\n"
        with patch.object(bench.subprocess, "check_output", return_value=log), \
                patch.object(bench, "write_media_trace"), contextlib.redirect_stdout(io.StringIO()) as out:
            bench.finish_group_trace(None, None, None, ["kubectl"], "test", Path("media"), {"start_ms": 0})
        paths = json.loads(out.getvalue().removeprefix("CHROME_NETEM_FETCH_PATHS "))
        self.assertEqual(paths, dict(cache=1, upstream=0, join=0, reply=1, wire_bytes=774))

    def test_idr_priority_trace_separates_promotions_from_actual_repeats(self):
        import bench_chrome_k8s as bench
        log = "\n".join("LUNA_IDR_PRIORITY " + s for s in (
            "1 4 0 11 promote", "1 4 0 11 retry", "1 4 0 11 retry", "1 4 0 11 demote",
            "1 4 1 11 retry", "2 4 0 11 retry secret", "3 4 0 11 promote"))
        with patch.object(bench.subprocess, "check_output", return_value=log), \
                patch.object(bench, "write_media_trace"), contextlib.redirect_stdout(io.StringIO()) as out:
            bench.finish_group_trace(None, None, None, ["kubectl"], "test", Path("media"), {"start_ms": 0})
        counts = json.loads(out.getvalue().removeprefix("CHROME_NETEM_IDR_PRIORITY "))
        self.assertEqual(counts, dict(promote=1, demote=1, retry=2))


class GroupTraceTests(unittest.TestCase):
    def test_group_snapshot_uses_sample_window_or_last_warmup_observation(self):
        pages = [
            dict(at=1020, events=[[995, "sender2", "request", 1]], writes=[[16, 10]]),
            dict(at=1030, events=[[985, "sender1", "publish_idr", 2]], writes=[[16, 8]]),
        ]
        with patch("e2e_chrome_meeting.eval_await", side_effect=pages * 2):
            warmup, normal = {}, {}
            capture_group_trace(None, ["a", "b"], warmup, endpoint="https://test/moq")
            capture_group_trace(None, ["a", "b"], normal, window=(950, 1000))
        self.assertEqual((warmup["start_ms"], warmup["end_ms"]), (1030, 1030))
        self.assertEqual(warmup["snapshots"], [1020, 1030])
        self.assertEqual(warmup["writes"], [[[16, 10]], [[16, 8]]])
        self.assertEqual([e[0] for e in warmup["events"]], [985, 995])
        self.assertEqual(normal, dict(start_ms=950, end_ms=1000, events=warmup["events"]))

    def test_quic_needs_group_trace(self):
        argv = ["bench", "--namespace", "test", "--image", "test", "--trace-quic"]
        with patch("sys.argv", argv), contextlib.redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit):
                bench_main()
        self.assertIn("--trace-quic requires --group-trace", err.getvalue())

    def test_log_failure_keeps_other_evidence_and_reports_incomplete_trace(self):
        import bench_chrome_k8s as bench
        with tempfile.TemporaryDirectory() as root:
            trace = dict(start_ms=1000, events=[(1020, "sender1", "request", 1)])
            path = Path(root, "partial.csv")
            with patch.object(bench.subprocess, "check_output", side_effect=OSError("failed")), \
                    patch.object(bench, "control_events", return_value=[(1095, "sender1", "quic_first", 1)]):
                with self.assertRaisesRegex(RuntimeError, "Incomplete group trace"):
                    bench.finish_group_trace(path, trace, Path("unused"), ["kubectl"], "test")
            with path.open() as f:
                rows = list(csv.DictReader(f))
            self.assertEqual([r["clock"] for r in rows], ["chrome", "quic"])
            self.assertEqual(rows[1]["offset_ms"], "95.0")

    def test_quic_trace_does_not_copy_arbitrary_network_fields(self):
        import bench_chrome_k8s as bench
        with tempfile.TemporaryDirectory() as root:
            trace = dict(start_ms=1000, events=[], quic=[(1000, "sender1", "connection_id", 1)])
            path = Path(root, "unsafe.csv")
            with self.assertRaises(ValueError):
                bench.write_group_trace(path, trace, "")
            self.assertFalse(path.exists())

    def test_merge_only_known_events_and_keep_independent_number_spaces(self):
        import bench_chrome_k8s as bench
        with tempfile.TemporaryDirectory() as root:
            path = Path(root, "groups.csv")
            trace = dict(start_ms=1000, end_ms=1500, events=[
                (998.5, "sender1", "request", 5),
                (1001.1, "sender1", "request_ok", 5),
                (1006, "sender1", "publisher_request", None),
                (1020, "sender1", "publish_idr", 31),
                (1510, "sender1", "receive_idr", 31),
            ])
            log = ("do not copy tokens\nLUNA_GROUP 1003 1 receive 72\n"
                   "LUNA_GROUP 1004 1 enqueue 31\nLUNA_GROUP 1005 2 reject 7\n"
                   "LUNA_GROUP 1005 1 enqueue 32 secret\nLUNA_GROUP 1010 3 receive 5\n"
                   "LUNA_GROUP 1010 2 pause 80000\nLUNA_GROUP 1010 2 flight 3124\n"
                   "LUNA_GROUP 1015 2 resume 400000\n")
            bench.write_group_trace(path, trace, log)
            with path.open() as f:
                rows = list(csv.DictReader(f))
            self.assertEqual([r["event"] for r in rows], [
                "request", "request_ok", "receive", "enqueue", "reject",
                "publisher_request", "pause", "flight", "resume", "publish_idr", "receive_idr"])
            self.assertEqual([r["value"] for r in rows],
                             ["5", "5", "72", "31", "7", "", "80000", "3124", "400000", "31", "31"])
            self.assertEqual(rows[0]["offset_ms"], "-1.5")
            self.assertEqual(rows[4]["publisher"], "sender2")
            self.assertEqual(rows[-1]["offset_ms"], "510.0")
            with self.assertRaises(FileExistsError):
                bench.write_group_trace(path, trace, log)

    def test_warn_if_only_browser_saw_requests(self):
        import bench_chrome_k8s as bench
        with tempfile.TemporaryDirectory() as root, contextlib.redirect_stderr(io.StringIO()) as err:
            trace = dict(start_ms=1000, events=[])
            bench.write_group_trace(Path(root, "idle.csv"), trace, "")
            self.assertFalse(err.getvalue())
            trace["events"].append((1020, "sender1", "request_ok", 1))
            bench.write_group_trace(Path(root, "requests.csv"), trace, "")
            self.assertIn("no SFU receive", err.getvalue())

    def test_trace_outputs_must_be_distinct(self):
        argv = ["bench", "--namespace", "test", "--image", "test",
                "--frame-trace", "a.csv", "--group-trace", "./a.csv"]
        with patch("sys.argv", argv), contextlib.redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit):
                bench_main()
            self.assertIn("distinct", err.getvalue())


class NetemProfilesTest(unittest.TestCase):
    def test_frame_trace_refuses_an_existing_path_before_setup(self):
        argv = ["bench", "--namespace", "test", "--image", "test", "--frame-trace", __file__]
        with patch("sys.argv", argv), contextlib.redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit) as raised:
                bench_main()
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("--frame-trace", err.getvalue())

    def test_unknown_handshake_mode_is_rejected_before_setup(self):
        argv = ["bench", "--namespace", "test", "--image", "test", "--handshake-mode", "other"]
        with patch("sys.argv", argv), contextlib.redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit) as raised:
                bench_main()
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("--handshake-mode", err.getvalue())

    def test_handshake_batches_require_an_explicit_profile_and_nonnegative_count(self):
        argv = ["bench", "--namespace", "test", "--image", "test", "--handshake-batches"]
        for count, reason in [("-1", "nonnegative"), ("2", "requires --profile")]:
            with self.subTest(count=count), patch("sys.argv", argv + [count]), \
                    contextlib.redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as raised:
                    bench_main()
                self.assertEqual(raised.exception.code, 2)
                self.assertIn(reason, err.getvalue())

    def test_loss_sweep_changes_only_packet_loss(self):
        for loss in (5, 8, 10, 20):
            with self.subTest(loss=loss):
                self.assertEqual(NETEM_PROFILES[f"loss{loss}_rtt60_reord2"], {
                    "loss-pct": loss, "rtt-ms": 60, "jitter-ms": 8, "reorder-pct": 2,
                })


def probes():
    sent = {
        "audio": [(i, i * 20) for i in range(250)],
        "video": [(i, i * 50) for i in range(100)],
    }
    return {"sent": sent}, {
        "opusDriftUs": 0,
        "invalidOpusOutput": False,
        "dropLate": {"audio": [], "video": []},
        "decoderInputs": {"audio": [], "video": []},
        "keyframes": {"submitted": [], "received": [], "late": [], "decoded": []},
        "received": {kind: frames.copy() for kind, frames in sent.items()},
        "decoded": {kind: frames.copy() for kind, frames in sent.items()},
        "output": {"audio": [], "video": []},
    }


class NetemHandshakeTest(unittest.TestCase):
    def test_batch_allows_one_sdk_retry_and_emits_four_timings(self):
        ready = [[400, "ready", 1], [5400, "ready", 2], [280, "ready", 1], [330, "ready", 1]]
        with patch("e2e_chrome_meeting.create_page_session", return_value="tab"), \
                patch("e2e_chrome_meeting.wait_meeting_ready"), \
                patch("e2e_chrome_meeting.eval_await", return_value=ready) as run, \
                contextlib.redirect_stdout(io.StringIO()) as out:
            verify_netem_handshakes(None, 1234, "https://private-endpoint", 1)
        self.assertIn("session._connectWt", run.call_args.args[2])
        self.assertEqual(out.getvalue(), f"HS_BATCH 0 {json.dumps(ready)}\n")

    def test_direct_batch_uses_pinned_native_open_without_sdk_retry(self):
        ready = [[200, "ready", 1]] * 4
        with patch("e2e_chrome_meeting.create_page_session", return_value="tab"), \
                patch("e2e_chrome_meeting.wait_meeting_ready"), \
                patch("e2e_chrome_meeting.eval_await", return_value=ready) as run, \
                contextlib.redirect_stdout(io.StringIO()) as out:
            verify_netem_handshakes(None, 1234, "https://private-endpoint", 1, mode="direct")
        script = run.call_args.args[2]
        self.assertNotIn("session._connectWt", script)
        self.assertEqual(script.count("new WebTransport("), 1)
        self.assertIn("protocols: [MOQT_PROTO]", script)
        self.assertIn("algorithm: 'sha-256', value: pin", script)
        self.assertIn("Promise.race([transport.ready, timeout])", script)
        self.assertEqual(out.getvalue(), f"HS_BATCH 0 {json.dumps(ready)}\n")

    def test_direct_batch_fails_on_retry_missing_attempt_or_timeout(self):
        rows = [[300, "ready", 1], [5000, "ready", 2], [0, "ready", None], [8000, "TimeoutError", 1]]
        with patch("e2e_chrome_meeting.create_page_session", return_value="tab"), \
                patch("e2e_chrome_meeting.wait_meeting_ready"), \
                patch("e2e_chrome_meeting.eval_await", return_value=rows), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            with self.assertRaisesRegex(RuntimeError, "3/4 WebTransport handshake probes failed"):
                verify_netem_handshakes(None, 1234, "https://private-endpoint", 1, mode="direct")
        self.assertEqual(out.getvalue(), f"HS_BATCH 0 {json.dumps(rows)}\n")

    def test_batch_keeps_timeouts_and_runs_remaining_probes_before_failing(self):
        ready = [[200, "ready", 1]] * 4
        partial = ready[:3] + [[8000, "TimeoutError", 2]]
        replies = [partial, TimeoutError("private CDP diagnostics"), ready]
        with patch("e2e_chrome_meeting.create_page_session", side_effect=["tab", "fresh"]), \
                patch("e2e_chrome_meeting.wait_meeting_ready"), patch("e2e_chrome_meeting.time.sleep"), \
                patch("e2e_chrome_meeting.eval_await", side_effect=replies) as run, \
                contextlib.redirect_stdout(io.StringIO()) as out:
            with self.assertRaisesRegex(RuntimeError, "5/12 WebTransport handshake probes failed"):
                verify_netem_handshakes(None, 1234, "https://private-endpoint", 3)
        self.assertEqual([call.args[1] for call in run.call_args_list], ["tab", "tab", "fresh"])
        first, lost, last = out.getvalue().splitlines()
        self.assertEqual(first, f"HS_BATCH 0 {json.dumps(partial)}")
        self.assertTrue(lost.startswith("HS_BATCH 1 "))
        self.assertEqual([r[1:] for r in json.loads(lost.split(" ", 2)[2])], [["TimeoutError", None]] * 4)
        self.assertEqual(last, f"HS_BATCH 2 {json.dumps(ready)}")
        self.assertNotIn("private", out.getvalue())

    def parse(self, line):
        tag, raw = line.split(" ", 1)
        self.assertEqual(tag, "CHROME_NETEM_HANDSHAKE")
        return json.loads(raw)

    def test_ready_is_per_attempt_while_join_includes_retry_and_media_setup(self):
        timing = {
            "joinMs": 816.1251,
            "opens": [
                {"status": "rejected", "elapsedMs": 401, "message": "private-token"},
                {"status": "ready", "elapsedMs": 125.684, "url": "https://private-endpoint"},
            ],
        }
        with contextlib.redirect_stdout(io.StringIO()) as out:
            report_netem_handshake("sender1", True, timing)
        self.assertEqual(self.parse(out.getvalue()), {
            "uid": "sender1", "joined": True, "join_ms": 816.13, "attempts": 2,
            "rejections": 1, "ready_ms": 125.68,
            "opens": [{"status": "rejected", "elapsed_ms": 401}, {"status": "ready", "elapsed_ms": 125.68}],
        })

    def test_failed_join_still_reports_both_users_before_raising(self):
        replies = [
            {"joinMs": 250, "opens": [{"status": "ready", "elapsedMs": 100}]}, True,
            {"joinMs": 8000, "opens": [{"status": "rejected", "elapsedMs": 800},
                                       {"status": "pending"}]}, False, "opening failed",
        ]
        with patch("e2e_chrome_meeting.create_page_session", side_effect=["tab1", "tab2"]), \
                patch("e2e_chrome_meeting.wait_meeting_ready"), \
                patch("e2e_chrome_meeting.eval_await", side_effect=replies), \
                contextlib.redirect_stdout(io.StringIO()) as out:
            with self.assertRaisesRegex(RuntimeError, "sender2 could not join"):
                verify_netem_call(None, 1234, "private-code", "https://private-endpoint")
        left, right = map(self.parse, out.getvalue().splitlines())
        self.assertEqual((left["uid"], left["joined"], left["ready_ms"]), ("sender1", True, 100))
        self.assertEqual((right["uid"], right["joined"], right["join_ms"]), ("sender2", False, 8000))
        self.assertEqual((right["attempts"], right["rejections"]), (2, 1))
        self.assertIsNone(right["ready_ms"])
        self.assertEqual(right["opens"][1], {"status": "pending", "elapsed_ms": None})

    def test_repeated_correct_endpoint_still_fails_single_open_gate(self):
        endpoint = "https://private-endpoint"
        timing = {"opens": [{"status": "ready", "elapsedMs": 100}]}
        snap = {"joined": True, "transport": "WebTransport", "e2eeEnabled": True,
                "stats": {"e2eeAuthFailures": 0, "e2eeDecryptedFrames": 10, "e2eeEncryptedFrames": 10}}
        replies = [timing, True, timing, True, 100, 5100,
                   snap, {"endpoints": [endpoint, endpoint]}, snap, {"endpoints": ["https://other"]},
                   None, None]
        with patch("e2e_chrome_meeting.create_page_session", side_effect=["tab1", "tab2"]), \
                patch("e2e_chrome_meeting.wait_meeting_ready"), patch("e2e_chrome_meeting.poll_snapshot"), \
                patch("e2e_chrome_meeting.time.sleep"), patch("e2e_chrome_meeting.report_netem_call") as report, \
                patch("e2e_chrome_meeting.eval_await", side_effect=replies), contextlib.redirect_stdout(io.StringIO()):
            verify_netem_call(None, 1234, "private-code", endpoint)
        retry, wrong_path = report.call_args.args[5]
        self.assertIn("opens=2, single_expected_open=False, unexpected_endpoint=False", retry)
        self.assertIn("opens=1, single_expected_open=False, unexpected_endpoint=True", wrong_path)
        self.assertNotIn("https://", retry + wrong_path)

    def test_no_transport_attempt_is_distinct_from_a_missing_probe(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            report_netem_handshake("sender1", False, {"joinMs": 5, "opens": []})
            report_netem_handshake("sender2", False, None)
        no_open, missing = map(self.parse, out.getvalue().splitlines())
        self.assertEqual((no_open["attempts"], no_open["rejections"]), (0, 0))
        for key in ("attempts", "rejections", "opens", "ready_ms", "join_ms"):
            self.assertIsNone(missing[key])

    def test_thrown_join_uses_partial_timing_and_preserves_original_error(self):
        for timing in ({"joinMs": 800, "opens": [{"status": "ready", "elapsedMs": 100}]},
                       EOFError("lost probe")):
            with self.subTest(timing=timing), \
                    patch("e2e_chrome_meeting.create_page_session", return_value="tab1"), \
                    patch("e2e_chrome_meeting.wait_meeting_ready"), \
                    patch("e2e_chrome_meeting.eval_await", side_effect=[RuntimeError("join threw"), timing]), \
                    contextlib.redirect_stdout(io.StringIO()) as out:
                with self.assertRaisesRegex(RuntimeError, "join threw"):
                    verify_netem_call(None, 1234, "private-code", "https://private-endpoint")
                result = self.parse(out.getvalue())
                self.assertFalse(result["joined"])
                self.assertEqual(result["ready_ms"], 100 if isinstance(timing, dict) else None)
                self.assertEqual(result["join_ms"], 800 if isinstance(timing, dict) else None)


class FrameTraceTest(unittest.TestCase):
    def test_held_wire_arrivals_are_unavailable_until_release_or_repair(self):
        from e2e_chrome_meeting import merge_authenticated_repairs
        probe = dict(received={"video": [[1, 100], [2, 120], [3, 130], [4, 160]]},
                     repairs=[[1, 140]], heldVideo=[[1, None], [2, 150], [3, None]])
        merge_authenticated_repairs(probe)
        self.assertEqual(probe["wireVideo"], [[1, 100], [2, 120], [3, 130], [4, 160]])
        self.assertEqual(probe["received"]["video"], [(1, 140), (2, 150), (4, 160)])

    def test_reject_invalid_hold_correlations(self):
        from e2e_chrome_meeting import merge_authenticated_repairs
        for holds in ([[2, None]], [[1, 99]], [[1, None], [1, 110]]):
            with self.subTest(holds=holds), self.assertRaises(RuntimeError):
                merge_authenticated_repairs(
                    dict(received={"video": [[1, 100]]}, repairs=[], heldVideo=holds)
                )

    def test_repair_does_not_inflate_counts_or_hide_duplicate_arrivals(self):
        from e2e_chrome_meeting import merge_authenticated_repairs
        probe = dict(received={"video": [[2, 330], [1, 420]]}, repairs=[[1, 312], [3, 360], [2, 365]])
        merge_authenticated_repairs(probe)
        self.assertEqual(probe["received"]["video"], [(1, 312), (2, 330), (3, 360)])
        self.assertEqual(probe["wireVideo"], [[2, 330], [1, 420]])
        probe["repairs"] = [[1, 320], [1, 330]]
        with self.assertRaisesRegex(RuntimeError, "Ambiguous"):
            merge_authenticated_repairs(probe)


    def test_trace_precedes_playback_failure(self):
        timing = {"opens": [{"status": "ready", "elapsedMs": 100}]}
        snap = {"joined": True, "transport": "WebTransport", "e2eeEnabled": True,
                "stats": {"e2eeAuthFailures": 0, "e2eeDecryptedFrames": 10, "e2eeEncryptedFrames": 10}}
        probe = {"endpoints": ["test"]}
        replies = [timing, True, timing, True, 100, 5100, snap, probe, snap, probe]
        with patch("e2e_chrome_meeting.create_page_session", side_effect=["tab1", "tab2"]), \
                patch("e2e_chrome_meeting.wait_meeting_ready"), patch("e2e_chrome_meeting.poll_snapshot"), \
                patch("e2e_chrome_meeting.time.sleep"), patch("e2e_chrome_meeting.write_netem_frame_trace") as write, \
                patch("e2e_chrome_meeting.report_netem_call", side_effect=RuntimeError("playback failed")), \
                patch("e2e_chrome_meeting.eval_await", side_effect=replies), contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(RuntimeError, "playback failed"):
                verify_netem_call(None, 1234, "code", "test", frame_trace=Path("trace.csv"))
        write.assert_called_once_with(Path("trace.csv"), [probe, probe], 100, 5100)

    def test_tracks_opposite_tab_preserves_missing_stages_and_bounds_tail(self):
        def tab():
            return {"trace": {"frames": [], "inputs": [], "late": []}, "endpoints": ["private-url"],
                    "received": {"video": []}, "decoded": {"video": []}, "output": {"video": []}}

        tx, rx = tab(), tab()
        tx["trace"]["frames"] = [
            {"pts": p, "publish": at, "key": p == 2, "bytes": 45, "queued": 2, "inFlight": 1,
             "admitted": p != 3, "private": "secret"} for p, at in enumerate([0, 100, 150, 160, 201])
        ]
        tx["trace"]["frames"][2].update(start=152, opened=153, write=154, written=155, closed=156)
        tx["output"]["video"] = [[3, 199]]
        rx["received"]["video"] = [[2, 168], [1, 180]]
        rx["trace"].update(inputs=[[2, 172]], late=[1])
        rx["decoded"]["video"] = [[2, 178], [1, 1201]]
        rx["output"]["video"] = [[2, 211]]
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "trace.csv"
            write_netem_frame_trace(path, [tx, rx], 100, 200)
            with self.assertRaises(FileExistsError):
                write_netem_frame_trace(path, [tx, rx], 100, 200)
            data = path.read_text()
        self.assertNotIn("private-url", data)
        self.assertNotIn("secret", data)
        rows = list(csv.DictReader(io.StringIO(data)))
        self.assertEqual([row["pts_us"] for row in rows], ["1", "2", "3"])
        late, drawn, rejected = rows
        self.assertEqual((late["late"], late["decoded_ms"], late["draw_ms"]), ("1", "", ""))
        self.assertEqual((rejected["admitted"], rejected["received_ms"], rejected["draw_ms"]), ("0", "", ""))
        self.assertEqual((drawn["sender"], drawn["receiver"], drawn["keyframe"]), ("sender1", "sender2", "1"))
        stages = ("publish", "start", "opened", "write", "written", "closed", "received", "input", "decoded", "draw")
        self.assertEqual([float(drawn[name + "_ms"]) for name in stages], [50, 52, 53, 54, 55, 56, 68, 72, 78, 111])


class NetemMeasurementsTest(unittest.TestCase):
    def test_skew_uses_first_audio_callback_on_ties_and_moves_past_duplicates(self):
        tx, rx = probes()
        # Two audio callbacks per clock tick. The video always falls
        # exactly halfway between ticks and matches the first PTS.
        audio = [(i * 1000, (i // 2) * 40) for i in range(250)]
        video = [(i * 2000, i * 40 + 20) for i in range(124)]
        for frames in (tx["sent"], rx["received"], rx["decoded"]):
            frames.update(audio=audio, video=video)
        result = netem_measurements(tx, rx, 0, 5000)
        self.assertEqual(result["decode_av_skew_p95_ms"], 0)

    def test_media_bitrate_uses_encrypted_payloads_inside_the_live_sample(self):
        tx, rx = probes()
        tx["sizes"] = {
            "audio": [(100, t) for _, t in tx["sent"]["audio"]],
            "video": [(1000, t) for _, t in tx["sent"]["video"]] + [(9000, -5), (9000, 5200)],
        }
        result = netem_measurements(tx, rx, 0, 5000)
        self.assertEqual(result["video"]["published_payload_kbps"], 160.0)
        self.assertEqual(result["audio"]["published_payload_kbps"], 40.0)
        self.assertNotIn("decoded_resolutions", result["video"])
        self.assertNotIn("keyframe_payload_max_bytes", result["video"])

    def test_live_decoder_sizes_and_sender_keyframes_are_directional(self):
        left, right = [dict(**tx, **rx) for tx, rx in (probes(), probes())]
        for side, width, height in ((left, 640, 360), (right, 1280, 720)):
            side["videoResolutions"] = [
                (width, height, t) for _, t in side["decoded"]["video"]
            ] + [(320, 180, -10), (320, 180, 5010)]
            side["sizes"] = {"audio": [], "video": [], "keyframe": []}
        left["videoResolutions"][0] = (720, 1280, 0)
        right["sizes"]["keyframe"] = [(9000, -1), (8000, 0), (1000, 500), (9500, 5100)]
        right["sizes"]["video"] = right["sizes"]["keyframe"] + [(8700, 0)]
        with contextlib.redirect_stdout(io.StringIO()) as out:
            report_netem_call(["left", "right"], [left, right], 0, 5000, 5)
        result = json.loads(out.getvalue().split(" ", 1)[1])
        self.assertEqual(result["left"]["video"]["decoded_resolutions"], {"720x1280": 1, "640x360": 99})
        self.assertEqual(result["right"]["video"]["decoded_resolutions"], {"1280x720": 100})
        self.assertEqual(result["left"]["video"]["keyframe_payload_max_bytes"], 8000)
        self.assertIsNone(result["right"]["video"]["keyframe_payload_max_bytes"])

    def test_camera_publication_gap_includes_sample_edges_and_ignores_drain(self):
        for first, last, gap in ((0, 8, 450), (25, 40, 850), (90, 99, 550)):
            with self.subTest(first=first, last=last):
                tx, rx = probes()
                for events in (tx["sent"], rx["received"], rx["decoded"]):
                    del events["video"][first:last + 1]
                tx["sent"]["video"].extend([(-1, -1000), (100, 5900)])
                self.assertEqual(netem_measurements(tx, rx, 0, 5000)["video"]["publish_gap_max_ms"], gap)

    def test_suspended_context_keeps_decodes_but_never_invents_playout(self):
        tx, rx = probes()
        rx["playback"] = {
            "resumes": 1, "suspends": 1,
            "callbacks": [[at, "suspended"] for _, at in rx["decoded"]["audio"]] + [[5020, "running"]],
            "worklet": [5020], "fallback": [],
        }
        result = netem_measurements(tx, rx, 0, 5000)
        self.assertEqual(result["audio"]["matched_decoded"], 250)
        self.assertEqual(result["audio"]["output"]["matched_queued"], 0)
        self.assertEqual(result["audio_context"]["callbacks_by_state"], {"suspended": 250})
        self.assertEqual(result["audio_context"]["suspend_calls_total"], 1)
        self.assertEqual(result["audio_context"]["worklet_posts"], 0)

    def test_failure_keeps_both_receivers_and_still_raises(self):
        left, right = [dict(**tx, **rx) for tx, rx in (probes(), probes())]
        left["decoded"]["audio"].clear()
        left["decoded"]["video"] = left["decoded"]["video"][:49]
        with contextlib.redirect_stderr(io.StringIO()) as log:
            with self.assertRaisesRegex(RuntimeError, "Insufficient audio"):
                report_netem_call(["left", "right"], [left, right], 0, 5000, 5)
        label, raw = log.getvalue().split(" ", 1)
        self.assertEqual(label, "CHROME_NETEM_SFRAME_FAILED")
        report = json.loads(raw)
        self.assertEqual(report["left"]["video"]["decoded"], 49)
        self.assertEqual(report["measurements"]["left"]["video"]["matched_decode_pct"], 49)
        self.assertEqual(report["measurements"]["left"]["audio"]["decode_gap_max_ms"], 5000)
        self.assertIsNone(report["measurements"]["left"]["decode_av_skew_p95_ms"])
        self.assertEqual(report["measurements"]["right"]["audio"]["matched_decoded"], 250)
        self.assertIn("Insufficient video", report["errors"][0])

    def test_authentication_failure_never_emits_success(self):
        both = [dict(**tx, **rx) for tx, rx in (probes(), probes())]
        with contextlib.redirect_stderr(io.StringIO()) as log, contextlib.redirect_stdout(io.StringIO()) as out:
            with self.assertRaisesRegex(RuntimeError, "unauthenticated"):
                report_netem_call(["left", "right"], both, 0, 5000, 5, ["unauthenticated"])
        self.assertIn("CHROME_NETEM_SFRAME_FAILED", log.getvalue())
        self.assertEqual(out.getvalue(), "")

    def test_output_gate_rejects_one_second_of_silence_and_keeps_counts(self):
        both = [dict(**tx, **rx) for tx, rx in (probes(), probes())]
        for side in both:
            side["output"] = {kind: frames.copy() for kind, frames in side["decoded"].items()}
        both[0]["output"]["audio"] = both[0]["output"]["audio"][50:]  # 1 s at start
        both[1]["output"]["video"] = both[1]["output"]["video"][:81]  # 1 s at end
        with contextlib.redirect_stderr(io.StringIO()) as log:
            with self.assertRaisesRegex(RuntimeError, "audio output"):
                report_netem_call(["a", "b"], both, 0, 5000, 5, require_output=True)
        failure = json.loads(log.getvalue().split(" ", 1)[1])
        self.assertTrue(failure["require_output"])
        self.assertEqual(len(failure["errors"]), 2)
        self.assertEqual(failure["measurements"]["a"]["audio"]["output"]["matched_queued"], 200)
        self.assertEqual(failure["measurements"]["b"]["video"]["output"]["draw_stalls_1s"], 1)

    def test_output_gate_accepts_threshold_and_rejects_one_too_few(self):
        tx, rx = probes()
        rx["output"] = {kind: frames[::2] for kind, frames in rx["decoded"].items()}
        netem_measurements(tx, rx, 0, 5000, require_output=True)
        rx["output"]["video"].pop()
        with self.assertRaisesRegex(RuntimeError, "video output"):
            netem_measurements(tx, rx, 0, 5000, require_output=True)
        netem_measurements(tx, rx, 0, 5000)  # Original decoding-only gate.

    def test_output_gate_cannot_count_a_carry_in_as_a_match(self):
        tx, rx = probes()
        tx["sent"]["video"].insert(0, (-1, -50))
        rx["received"]["video"].insert(0, (-1, -10))
        rx["decoded"]["video"].insert(0, (-1, 0))
        rx["output"]["video"] = [(-1, 0)] + rx["decoded"]["video"][2:-2:2]
        rx["output"]["audio"] = rx["decoded"]["audio"]
        self.assertEqual(len(rx["output"]["video"]), 50)
        with self.assertRaisesRegex(RuntimeError, "video output"):
            netem_measurements(tx, rx, 0, 5000, require_output=True)

    def test_draw_deadline_is_strict_and_follows_sample_publications_through_drain(self):
        tx, rx = probes()
        tx["sent"]["video"].insert(0, (-1, -50))
        rx["received"]["video"].insert(0, (-1, -10))
        rx["decoded"]["video"].insert(0, (-1, 0))
        rx["output"]["video"] = [(-1, 0), (0, 349.999), (1, 400), (2, 451), (99, 5200)]
        video = netem_measurements(tx, rx, 0, 5000)["video"]
        self.assertEqual(video["published"], 100)
        self.assertEqual(video["output"]["matched_drawn"], 4)
        self.assertEqual(video["output"]["drawn_before_350ms"], 2)

    def test_uplink_injection_must_reach_pressure_and_keep_publishing(self):
        tx, rx = probes()
        tx["uplink"] = dict(hold_ms=980, peak=25, held=33, probes=2)
        tx["trace"] = {"frames": [dict(admitted=True, written=at, fin=True) for _, at in reversed(tx["sent"]["video"])]}
        video = netem_measurements(tx, rx, 0, 5000)["video"]
        self.assertEqual(video["uplink"], dict(tx["uplink"], write_gap_max_ms=50))
        for changes in (dict(peak=24), dict(held=0), dict(probes=0)):
            with self.assertRaisesRegex(RuntimeError, "pause threshold"):
                netem_measurements(dict(tx, uplink={**tx["uplink"], **changes}), rx, 0, 5000)
        with self.assertRaisesRegex(RuntimeError, "publication gap"):
            netem_measurements(tx, rx, 0, 5270)
        for changes in (dict(admitted=False), dict(fin=False), dict(error=True)):
            with self.subTest(changes), self.assertRaisesRegex(RuntimeError, "write gap"):
                frames = [dict(row, **changes) if row["written"] < 320 else row for row in tx["trace"]["frames"]]
                netem_measurements(dict(tx, trace={"frames": frames}), rx, 0, 5000)
        self.assertNotIn("uplink", netem_measurements(*probes(), 0, 5270)["video"])

    def test_reference_only_frames_do_not_count_as_draws(self):
        tx, rx = probes()
        rx["output"]["video"] = rx["decoded"]["video"][2:]
        rx["output"]["audio"] = rx["decoded"]["audio"][:-3]
        result = netem_measurements(tx, rx, 0, 5000)
        self.assertEqual(result["video"]["matched_decoded"], 100)
        self.assertEqual(result["video"]["output"]["matched_drawn"], 98)
        self.assertEqual(result["video"]["output"]["max_consecutive_missed"], 2)
        self.assertEqual(result["audio"]["output"]["matched_queued"], 247)

    def test_decode_rate_uses_only_publications_in_the_sample(self):
        tx, rx = probes()
        tx["sent"]["video"].extend([(-1, -100), (100, 5100)])
        rx["received"]["video"].extend([(-1, -10), (100, 5200)])
        video = rx["decoded"]["video"]
        video.insert(0, (-1, 0))
        video[-2:] = [(98, 6000), (99, 6001), (100, 6001)]
        result = netem_measurements(tx, rx, 0, 5000)["video"]
        self.assertEqual(result["published"], 100)
        self.assertEqual(result["decoded"], 99)  # 98 live frames plus the carry-in.
        self.assertEqual(result["matched_decoded"], 99)  # 98 plus one in the drain.
        self.assertEqual(result["matched_decode_pct"], 99.0)
        self.assertEqual(result["matched_publish_to_decode_max_ms"], 1100)
        self.assertEqual(result["max_consecutive_missed"], 1)

    def test_consecutive_missing_frames_and_wall_clock_stalls_are_distinct(self):
        tx, rx = probes()
        rx["decoded"]["video"] = [(i, t) for i, t in rx["decoded"]["video"]
                                  if i >= 4 and not 21 <= i < 40 and i < 95]
        result = netem_measurements(tx, rx, 0, 5000)["video"]
        self.assertEqual(result["max_consecutive_missed"], 19)
        self.assertEqual(result["decode_gap_max_ms"], 1000)
        self.assertEqual(result["decode_gap_activity"], {
            "start_ms": 1000, "end_ms": 2000,
            "published": 19, "received": 19, "decoded": 0,
        })
        self.assertEqual(result["decode_stalls_200ms"], 3)  # 200, 1000, 300
        self.assertEqual(result["decode_stalls_1s"], 1)
        self.assertEqual(result["matched_decode_pct"], 72.0)

    def test_draw_gap_activity_uses_relative_offsets_and_excludes_drain(self):
        tx, rx = probes()
        rx["output"]["video"] = [(40, 2000), (60, 3000), (80, 4010)]
        result = netem_measurements(tx, rx, 1000, 4000)["video"]["output"]
        self.assertEqual(result["draw_gap_activity"], {
            "start_ms": 0, "end_ms": 1000,
            "published": 19, "received": 19, "decoded": 19,
        })

    def test_duplicate_and_noncausal_outputs_in_the_drain_are_rejected(self):
        for pts, at in ((99, 5400), (99, 4600)):
            tx, rx = probes()
            if at < 5000:
                rx["decoded"]["video"].pop()
            rx["decoded"]["video"].append((pts, at))
            with self.assertRaises(RuntimeError):
                netem_measurements(tx, rx, 0, 5000)

    def test_longer_sample_requires_sustained_decode_progress(self):
        tx, rx = probes()
        self.assertEqual(netem_measurements(tx, rx, 0, 5000)["audio"]["decode_gap_p99_ms"], 20)
        with self.assertRaisesRegex(RuntimeError, "Insufficient audio"):
            netem_measurements(tx, rx, 0, 15000, sample_seconds=15)


if __name__ == "__main__":
    unittest.main()
