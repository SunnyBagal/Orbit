import io
import json
from pathlib import Path
import sqlite3
import tempfile
import unittest
from contextlib import closing, redirect_stderr, redirect_stdout
from unittest.mock import patch

import copy_latency
from copy_latency import (
    MAX_IMAGE_SIDE,
    MIN_IMAGE_SIDE,
    NUDGE_SETTLE_SECONDS,
    evaluate_b09,
    find_captured_item,
    image_side_for_trial,
    is_ordinary_store_dir,
    nearest_rank_percentile,
    open_store_readonly,
    parse_hid_idle_seconds,
    run_trials,
)


ROOT = Path(__file__).resolve().parent.parent
FIXTURE = json.loads(Path(__file__).with_name("fixtures").joinpath("copy-latency.json").read_text())
BUDGETS = json.loads((ROOT / "bench/budgets.json").read_text())["budgets"]


def create_fixture_store(directory):
    db_path = directory / "orbit.sqlite"
    with closing(sqlite3.connect(db_path)) as conn:
        conn.execute("PRAGMA journal_mode = WAL")
        conn.execute("""
            CREATE TABLE item (
                id TEXT PRIMARY KEY,
                panel TEXT NOT NULL,
                firstCopiedAt REAL NOT NULL,
                lastCopiedAt REAL NOT NULL,
                numberOfCopies INTEGER NOT NULL DEFAULT 1,
                pinOrder INTEGER
            )
        """)
        conn.execute("""
            CREATE TABLE representation (
                itemId TEXT NOT NULL,
                ord INTEGER NOT NULL,
                type TEXT NOT NULL,
                data BLOB,
                blobHash TEXT
            )
        """)
        conn.execute("INSERT INTO item VALUES ('text-1', 'text', 1000.0, 1000.5, 1, NULL)")
        conn.execute("INSERT INTO representation VALUES ('text-1', 0, 'public.utf8-plain-text', ?, NULL)", (b"a" * 128,))
        conn.execute("INSERT INTO item VALUES ('img-1', 'images', 1001.0, 1001.5, 1, NULL)")
        conn.execute("INSERT INTO representation VALUES ('img-1', 0, 'public.png', NULL, ?)", ("b" * 64,))
        conn.commit()
    return db_path


def make_records(latencies, hid=0.2):
    out = []
    for idx, lat in enumerate(latencies):
        out.append({
            "trial": idx,
            "kind": "text" if idx % 2 == 0 else "image",
            "hid_idle_before_copy_seconds": hid,
            "latency_ms": lat,
        })
    return out


class CopyLatencyTests(unittest.TestCase):
    def test_readonly_store_queries_match_shape_only_and_skip_seen_ids(self):
        with tempfile.TemporaryDirectory(prefix="orbit-b09-db-") as tmp:
            store = Path(tmp)
            create_fixture_store(store)
            with closing(open_store_readonly(store)) as conn:
                self.assertEqual(find_captured_item(conn, "text", 1000.0, 128, set()), "text-1")
                self.assertIsNone(find_captured_item(conn, "text", 1000.0, 129, set()))
                self.assertIsNone(find_captured_item(conn, "text", 1000.0, 128, {"text-1"}))
                self.assertIsNone(find_captured_item(conn, "text", 1001.0, 128, set()))
                self.assertEqual(find_captured_item(conn, "image", 1001.0, None, set()), "img-1")
                self.assertIsNone(find_captured_item(conn, "image", 1001.0, None, {"img-1"}))
                # Read-only connection refuses any write attempt.
                with self.assertRaises(sqlite3.OperationalError):
                    conn.execute("DELETE FROM item")

    def test_ordinary_store_directory_is_rejected(self):
        self.assertTrue(is_ordinary_store_dir(Path.home() / "Library/Application Support/Orbit"))
        with tempfile.TemporaryDirectory(prefix="orbit-b09-safe-") as tmp:
            self.assertFalse(is_ordinary_store_dir(tmp))

    def test_hid_parser_and_nearest_rank_percentiles(self):
        self.assertAlmostEqual(parse_hid_idle_seconds("\n".join(FIXTURE["ioreg_active"])), 0.18)
        self.assertAlmostEqual(parse_hid_idle_seconds("\n".join(FIXTURE["ioreg_idle"])), 65.0)
        with self.assertRaisesRegex(ValueError, "HIDIdleTime"):
            parse_hid_idle_seconds("missing")

        self.assertEqual(nearest_rank_percentile([100, 200, 300, 400, 500, 600, 700, 800, 900, 1000], 50), 500)
        self.assertEqual(nearest_rank_percentile([100, 200, 300, 400, 500, 600, 700, 800, 900, 1000], 95), 1000)

    def test_b09_evaluation_checks_limit_misses_hid_and_minimum_trials(self):
        ok_records = make_records([120, 250, 310, 480, 510, 620, 740, 810, 950, 1000.0], hid=0.5)
        passing = evaluate_b09(ok_records, 10, BUDGETS)["B09"]
        self.assertEqual(passing["status"], "within")
        self.assertTrue(passing["passed"])
        self.assertEqual(passing["all"]["captured"], 10)
        self.assertEqual(passing["text"]["captured"], 5)
        self.assertEqual(passing["image"]["captured"], 5)
        self.assertEqual(passing["all"]["max_ms"], 1000.0)

        over = evaluate_b09(make_records([120, 250, 310, 480, 510, 620, 740, 810, 950, 1000.1]), 10, BUDGETS)["B09"]
        self.assertEqual(over["status"], "over")
        self.assertFalse(over["passed"])

        missed = evaluate_b09(make_records([120, None, 310, 480, 510, 620, 740, 810, 950, 400]), 10, BUDGETS)["B09"]
        self.assertEqual(missed["status"], "missed")
        self.assertEqual(missed["image"]["misses"], 1)
        self.assertFalse(missed["passed"])

        idle = evaluate_b09(make_records([200] * 10, hid=60.0), 10, BUDGETS)["B09"]
        self.assertEqual(idle["status"], "invalid_hid")
        self.assertFalse(idle["passed"])

        short = evaluate_b09(make_records([200] * 4, hid=0.2), 4, BUDGETS)["B09"]
        self.assertEqual(short["status"], "incomplete")
        self.assertFalse(short["passed"])

    def test_run_trials_alternates_text_and_image_and_checks_panels_closed(self):
        class FakeHelper:
            def __init__(self):
                self.commands = []
                self.stdin = self
                self.stderr = io.StringIO("")
                self.returncode = None
                self.responses = iter([
                    "READY\n",
                    "OK 1000.0\n",
                    "COPIED 1000.1 128\n",
                    "OK 1001.0\n",
                    "COPIED 1001.1 2048\n",
                    "OK\n",
                    "BYE\n",
                ])
                self.stdout = self

            def write(self, data):
                self.commands.append(data.strip())

            def flush(self):
                pass

            def readline(self):
                return next(self.responses, "")

            def poll(self):
                return self.returncode

            def communicate(self, timeout=None):
                self.returncode = 0
                return ("", "")

            def terminate(self):
                self.returncode = 0

        helper = FakeHelper()
        clock = iter([10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0])
        captures = iter([("item-0", 10.35), ("item-1", 10.42)])

        with patch.object(copy_latency.subprocess, "Popen", return_value=helper), \
             patch.object(copy_latency.time, "monotonic", side_effect=lambda: next(clock)), \
             patch.object(copy_latency.time, "sleep"), \
             patch.object(copy_latency, "installed_orbit_pid", return_value="1234"), \
             patch.object(copy_latency, "read_hid_idle_seconds", return_value=0.15), \
             patch.object(copy_latency, "wait_for_capture", side_effect=lambda **_kw: next(captures)):
            records = run_trials("1234", Path("/tmp/synth"), 2, 3.0, True, 176, Path("/tmp/helper"))

        self.assertEqual(helper.commands, [
            "NUDGE", "COPY_TEXT 128 0",
            "NUDGE", "COPY_IMAGE 48 1",
            "CHECK_CLOSED", "QUIT",
        ])
        self.assertEqual([r["kind"] for r in records], ["text", "image"])
        self.assertAlmostEqual(records[0]["latency_ms"], 350.0)
        self.assertAlmostEqual(records[1]["latency_ms"], 420.0)

    def test_image_side_stays_within_helper_bounds_across_max_trials(self):
        sides = [image_side_for_trial(idx) for idx in range(1, 500, 2)]
        self.assertEqual(sides[0], MIN_IMAGE_SIDE)
        self.assertTrue(all(MIN_IMAGE_SIDE <= side <= MAX_IMAGE_SIDE for side in sides))
        # Trial 211 previously computed 258 (> 256) and crashed the Swift helper.
        self.assertLessEqual(image_side_for_trial(211), MAX_IMAGE_SIDE)
        self.assertGreater(NUDGE_SETTLE_SECONDS, 0)

    def test_cli_guards_require_owner_run_and_disposable_store(self):
        with patch("sys.argv", ["copy-latency.sh", "--store-dir", "/tmp/synth"]), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as cm:
                copy_latency.main()
            self.assertEqual(cm.exception.code, 2)

        ordinary = str(Path.home() / "Library/Application Support/Orbit")
        with patch("sys.argv", ["copy-latency.sh", "--owner-run", "--store-dir", ordinary]), \
             redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit) as cm:
                copy_latency.main()
            self.assertEqual(cm.exception.code, 2)
            self.assertIn("disposable synthetic store", err.getvalue())


if __name__ == "__main__":
    unittest.main()
