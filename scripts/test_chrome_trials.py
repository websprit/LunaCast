"""Exercise the sanitized Chrome trial export without a cluster or browser."""
import contextlib
import csv
import io
import json
from pathlib import Path
import tempfile
import unittest

from summarize_chrome_trials import FIELDS, main, summarize


def direction(draws, matched, p99, gap, audio_gap):
    return {
        "video": {"published": 100, "published_payload_kbps": draws * 4, "decoded": 100,
                  "decoded_resolutions": {"1280x720": draws, "640x360": 100 - draws},
                  "output": {"draw_callbacks": draws, "matched_drawn": matched, "matched_draw_pct": matched,
                             "matched_publish_to_draw_p99_ms": p99, "draw_gap_max_ms": gap, "draw_stalls_1s": 0}},
        "audio": {"published": 200,
                  "output": {"queue_callbacks": 180, "matched_queued": 190, "matched_queue_pct": 95,
                             "matched_publish_to_queue_p99_ms": 78, "queue_gap_max_ms": audio_gap,
                             "queue_stalls_1s": 0}},
    }


class ChromeTrialTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.log = self.root / "trial1.log"
        self.status = self.log.with_suffix(".exit")
        self.status.write_text("0\n")
        self.profile = dict(profile="loss20_rtt60_reord2", seed=17, server_quic_engine="quiche",
                            server_quic_cc="cubic", **{"loss-pct": 20, "rtt-ms": 60,
                                                      "jitter-ms": 8, "reorder-pct": 2})
        self.handshakes = [dict(uid=uid, joined=True, attempts=1, rejections=0, ready_ms=45, join_ms=75,
                                opens=[{"status": "ready"}]) for uid in ("sender1", "sender2")]
        self.timing = dict(sample_ms=5010, tail_ms=1000, require_output=True)
        self.data = dict(sender1=direction(80, 81, 250, 410, 50), sender2=direction(90, 77, 200, 560, 45))

    def write(self, *, failed=False, extras=(), markers=True):
        lines = ["Chrome/159.0.8154.58 ignored secret", "CHROME_NETEM_PROFILE " + json.dumps(self.profile)]
        lines.extend("CHROME_NETEM_HANDSHAKE " + json.dumps(h) for h in self.handshakes)
        lines.extend(extras)
        if failed:
            lines.append("CHROME_NETEM_SFRAME_FAILED " + json.dumps(dict(
                **self.timing, measurements=self.data, errors=["secret"], sender1={}, sender2={})))
        else:
            lines.append("CHROME_NETEM_SFRAME_OK " + json.dumps({**self.timing, **self.data}))
        if markers:
            lines.extend(("CHROME_MEETING_E2E_OK", "ALL_CHROME_WEBTRANSPORT_E2E_PASSED"))
        self.log.write_text("\n".join(lines))
        return summarize(self.log)

    def test_worst_directions_and_legacy_config(self):
        row = self.write()
        self.assertEqual(row["strict_ok"], 1)
        self.assertEqual((row["first_ready"], row["handshake_reports"]), (2, 2))
        self.assertEqual(row["server_quic_cc"], "cubic")
        self.assertEqual(row["video_delivery_ms"], 500)
        self.assertIn("video_delivery_ms", row["defaults_used"])
        self.assertEqual((row["video_matched_pct"], row["video_draw_p99_ms"]), (77, 250))
        self.assertEqual((row["max_video_gap_ms"], row["max_audio_gap_ms"]), (560, 50))
        self.assertEqual(row["video_live_fps"], round(80000 / 5010, 4))
        self.assertEqual((row["decoded_720p"], row["decoded_360p"]), (170, 30))
        self.assertEqual(row["chrome"], "159.0.8154.58")
        self.assertNotIn("secret", str(row))

    def test_failed_report_uses_measurements_and_preserves_gap_counts(self):
        for i, d in enumerate(self.data.values()):
            d["video"]["output"].update(draw_stalls_1s=i + 1, draw_gap_max_ms=1000 + i)
        row = self.write(failed=True)
        self.assertEqual(row["result"], "failed_report")
        self.assertEqual((row["strict_ok"], row["output_ok"]), (0, 0))
        self.assertEqual((row["video_stalls_1s"], row["video_stalls_1s_max"]), (3, 2))
        self.assertNotIn("secret", str(row))
        del self.data["sender2"]
        row = self.write(failed=True)
        self.assertEqual(row["result"], "incomplete_pair")
        self.assertNotIn("video_draw_p99_ms", row)

    def test_retry_missing_marker_or_nonzero_exit_prevents_pass(self):
        self.assertEqual(self.write(markers=False)["strict_ok"], 0)
        self.status.write_text("1")
        self.assertEqual(self.write()["strict_ok"], 0)
        self.status.write_text("0")
        self.handshakes[1].update(attempts=2, rejections=1, opens=[{"status": "rejected"}, {"status": "ready"}])
        row = self.write()
        self.assertEqual((row["first_ready"], row["output_ok"], row["strict_ok"]), (1, 1, 0))
        self.handshakes.pop()
        self.assertIsNone(self.write()["ready_max_ms"])

    def test_malformed_or_contradictory_records_cannot_pass(self):
        for duplicate in ("HANDSHAKE " + json.dumps(self.handshakes[0]),
                          "SFRAME_FAILED {}", "PROFILE {}", "QUALITY sender1 {secret"):
            self.assertEqual(self.write(extras=["CHROME_NETEM_" + duplicate])["result"], "invalid")
        self.data["sender1"]["video"]["output"]["matched_draw_pct"] = 100
        self.assertEqual(self.write()["result"], "invalid")
        self.profile["server_quic_cc"] = "=secret"
        row = self.write()
        self.assertEqual(row["strict_ok"], 0)
        self.assertNotIn("secret", str(row))

    def test_quality_and_budget_are_per_peer_and_only_enabled_with_full_pair(self):
        self.profile.update(camera_resolution="adaptive", video_delivery_ms=0, measure_quality=True,
                            fec_pct=15, fec_hold="key")
        fec = dict(ready=True, lifetimeVideoBytes=10000, lifetimeParityBytes=1500, paritySent=2,
                   parityReceived=2, invalid=0, duplicates=2, recoveredKey=1, recoveredDelta=1, heldRecovered=1,
                   late=0, videoBytes=1000, parityBytes=200, payloadBytes=125)
        extras = []
        for i, uid in enumerate(("sender1", "sender2")):
            scores = dict(samples=6, references=7, width=320, height=180, psnr_db=40+i, ssim=.99-i/100)
            extras.append("CHROME_NETEM_QUALITY " + uid + " " + json.dumps(scores))
            extras.append("CHROME_NETEM_FEC " + uid + " " + json.dumps({**fec, "lifetimeParityBytes": 1500-i*500}))
        self.assertEqual(self.write(extras=extras[:-1])["result"], "experiment_failed")
        row = self.write(extras=extras)
        self.assertEqual(row["strict_ok"], 1)
        self.assertEqual(row["video_delivery_ms"], 0)
        self.assertEqual((row["quality_samples"], row["quality_psnr_db"], row["quality_ssim"]), (12, 40, .98))
        self.assertEqual((row["fec_lifetime_overhead_max_pct"], row["fec_budget_ok"]), (15, 1))
        self.assertEqual((row["fec_recovered_key"], row["fec_duplicates"], row["fec_payload_bytes"]), (2, 4, 250))
        # One publisher exceeds its budget even though the pair's average is below 15%.
        extras[1] = "CHROME_NETEM_FEC sender1 " + json.dumps({**fec, "lifetimeParityBytes": 1501})
        row = self.write(extras=extras)
        self.assertEqual((row["fec_budget_ok"], row["strict_ok"]), (0, 0))

    def test_explicit_paths_preserve_missing_trials_and_do_not_export_unrelated_logs(self):
        self.write()
        self.status.unlink()
        (self.root / "unrelated.log").write_text("secret")
        missing = self.root / "missing.log"
        failed = self.root / "early.log"
        failed.write_text("CHROME_NETEM_PROFILE " + json.dumps(self.profile) + "\nsnapshot=secret")
        failed.with_suffix(".exit").write_text("1")
        out = self.root / "metrics.csv"
        with contextlib.redirect_stdout(io.StringIO()):
            main(["--csv", str(out), str(self.log), str(missing), str(failed)])
        with out.open() as f:
            rows = list(csv.DictReader(f))
        self.assertEqual(list(rows[0]), FIELDS)
        self.assertEqual([r["result"] for r in rows], ["missing_exit", "missing_log", "no_report"])
        self.assertEqual(rows[0]["video_matched_pct"], "77")
        self.assertEqual(rows[1]["video_matched_pct"], "")
        self.assertNotIn("secret", out.read_text())
        self.assertNotIn(str(self.root), out.read_text())
        for files in (["=unsafe.log"], ["first.log", "other/first.log"], ["other.csv"], [str(self.root)]):
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                main(["--csv", str(out), *files])


if __name__ == "__main__":
    unittest.main()
