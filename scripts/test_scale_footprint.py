import io
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from contextlib import closing, redirect_stderr, redirect_stdout
from unittest.mock import patch

import scale_footprint
from burst_footprint import MIB
from scale_footprint import (
    ScaleCheckError,
    count_store_items_readonly,
    evaluate_b10,
    parse_footprint_bytes,
    parse_power_source,
)


ROOT = Path(__file__).resolve().parent.parent
BUDGETS = json.loads((ROOT / "bench/budgets.json").read_text())["budgets"]


class ScaleFootprintTests(unittest.TestCase):
    def test_footprint_and_power_parsers_fail_closed(self):
        self.assertEqual(parse_footprint_bytes("    phys_footprint: 20971520 B\n"), 20 * MIB)
        with self.assertRaisesRegex(ScaleCheckError, "phys_footprint"):
            parse_footprint_bytes("phys_footprint_peak: 20971520 B\n")
        with self.assertRaisesRegex(ScaleCheckError, "phys_footprint"):
            parse_footprint_bytes("phys_footprint: 1 B\nphys_footprint: 2 B\n")

        self.assertEqual(parse_power_source("Now drawing from 'AC Power'\n"), "AC Power")
        self.assertEqual(parse_power_source("Now drawing from 'Battery Power'\n"), "Battery Power")
        self.assertEqual(parse_power_source(""), "unknown")

    def test_readonly_item_count_reads_sqlite_and_refuses_missing_db(self):
        with tempfile.TemporaryDirectory(prefix="orbit-b10-db-") as tmp:
            store = Path(tmp)
            with self.assertRaisesRegex(ScaleCheckError, "orbit.sqlite"):
                count_store_items_readonly(store)
            with closing(sqlite3.connect(store / "orbit.sqlite")) as conn:
                conn.execute("CREATE TABLE item (id TEXT PRIMARY KEY)")
                conn.executemany("INSERT INTO item VALUES (?)", [(f"i{n}",) for n in range(7)])
                conn.commit()
            self.assertEqual(count_store_items_readonly(store), 7)

    def test_b10_evaluation_checks_median_single_run_ceiling_and_gate_preconditions(self):
        # 5 runs on AC, median delta = +1.5 MiB (<= 2.0), max paired delta = +2.1 MiB (<= 2.2) -> within.
        small = [20 * MIB, 20 * MIB, 20 * MIB, 20 * MIB, 20 * MIB]
        large = [int(21.0 * MIB), int(21.5 * MIB), int(21.5 * MIB), int(22.1 * MIB), int(21.4 * MIB)]
        ok = evaluate_b10(small, large, BUDGETS, 120.0, "AC Power")["B10"]
        self.assertEqual(ok["status"], "within")
        self.assertTrue(ok["passed"])
        self.assertAlmostEqual(ok["median_delta_mib"], 1.5, places=2)
        self.assertTrue(ok["small_median_within_b01"])
        self.assertTrue(ok["large_median_within_b01"])

        # Median delta > 2.0 MiB -> over.
        over_med = evaluate_b10(small, [int(22.1 * MIB)] * 5, BUDGETS, 120.0, "AC Power")["B10"]
        self.assertEqual(over_med["status"], "over")
        self.assertFalse(over_med["median_within_limit"])

        # Median <= 2.0 MiB, but one paired delta > 2.2 MiB (10% overage rule) -> over.
        spike = [int(21.0 * MIB), int(21.0 * MIB), int(21.0 * MIB), int(21.0 * MIB), int(22.3 * MIB)]
        over_spike = evaluate_b10(small, spike, BUDGETS, 120.0, "AC Power")["B10"]
        self.assertEqual(over_spike["status"], "over")
        self.assertTrue(over_spike["median_within_limit"])
        self.assertFalse(over_spike["single_runs_within_limit"])

        # Short runs, fewer than 5 runs, or battery -> incomplete (never passed).
        self.assertEqual(evaluate_b10(small[:3], large[:3], BUDGETS, 120.0, "AC Power")["B10"]["status"], "incomplete")
        self.assertEqual(evaluate_b10(small, large, BUDGETS, 30.0, "AC Power")["B10"]["status"], "incomplete")
        self.assertEqual(evaluate_b10(small, large, BUDGETS, 120.0, "Battery Power")["B10"]["status"], "incomplete")

    def test_main_interleaves_small_and_large_launches_and_enforces_guards(self):
        with patch("sys.argv", ["scale-footprint.sh"]), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as cm:
                scale_footprint.main()
            self.assertEqual(cm.exception.code, 2)

        order = []

        def fake_seed(store_dir, rows):
            order.append(("seed", rows))
            return rows

        def fake_measure(_exe, store_dir, idle_s):
            scale = store_dir.name
            order.append(("launch", scale, idle_s))
            return 20 * MIB if "1000" == scale.split("-")[1] else int(21.2 * MIB)

        out = io.StringIO()
        with patch("sys.argv", ["scale-footprint.sh", "--owner-run", "--runs", "5"]), \
             patch.object(scale_footprint, "read_power_source", return_value="AC Power"), \
             patch.object(scale_footprint, "verify_installed_executable", return_value=Path("/Applications/Orbit.app/Contents/MacOS/Orbit")), \
             patch.object(scale_footprint, "ensure_no_orbit_running"), \
             patch.object(scale_footprint, "seed_store", side_effect=fake_seed), \
             patch.object(scale_footprint, "measure_launch_footprint_bytes", side_effect=fake_measure), \
             patch.object(scale_footprint, "collect_environment", return_value={"machine": "Mac", "macos": "27.2", "power_source": "AC Power", "battery_allowed": False}), \
             redirect_stdout(out), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as cm:
                scale_footprint.main()
            self.assertEqual(cm.exception.code, 0)

        # Confirm exact interleaved A/B launch order: seed 1k, seed 100k, then (1k, 100k) x 5.
        self.assertEqual(order[:2], [("seed", 1000), ("seed", 100000)])
        self.assertEqual([step[1] for step in order[2:]], ["store-1000", "store-100000"] * 5)
        report = json.loads(out.getvalue())
        self.assertTrue(report["B10"]["passed"])
        self.assertEqual(report["B10"]["status"], "within")
        self.assertAlmostEqual(report["B10"]["median_delta_mib"], 1.2, places=2)


if __name__ == "__main__":
    unittest.main()
