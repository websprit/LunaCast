#!/usr/bin/env python3
"""Offline tests for the native QUIC netem export."""

import contextlib
import csv
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import summarize_quic_matrix as matrix


def sample(engine="moonquic", received=5000):
    return dict(
        server_quic_engine=engine, server_quic_cc="bbr", quic_cc="bbr", profile="loss5_rtt60_reord2",
        loss_pct=5, rtt_ms=60, jitter_ms=8, reorder_pct=2, subs=10, frames=500,
        sframe=True, bitrate_mbps=10, received=received, expected=5000, delivery_pct=received / 50,
        auth_errors=0, setup_retries=0, initial_restarts=0, closed_early=0, scheduled_over_1s=0,
        publish_ms=10000, blocked_ms=1, offered_mbps=10, media_elapsed_ms=12500, elapsed_ms=20000,
        first_frame_p50_ms=40, e2e_p50_ms=80, e2e_p95_ms=90, e2e_p99_ms=100,
        scheduled_p99_ms=110, scheduled_max_ms=120, transport={"worst_subscriber_p99_ms": 112},
        metrics_status="ok", token="PRIVATE", server_rss_kb=1024,
    )


def case(**changes):
    raw = sample()
    raw.update(changes)
    fields = {k: raw[k] for k in ("server_quic_engine", "frames", *matrix.CELL_FIELDS)}
    return matrix.measure(raw, dict(suite="loss", requested_cc="bbr", **fields))


class NativeMatrixTests(unittest.TestCase):
    def test_plan_covers_each_case_once(self):
        for suite, expected in zip(matrix.SUITES, (36, 72, 144, 64)):
            cells = [(filename, cell) for filename, *_, batch in matrix.plan(suite, matrix.SEEDS)
                     for cell in batch]
            self.assertEqual(len(cells), expected)
            self.assertEqual(len(set(cells)), expected)

    def test_failures_exclude_unknown_frames_and_keep_partial_latency(self):
        partial = case(received=2500, delivery_pct=50, scheduled_over_1s=5, e2e_p99_ms=400,
                       transport={"worst_subscriber_p99_ms": 600}, initial_restarts=None)
        error = case(error="PRIVATE")
        self.assertNotIn("received", error)
        self.assertNotIn("rx_mbps", error)
        group, = matrix.summarize([case(), partial, error])
        self.assertEqual([group[k] for k in ("cases", "measured", "complete", "partial", "error")],
                         [3, 2, 1, 1, 1])
        self.assertEqual(group["expected"], 10000)
        self.assertEqual(group["received"], 7500)
        self.assertEqual(group["delivery_pct"], 75)
        self.assertEqual(group["scheduled_over_1s"], 5)
        self.assertEqual(group["rx_mbps_median"], 60)
        self.assertEqual(group["wall_rx_mbps_median"], 37.5)
        self.assertEqual(group["e2e_p99_ms_median"], 250)
        self.assertEqual(group["worst_subscriber_p99_ms"], 600)
        self.assertIsNone(group["initial_restarts"])

    def test_zero_receipts_and_missing_measurements_are_distinct(self):
        empty = case(received=0, delivery_pct=0)
        self.assertEqual(empty["rx_mbps"], 0)
        self.assertNotIn("e2e_p99_ms", empty)
        group, = matrix.summarize([empty, case(auth_errors=1)])
        self.assertEqual(group["complete"], 0)
        self.assertEqual(group["auth_failed"], 1)
        self.assertEqual(group["empty"], 1)
        self.assertEqual(group["e2e_p99_ms_median"], 100)
        failed, = matrix.summarize([case(error="PRIVATE")])
        for key in ("received", "delivery_pct", "auth_errors", "rx_mbps_median", "scheduled_max_ms"):
            self.assertIsNone(failed[key])

    def test_reject_inconsistent_counts_or_untrusted_cells(self):
        for key, value in (("received", 5001), ("auth_errors", True), ("scheduled_over_1s", 5001),
                           ("elapsed_ms", 0), ("e2e_p99_ms", float("nan")), ("delivery_pct", 50),
                           ("server_quic_cc", "cubic"), ("quic_cc", "=PRIVATE"),
                           ("setup_retries", "PRIVATE"), ("server_cpu_ms", float("inf"))):
            with self.subTest(key=key), self.assertRaises(ValueError) as error:
                case(**{key: value})
            self.assertNotIn("PRIVATE", str(error.exception))

    def test_cli_keeps_default_and_explicit_cc_separate_and_omits_secrets(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "classic").mkdir()
            for filename, engine, cc, seed, cells in matrix.plan("classic", [17]):
                (profile, subs, _, _), = cells
                raw = sample(engine, 125 * subs)
                raw.update(zip(matrix.NETWORK_FIELDS, matrix.NETWORKS[profile]))
                raw.update(profile=profile, frames=125, subs=subs, expected=125 * subs, delivery_pct=100)
                if cc == "default" and engine == "msquic":
                    raw.update(server_quic_cc="cubic", error="PRIVATE")
                data = dict(schema_version=2, seed=str(seed), fps=50, receive_tail_ms=8000,
                            results=[raw], secret="PRIVATE")
                path = root / "classic" / filename
                path.write_text(json.dumps(data))
            output = root / "cases.csv"
            argv = ["summarize", str(root), "--suite", "classic", "--seeds", "17", "--csv", str(output)]
            with patch("sys.argv", argv), contextlib.redirect_stdout(io.StringIO()) as summary:
                matrix.main()
            self.assertNotIn("PRIVATE", output.read_text() + summary.getvalue())
            rows = list(csv.DictReader(output.read_text().splitlines()))
            self.assertEqual(len(rows), 24)
            self.assertEqual(len(list(csv.DictReader(summary.getvalue().splitlines()))), 24)
            errors = [r for r in rows if r["outcome"] == "error"]
            self.assertEqual(len(errors), 2)
            self.assertTrue(all(r["server_quic_cc"] == "cubic" and not r["received"] for r in errors))
            for results in ([], [raw, raw], [dict(raw, loss_pct=99)]):
                path.write_text(json.dumps(dict(data, results=results)))
                with self.assertRaises(ValueError):
                    list(matrix.read_cases(root, "classic", [17]))
            path.unlink()
            with self.assertRaisesRegex(ValueError, "missing"):
                list(matrix.read_cases(root, "classic", [17]))


if __name__ == "__main__":
    unittest.main()
