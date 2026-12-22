"""The latency report is a pass only when every budgeted interval has enough samples within budget."""

import contextlib
import io
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import signpost_report
from signpost_report import HOTKEY, HOVER, PASTE, SEARCH, THUMBNAILS, Samples, judge, load_budgets, load_minimums


FIXTURE = Path(__file__).with_name("fixtures") / "signpost-export.xml"
MS = 1_000_000
KEYS = {"B04": (HOTKEY, ""), "B05": (HOVER, "visible"), "B06": (THUMBNAILS, ""),
        "B07": (SEARCH, "shown"), "B08": (PASTE, "posted")}


def good():
    return {key: Samples([20 * MS] * 100) for key in KEYS.values()}


def failures(samples, sha="1a2b3c4", rows=100_000):
    verdicts = judge(samples, load_budgets(), *load_minimums(), sha, rows)
    return {label: "; ".join(reasons) for label, _, reasons in verdicts if reasons}


class SignpostGateTests(unittest.TestCase):
    def test_minimums_come_from_the_spec_and_the_frozen_budgets(self):
        spec = " ".join((signpost_report.BUDGET_PATH.parent.parent / "SPEC.md").read_text().split())
        self.assertIn("Latency from `os_signpost` intervals, ≥ 100 trials, p50 and p95", spec)
        minimums, rows = load_minimums()
        self.assertEqual(minimums, {label: 100 for label in KEYS})
        self.assertEqual(rows, {"B07": 100_000})

    def test_enough_fast_samples_of_every_interval_pass(self):
        self.assertEqual(failures(good()), {})

    def test_each_empty_short_or_slow_interval_fails_by_name(self):
        for label, key in KEYS.items():
            limit = load_budgets()[key][1]
            for durations, reason in (([], "empty: 0 of 100"), ([MS] * 99, "short: 99 of 100"),
                                      ([MS] * 94 + [limit * MS + 1] * 6, "over budget: p95")):
                samples = good()
                samples[key] = Samples(durations)
                with self.subTest(label=label, reason=reason):
                    found = failures(samples)
                    self.assertEqual(list(found), [label])
                    self.assertIn(reason, found[label])
            samples = good()
            del samples[key]
            self.assertEqual(list(failures(samples)), [label])
            samples[key] = Samples([limit * MS] * 100)
            self.assertEqual(failures(samples), {}, "exactly at the limit is within")

    def test_other_outcomes_never_count_as_samples(self):
        samples = good()
        samples[KEYS["B08"]] = Samples([MS] * 40)
        samples[PASTE, "failed"] = Samples([MS] * 100)
        self.assertEqual(failures(samples), {"B08": "short: 40 of 100 samples"})

    def test_unfinished_intervals_rank_as_slow(self):
        samples = good()
        samples[HOVER, "untagged"] = Samples([], 5)
        self.assertEqual(failures(samples), {})
        samples[HOVER, "untagged"] = Samples([], 6)
        self.assertIn("6 intervals never finished", failures(samples)["B05"])

    def test_search_needs_the_full_store_and_the_build_must_be_known(self):
        for rows in (None, 1_000, 99_999):
            self.assertEqual(list(failures(good(), rows=rows)), ["B07"])
        for sha in (None, "", "unknown", "HEAD"):
            self.assertEqual(list(failures(good(), sha=sha)), ["Build"])

    def run_main(self, *args):
        out = io.StringIO()
        with patch("sys.argv", ["signpost-report.sh", *map(str, args)]), contextlib.redirect_stdout(out), \
             contextlib.redirect_stderr(out):
            try:
                code = signpost_report.main()
            except SystemExit as exc:
                code = exc.code
        return code, out.getvalue()

    def test_command_fails_on_a_short_trace_and_records_build_counts_and_rows(self):
        # The fixture is within several budgets, but on two or three samples.
        code, text = self.run_main(FIXTURE, "--build-sha", "1a2b3c4", "--code-hash", "ab" * 20, "--store-rows", 100_000)
        self.assertEqual(code, 1)
        for line in ("Verdict: FAIL", "Installed build: 1a2b3c4", "Installed code hash: " + "ab" * 20, "Store rows: 100000",
                     "B04 HotkeyPanelsVisible, 3 samples: FAIL, short: 3 of 100 samples"):
            self.assertIn(line, text)
        with patch.object(signpost_report, "parse_export", return_value=good()):
            code, text = self.run_main(FIXTURE, "--build-sha", "1a2b3c4", "--store-rows", 100_000)
        self.assertEqual(code, 0)
        self.assertIn("Verdict: PASS", text)

    def test_table_only_says_it_is_no_verdict_and_flags_are_never_abbreviated(self):
        code, text = self.run_main(FIXTURE, "--table-only")
        self.assertEqual(code, 0)
        self.assertIn("No verdict", text)
        self.assertNotIn("PASS", text)
        self.assertEqual(self.run_main(FIXTURE, "--table")[0], 2)
        self.assertEqual(self.run_main()[0], 2)

    def test_store_rows_are_counted_read_only_in_the_store_orbit_has_open(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary).resolve()
            ordinary = home / "Library/Application Support/Orbit"
            seeded = home / "seeded/store"
            for store, rows in ((ordinary, 3), (seeded, 7)):
                store.mkdir(parents=True)
                with contextlib.closing(sqlite3.connect(store / "orbit.sqlite")) as db:
                    db.execute("CREATE TABLE item (id TEXT)")
                    db.executemany("INSERT INTO item VALUES (?)", [(str(n),) for n in range(rows)])
                    db.commit()
            app = "/Applications/Orbit.app/Contents/MacOS/Orbit"
            real = sqlite3.connect
            with patch.object(signpost_report.Path, "home", return_value=home), \
                 patch.object(signpost_report.subprocess, "run") as run, \
                 patch.object(signpost_report.sqlite3, "connect", side_effect=real) as connect, \
                 patch.object(signpost_report.orbit_work, "require_fixture") as fixture, \
                 patch.object(signpost_report.orbit_work, "checked_store", side_effect=Path):
                run.return_value = subprocess.CompletedProcess([], 0, app + "\n")
                self.assertEqual(signpost_report.running_store_rows("42"), 3)
                fixture.assert_not_called()
                run.return_value = subprocess.CompletedProcess(
                    [], 0, f"{app} -OrbitBenchHooks YES -OrbitStoreDirectory {seeded}\n")
                self.assertEqual(signpost_report.running_store_rows("42"), 7)
                fixture.assert_called_once_with("42")
            for call in connect.call_args_list:
                self.assertTrue(call.args[0].endswith("/orbit.sqlite?mode=ro"))
        self.assertEqual(signpost_report.ITEM_COUNT, "SELECT COUNT(*) FROM item")


if __name__ == "__main__":
    unittest.main()
