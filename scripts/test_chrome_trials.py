"""Exercise the sanitized Chrome trial export without a cluster or browser."""
import contextlib
import csv
import io
import json
from pathlib import Path
import tempfile
import unittest

from summarize_chrome_trials import FIELDS, main, summarize


def reports(tag, *frames):
    return [f"CHROME_NETEM_{tag} sender{i} " + json.dumps(frame) for i, frame in enumerate(frames, 1)]


def key_report(**changes):
    stats = dict(keyTargets=6, keyReduced=1, keyCritical=1, keyBytes=2000, keyParityZero=2,
                 keyParityOne=2, keyParityTwo=2, videoBytes=10000, parityBytes=800, paritySent=6,
                 parityReceived=5, budgetSkipped=1, pressureSkipped=0, protected=4, partial=2,
                 recovered=1, duplicates=1, invalid=0, held=1, heldRecovered=1, expired=0)
    return {**stats, **changes}


def key_hold(count, **changes):
    return dict(dict(pts=1473690, missing=count, bytes=630 * count, authenticated=1001,
                     decoded=1003, drawn=1004, release=1804, original=1837), **changes)


def repair_report(**changes):
    stats = dict(requests=4, timedOut=0, responses=3, recovered=2, duplicates=1, late=1, invalid=0,
                 served=1, missed=2, videoBytes=5250, servedBytes=200, receivedBytes=300,
                 receivedVideoBytes=7500, targeted=3, merged=2, earlyRefresh=1, fallback=0,
                 useful=1, cancelled=1, lowYieldSkipped=4, deadlineSkipped=5, pressureSkipped=3)
    return {**stats, **changes}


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

    def test_timely_draws_use_all_publications_and_the_worse_direction(self):
        self.assertIsNone(self.write().get("video_drawn_before_350ms_pct"))
        first = self.data["sender1"]["video"]
        first["published"] = 120
        first["output"].update(drawn_before_350ms=81, matched_draw_pct=67.5)
        self.assertEqual(self.write()["result"], "invalid")
        second = self.data["sender2"]["video"]["output"]
        second["drawn_before_350ms"] = 77
        self.assertEqual(self.write()["video_drawn_before_350ms_pct"], 67.5)
        for bad in (78, -1, True, 76.5):
            second["drawn_before_350ms"] = bad
            self.assertEqual(self.write()["result"], "invalid")

    def test_uplink_hold_requires_evidence_in_each_direction_and_limits_publisher_silence(self):
        self.profile["uplink_close_ms"] = 980
        a, b = (s["video"] for s in self.data.values())
        a.update(publish_gap_max_ms=145, uplink=dict(hold_ms=980, held=42, peak=52, probes=4, write_gap_max_ms=146))
        self.assertEqual(self.write()["result"], "invalid")
        b.update(publish_gap_max_ms=139, uplink=dict(hold_ms=980, held=34, peak=57, probes=6, write_gap_max_ms=141))
        row = self.write()
        self.assertEqual(row["result"], "pass")
        self.assertEqual((row["video_publish_gap_max_ms"], row["uplink_held"],
                          row["uplink_peak"], row["uplink_probes"]), (145, 76, 57, 10))
        self.assertEqual(row["uplink_write_gap_max_ms"], 146)
        for field, value in (("peak", 24), ("probes", 0), ("write_gap_max_ms", 320)):
            saved = b["uplink"][field]
            b["uplink"][field] = value
            self.assertEqual(self.write()["result"], "output_failed")
            b["uplink"][field] = saved
        a["publish_gap_max_ms"] = 320
        self.assertEqual(self.write()["result"], "output_failed")
        a["uplink"]["held"] = -1
        self.assertEqual(self.write()["result"], "invalid")

    def test_worst_directions_and_legacy_config(self):
        row = self.write()
        self.assertEqual(row["strict_ok"], 1)
        self.assertEqual((row["first_ready"], row["handshake_reports"]), (2, 2))
        self.assertEqual(row["server_quic_cc"], "cubic")
        self.assertEqual(row["video_delivery_ms"], 500)
        self.assertEqual((row["repair_ms"], row["refresh_ms"], row["repair_hold"]), (0, 0, None))
        self.assertEqual((row["fec_window"], row["temporal_layers"]), (0, 1))
        self.assertEqual((row["key_recovery"], row["key_hold"], row["key_reports"]), ("off", 0, 0))
        self.assertEqual((row["repair_reports"], row["temporal_reports"]), (0, 0))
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

    def test_four_delta_fec_requires_an_actual_p5_repair_on_each_tab_for_injection(self):
        self.profile.update(fec_pct=25, fec_window=4, fec_hold="p5")
        fec = dict(ready=True, lifetimeVideoBytes=10000, lifetimeParityBytes=2500, paritySent=3,
                   parityReceived=3, invalid=0, duplicates=2, recoveredKey=0, recoveredDelta=2, heldRecovered=1,
                   late=1, videoBytes=2000, parityBytes=400, payloadBytes=250, recoveredP5=1, pressureSkipped=2)
        row = self.write(extras=reports("FEC", fec, fec))
        self.assertEqual((row["strict_ok"], row["fec_recovered_p5"], row["fec_pressure_skipped"]), (1, 2, 4))
        self.assertIsNone(row["fec_held_expired"])
        row = self.write(extras=reports("FEC", dict(fec, held=2, heldExpired=1), dict(fec, held=1, heldExpired=0)))
        self.assertEqual((row["fec_held"], row["fec_held_recovered"], row["fec_held_expired"]), (3, 2, 1))
        row = self.write(extras=reports("FEC", fec, dict(fec, recoveredP5=0)))
        self.assertEqual(row["result"], "experiment_failed")
        for changes in (dict(fec_window=0), dict(fec_hold="key"), dict(fec_pct=0), dict(fec_window=2)):
            with self.subTest(changes=changes):
                self.profile.update(fec_pct=25, fec_window=4, fec_hold="p5")
                self.profile.update(changes)
                self.assertEqual(self.write(extras=reports("FEC", fec, fec))["result"], "invalid")

    def test_repair_combines_bytes_before_division_and_checks_each_injected_direction(self):
        self.profile.update(repair_ms=100, refresh_ms=180, repair_hold="publisher")
        repair = dict(requests=4, timedOut=1, responses=3, recovered=2, duplicates=1, late=1, invalid=0,
                      served=1, missed=2, videoBytes=5250, servedBytes=200, receivedBytes=300, receivedVideoBytes=7500,
                      targeted=3, merged=2, earlyRefresh=1, fallback=0, diagnostic="secret")
        other = dict(repair, receivedBytes=100, receivedVideoBytes=500)
        row = self.write(extras=reports("REPAIR", repair, other))
        self.assertEqual(row["strict_ok"], 1)
        self.assertEqual((row["repair_ms"], row["refresh_ms"], row["repair_hold"]), (100, 180, "publisher"))
        self.assertEqual((row["repair_reports"], row["repair_requests"], row["repair_timed_out"]), (2, 8, 2))
        self.assertEqual((row["repair_received_bytes"], row["repair_received_video_bytes"]), (400, 8000))
        self.assertEqual((row["repair_overhead_pct"], row["repair_early_refresh"]), (5, 2))
        self.assertIsNone(row.get("repair_useful"))
        self.assertIsNone(row.get("repair_useful_pct"))
        self.assertNotIn("secret", str(row))
        self.assertLessEqual(set(row), set(FIELDS))
        for key in ("recovered", "duplicates", "served", "invalid"):
            with self.subTest(key=key):
                bad = {**other, key: int(key == "invalid")}
                self.assertEqual(self.write(extras=reports("REPAIR", repair, bad))["result"], "experiment_failed")
        self.profile["repair_hold"] = "subscriber"
        cached = dict(repair, served=0)
        self.assertEqual(self.write(extras=reports("REPAIR", cached, cached))["strict_ok"], 1)
        self.profile["repair_hold"] = None
        clean = dict(cached, recovered=0, duplicates=0, receivedVideoBytes=0, receivedBytes=0)
        row = self.write(extras=reports("REPAIR", clean, clean))
        self.assertEqual(row["strict_ok"], 1)
        self.assertIsNone(row.get("repair_overhead_pct"))
        row = self.write(extras=reports("REPAIR", repair))
        self.assertEqual((row["result"], row["repair_reports"]), ("experiment_failed", 1))
        self.assertNotIn("repair_received_bytes", row)
        self.assertEqual(self.write(extras=reports("REPAIR", repair, dict(repair, late=False)))["result"], "invalid")
        duplicate = reports("REPAIR", repair) * 2
        self.assertEqual(self.write(extras=duplicate)["result"], "invalid")

    def test_key_shards_budget_and_useful_requests_are_weighted_by_actual_totals(self):
        self.profile.update(camera_resolution="adaptive-ramp", repair_ms=100, key_recovery="full", key_hold=2)
        other = key_report(videoBytes=20000, parityBytes=700, diagnostic="secret")
        repair = reports("REPAIR", repair_report(), repair_report(requests=6, useful=2))
        holds = reports("KEY_HOLD", key_hold(2), key_hold(2, drawn=1008.75))
        row = self.write(extras=repair + reports("KEY", key_report(), other) + holds)
        self.assertEqual((row["strict_ok"], row["key_reports"], row["key_hold"]), (1, 2, 2))
        self.assertEqual((row["key_targets"], row["key_bytes"], row["key_parity_two"]), (12, 4000, 4))
        self.assertEqual((row["key_recovered"], row["key_held_recovered"], row["key_protected"]), (2, 2, 8))
        self.assertEqual((row["key_video_bytes"], row["key_parity_bytes"]), (30000, 1500))
        self.assertEqual((row["key_overhead_pct"], row["key_overhead_max_pct"], row["key_budget_ok"]), (5, 8, 1))
        self.assertEqual((row["key_draw_lead_min_ms"], row["key_draw_lead_max_ms"]), (795.25, 800))
        self.assertNotIn("1473690", str(row))
        self.assertEqual((row["repair_useful"], row["repair_cancelled"], row["repair_useful_pct"]), (3, 2, 30))
        self.assertEqual((row["repair_low_yield_skipped"], row["repair_deadline_skipped"],
                          row["repair_pressure_skipped"]), (8, 10, 6))
        self.assertNotIn("secret", str(row))
        self.assertLessEqual(set(row), set(FIELDS))
        self.assertEqual(len(FIELDS), len(set(FIELDS)))
        # One byte over budget fails even when rounded percentages and the pair's total fit.
        bad = key_report(videoBytes=10000000, parityBytes=800001)
        row = self.write(extras=repair + reports("KEY", bad, other) + holds)
        self.assertEqual((row["key_budget_ok"], row["key_overhead_max_pct"], row["strict_ok"]), (0, 8, 0))

    def test_key_recovery_requires_evidence_per_peer(self):
        self.profile.update(camera_resolution="adaptive-ramp", repair_ms=100, key_recovery="full", key_hold=1)
        repair = reports("REPAIR", repair_report(), repair_report())
        holds = reports("KEY_HOLD", key_hold(1), key_hold(1))
        for key in ("held", "heldRecovered", "duplicates", "recovered", "paritySent", "parityReceived",
                    "invalid", "videoBytes", "keyTargets", "keyBytes", "protected", "partial"):
            with self.subTest(key=key):
                bad = key_report(**{key: int(key == "invalid")})
                self.assertEqual(self.write(extras=repair + reports("KEY", key_report(), bad) + holds)["result"],
                                 "experiment_failed")
        missing = self.write(extras=repair + reports("KEY", key_report()))
        self.assertEqual((missing["result"], missing["key_reports"]), ("experiment_failed", 1))
        self.assertNotIn("key_parity_bytes", missing)
        self.assertEqual(self.write(extras=repair + reports("KEY", key_report()) * 2)["result"], "invalid")
        keys = reports("KEY", key_report(), key_report())
        self.assertEqual(self.write(extras=repair + keys + holds)["strict_ok"], 1)
        self.assertEqual(self.write(extras=repair + keys + holds[:1])["result"], "experiment_failed")
        self.assertEqual(self.write(extras=repair + keys + holds + holds[:1])["result"], "invalid")
        for changes in (dict(missing=2), dict(authenticated=None), dict(decoded=1000), dict(drawn=1804),
                        dict(release=float("inf")), dict(original=1803), dict(pts=False), dict(bytes=721)):
            with self.subTest(changes=changes):
                bad = reports("KEY_HOLD", key_hold(1), key_hold(1, **changes))
                row = self.write(extras=repair + keys + bad)
                self.assertEqual(row["result"], "experiment_failed")
                self.assertNotIn("key_draw_lead_min_ms", row)
        for field in ("useful", "cancelled", "lowYieldSkipped", "deadlineSkipped", "pressureSkipped"):
            with self.subTest(field=field):
                bad = repair_report()
                del bad[field]
                self.assertEqual(self.write(extras=reports("REPAIR", bad, repair_report()) + keys)["result"], "invalid")
        for changes in (dict(held=False), dict(invalid=-1), dict(partial="secret"), dict(recovered=1.2)):
            with self.subTest(changes=changes):
                row = self.write(extras=repair + reports("KEY", key_report(), key_report(**changes)))
                self.assertEqual(row["result"], "invalid")
                self.assertNotIn("secret", str(row))
        self.profile["key_hold"] = 0
        idle = key_report(held=0, heldRecovered=0, duplicates=0, recovered=0, partial=0)
        self.assertEqual(self.write(extras=repair + reports("KEY", idle, idle))["strict_ok"], 1)

    def test_selective_and_budget_modes_do_not_need_parity_or_a_fetch_attempt(self):
        self.profile.update(camera_resolution="adaptive-ramp", repair_ms=100)
        selective = dict.fromkeys(key_report(), 0)
        budget = dict(selective, keyTargets=6, keyBytes=5000, keyParityZero=2, keyParityOne=4)
        idle = repair_report(requests=0, responses=0, recovered=0, duplicates=0, useful=0, cancelled=0,
                             receivedBytes=0, servedBytes=0, served=0)
        repair = reports("REPAIR", idle, idle)
        for mode, no_fec in (("selective", selective), ("budget", budget)):
            with self.subTest(mode=mode):
                self.profile["key_recovery"] = mode
                row = self.write(extras=repair + reports("KEY", no_fec, no_fec))
                self.assertEqual(row["strict_ok"], 1)
                self.assertIsNone(row.get("repair_useful_pct"))
                self.assertEqual(self.write(extras=repair + reports("KEY", no_fec, dict(no_fec, invalid=1)))["result"],
                                 "experiment_failed")
                self.assertEqual(self.write(extras=repair)["result"], "experiment_failed")
                self.assertEqual(self.write(extras=repair + reports("KEY", selective, budget))["strict_ok"], 0)
        self.profile["key_recovery"] = "off"
        self.assertEqual(self.write(extras=repair + reports("KEY", no_fec, no_fec))["result"], "experiment_failed")

    def test_invalid_key_recovery_profile_is_not_exported(self):
        base = dict(self.profile, camera_resolution="adaptive-ramp", repair_ms=100, key_recovery="full")
        for changes in (dict(key_recovery="=secret"), dict(key_hold=False), dict(key_hold=3), dict(key_hold=-1),
                        dict(key_recovery="off", key_hold=1), dict(key_recovery="budget", key_hold=2),
                        dict(repair_ms=0), dict(camera_resolution="adaptive"), dict(temporal_layers=2),
                        dict(fec_pct=25), dict(repair_hold="subscriber", key_hold=1),
                        dict(key_recovery="sliding", repair_hold="publisher"),
                        dict(key_recovery="adaptive", camera_resolution="720p")):
            with self.subTest(changes=changes):
                self.profile = dict(base, **changes)
                row = self.write()
                self.assertEqual(row["result"], "invalid")
                self.assertNotIn("secret", str(row))

    def test_idr_requires_authentication_evidence_and_third_shard_per_peer(self):
        self.profile.update(camera_resolution="adaptive-ramp", repair_ms=100, key_recovery="idr",
                            key_hold=3, media_policy="keyframe", server_quic_engine="moonquic")
        key = key_report(keyParityTwo=1, keyParityThree=1, keyNarrow=1, deliveryReduced=1,
                         thirdSent=1, recoveredThree=1, ackSent=5, ackReceived=4, ackDelayMs=1800,
                         ackInvalid=0, ackBytes=600, paritySent=7)
        fetch = repair_report(adaptiveEarly=2, adaptiveDeferred=0)
        base = reports("REPAIR", fetch, fetch) + reports("KEY_HOLD", key_hold(3), key_hold(3))
        row = self.write(extras=base + reports("KEY", key, key))
        self.assertEqual((row["strict_ok"], row["key_third_sent"], row["key_ack_received"]), (1, 2, 8))
        for bad in (dict(ackReceived=0), dict(ackInvalid=1), dict(recoveredThree=0),
                    dict(thirdSent=0), dict(paritySent=13), dict(ackDelayMs=9000)):
            row = self.write(extras=base + reports("KEY", key, dict(key, **bad)))
            self.assertEqual(row["result"], "experiment_failed")
        del key["ackDelayMs"]
        self.assertEqual(self.write(extras=base + reports("KEY", key, key))["result"], "invalid")

    def test_only_moonquic_keyframe_can_report_promoted_retries(self):
        self.profile.update(media_policy="keyframe", server_quic_engine="moonquic")
        evidence = dict(promote=3, demote=1, retry=4, comment="secret")
        extra = ["CHROME_NETEM_IDR_PRIORITY " + json.dumps(evidence)]
        row = self.write(extras=extra)
        self.assertEqual((row["idr_promote"], row["idr_demote"], row["idr_retry"]), (3, 1, 4))
        self.assertNotIn("secret", str(row))
        for change in (dict(retry=-1), dict(promote=False), dict(demote="1")):
            bad = ["CHROME_NETEM_IDR_PRIORITY " + json.dumps(dict(evidence, **change))]
            self.assertEqual(self.write(extras=bad)["result"], "invalid")
        self.assertEqual(self.write(extras=extra * 2)["result"], "invalid")
        self.profile["media_policy"] = "priority"
        self.assertEqual(self.write(extras=extra)["result"], "invalid")
        self.profile.update(media_policy="keyframe", server_quic_engine="quiche")
        self.assertEqual(self.write()["result"], "invalid")

    def test_adaptive_gap_counters_are_paired_and_bounded_per_receiver(self):
        self.profile.update(camera_resolution="adaptive-ramp", repair_ms=100, key_recovery="adaptive")
        key = key_report(held=0, heldRecovered=0)
        keys = reports("KEY", key, key)
        left = repair_report(adaptiveEarly=2, adaptiveDeferred=0, singleSuccessor=2,
                             multiRefresh=1, referenceRefresh=0)
        right = dict(left, singleSuccessor=1, multiRefresh=0, referenceRefresh=1)
        row = self.write(extras=keys + reports("REPAIR", left, right))
        self.assertEqual(row["strict_ok"], 1)
        self.assertEqual((row["repair_single_successor"], row["repair_multi_refresh"],
                          row["repair_reference_refresh"]), (3, 1, 1))
        for bad in (dict(singleSuccessor=5), dict(multiRefresh=1), dict(targeted=0)):
            row = self.write(extras=keys + reports("REPAIR", left, dict(right, **bad)))
            self.assertEqual(row["result"], "experiment_failed")
        del right["referenceRefresh"]
        self.assertEqual(self.write(extras=keys + reports("REPAIR", left, right))["result"], "invalid")

    def test_isolated_repair_needs_two_complete_receiving_directions(self):
        self.profile.update(camera_resolution="adaptive-ramp", repair_ms=100, key_recovery="adaptive",
                            repair_hold="isolated")
        key = key_report(held=0, heldRecovered=0)
        fetch = repair_report(adaptiveEarly=0, adaptiveDeferred=0, singleSuccessor=1)
        extra = reports("KEY", key, key) + reports("REPAIR", fetch, fetch)
        held = dict(successor=40, request=140, authenticated=185, decoded=186, nextDraw=190,
                    release=340, original=843, duplicate=844)
        row = self.write(extras=extra + reports("ISOLATED", held, dict(held, nextDraw=205)))
        self.assertEqual((row["strict_ok"], row["isolated_draw_max_ms"]), (1, 205))
        for bad in ((held,), (held, dict(held, release=190)), (held, dict(held, request=39)),
                    (held, dict(held, nextDraw=340, release=350)), (held, dict(held, duplicate=842))):
            self.assertEqual(self.write(extras=extra + reports("ISOLATED", *bad))["result"], "experiment_failed")

    def test_adaptive_and_sliding_counters_have_independent_requirements(self):
        self.profile.update(camera_resolution="adaptive-ramp", repair_ms=100, key_recovery="adaptive")
        key = key_report(held=0, heldRecovered=0)
        keys = reports("KEY", key, key)
        fetch = repair_report(adaptiveEarly=2, adaptiveDeferred=0)
        repair = reports("REPAIR", fetch, dict(fetch, requests=8, adaptiveEarly=3, adaptiveDeferred=5))
        self.assertEqual(self.write(extras=keys + repair)["strict_ok"], 1)
        excessive = reports("REPAIR", fetch, dict(fetch, adaptiveDeferred=3))
        self.assertEqual(self.write(extras=keys + excessive)["result"], "experiment_failed")
        for bad in (repair_report(), dict(fetch, adaptiveEarly=False), dict(fetch, adaptiveDeferred=-1)):
            self.assertEqual(self.write(extras=keys + reports("REPAIR", bad, fetch))["result"], "invalid")
        slide = dict(videoBytes=10000, parityBytes=800, paritySent=3, parityReceived=3, overlappingSent=0,
                     recovered=2, duplicates=1, invalid=0, pressureSkipped=1, budgetSkipped=0, expired=0,
                     decodedBeforeWire=2, drawnBeforeWire=1)
        other = dict(slide, videoBytes=20000, parityBytes=700, overlappingSent=1, diagnostic="secret")
        payload = keys + repair + reports("SLIDING", slide, other)
        self.assertEqual(self.write(extras=payload)["result"], "experiment_failed")
        self.profile["key_recovery"] = "sliding"
        row = self.write(extras=payload)
        self.assertEqual((row["strict_ok"], row["sliding_reports"], row["key_budget_ok"]), (1, 2, 1))
        self.assertEqual((row["repair_adaptive_early"], row["repair_adaptive_deferred"]), (5, 5))
        self.assertEqual((row["sliding_budget_ok"], row["sliding_overhead_pct"], row["sliding_overhead_max_pct"]),
                         (1, 5, 8))
        self.assertEqual((row["sliding_overlapping_sent"], row["sliding_decoded_before_wire"],
                          row["sliding_drawn_before_wire"]), (1, 4, 2))
        self.assertLessEqual(set(row), set(FIELDS))
        self.assertNotIn("secret", str(row))
        for reports_seen in ((), (slide,)):
            bad = self.write(extras=keys + repair + reports("SLIDING", *reports_seen))
            self.assertEqual(bad["result"], "experiment_failed")
            self.assertNotIn("sliding_recovered", bad)
        for changes in (dict(parityBytes=801), dict(videoBytes=0), dict(paritySent=0), dict(overlappingSent=2),
                        dict(parityReceived=0), dict(invalid=1), dict(decodedBeforeWire=3), dict(drawnBeforeWire=3)):
            with self.subTest(changes=changes):
                bad = self.write(extras=keys + repair + reports("SLIDING", dict(slide, **changes), other))
                self.assertEqual(bad["result"], "experiment_failed")
        for bad in (dict(slide, expired=False), dict(slide, parityBytes=-1), dict(slide, recovered=1.5)):
            self.assertEqual(self.write(extras=keys + repair + reports("SLIDING", bad, other))["result"], "invalid")

    def test_temporal_layers_require_valid_enhancement_and_base_on_both_tabs(self):
        temporal = dict(encoded=100, base=26, enhancement=74, skipped=10, invalid=0)
        complete = reports("TEMPORAL", temporal, temporal)
        self.assertEqual(self.write(extras=complete)["result"], "experiment_failed")
        self.profile.update(temporal_layers=3)
        row = self.write(extras=complete)
        self.assertEqual((row["strict_ok"], row["temporal_reports"], row["temporal_encoded"]), (1, 2, 200))
        self.assertEqual((row["temporal_base"], row["temporal_enhancement"], row["temporal_skipped"]), (52, 148, 20))
        self.assertLessEqual(set(row), set(FIELDS))
        self.assertEqual(self.write(extras=complete[:1])["result"], "experiment_failed")
        for changes in (dict(base=0), dict(enhancement=0), dict(invalid=1), dict(encoded=0)):
            with self.subTest(changes=changes):
                extras = reports("TEMPORAL", dict(temporal, **changes), temporal)
                self.assertEqual(self.write(extras=extras)["result"], "experiment_failed")
        self.profile["repair_ms"] = 80
        self.assertEqual(self.write(extras=complete)["result"], "experiment_failed")

    def test_unsafe_experiment_settings_never_reach_the_csv(self):
        base = self.profile
        for changes in (dict(repair_hold="=secret"), dict(repair_hold="publisher"), dict(temporal_layers=True),
                        dict(repair_ms=100, refresh_ms=100), dict(refresh_ms=120), dict(temporal_layers=0),
                        dict(repair_ms=0.0), dict(repair_ms=10), dict(repair_ms=250)):
            with self.subTest(changes=changes):
                self.profile = dict(base, **changes)
                row = self.write()
                self.assertEqual(row["result"], "invalid")
                self.assertNotIn("secret", str(row))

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
