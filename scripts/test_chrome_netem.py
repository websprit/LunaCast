#!/usr/bin/env python3
"""Synthetic Chrome call probes. No browser or cluster required."""

import contextlib
import io
import json
import unittest

from e2e_chrome_meeting import netem_measurements, report_netem_call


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


class NetemMeasurementsTest(unittest.TestCase):
    def test_media_bitrate_uses_encrypted_payloads_inside_the_live_sample(self):
        tx, rx = probes()
        tx["sizes"] = {
            "audio": [(100, t) for _, t in tx["sent"]["audio"]],
            "video": [(1000, t) for _, t in tx["sent"]["video"]] + [(9000, -5), (9000, 5200)],
        }
        result = netem_measurements(tx, rx, 0, 5000)
        self.assertEqual(result["video"]["published_payload_kbps"], 160.0)
        self.assertEqual(result["audio"]["published_payload_kbps"], 40.0)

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
        self.assertEqual(result["decode_stalls_200ms"], 3)  # 200, 1000, 300
        self.assertEqual(result["decode_stalls_1s"], 1)
        self.assertEqual(result["matched_decode_pct"], 72.0)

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
