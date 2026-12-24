"""The latency report is a pass only when every budgeted interval has enough samples within budget,
on one recording of the app that the same owner session built."""

import contextlib
import io
import json
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import signpost_report
from signpost_report import HOTKEY, HOVER, PASTE, SEARCH, STATED, THUMBNAILS, Build, Samples, judge, load_budgets, load_minimums


FIXTURE = Path(__file__).with_name("fixtures") / "signpost-export.xml"
MS = 1_000_000
KEYS = {"B04": (HOTKEY, ""), "B05": (HOVER, "visible"), "B06": (THUMBNAILS, ""),
        "B07": (SEARCH, "shown"), "B08": (PASTE, "posted")}


def good():
    return {key: Samples([20 * MS] * 100) for key in KEYS.values()}


def failures(samples, sha="1a2b3c4", rows=100_000):
    verdicts = judge(samples, load_budgets(), *load_minimums(), Build(sha), rows)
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
        samples[PASTE, "cancelled"] = Samples([MS] * 100)
        self.assertEqual(failures(samples), {"B08": "short: 40 of 100 samples"})

    def test_failed_untagged_and_unknown_endings_are_slow_however_fast(self):
        for name, label in ((HOVER, "B05"), (SEARCH, "B07"), (PASTE, "B08")):
            for ending in ("failed", "untagged", "something_new"):
                with self.subTest(name=name, ending=ending):
                    samples = good()
                    samples[name, ending] = Samples([1] * 5)
                    self.assertEqual(failures(samples), {}, "5 of 105 leave a p95")
                    samples[name, ending] = Samples([1] * 6)
                    self.assertIn(f"6 {ending}", failures(samples)[label])
        for ending in ("capture_wait_timed_out", "capture_wait_failed", "failed_after_capture_wait",
                       "copied_only_missing_accessibility", "copied_only_missing_accessibility_after_capture_wait"):
            samples = good()
            samples[PASTE, ending] = Samples([1] * 6)
            self.assertIn(f"6 {ending}", failures(samples)["B08"], "the paste never happened")

    def test_overtaken_cancelled_and_waiting_intervals_are_slow_only_over_the_limit(self):
        cases = [(SEARCH, "B07", "superseded"), (SEARCH, "B07", "cancelled"), (HOVER, "B05", "cancelled"),
                 *((PASTE, "B08", ending) for ending in (
                     "cancelled", "capture_wait_cancelled", "posted_after_capture_wait", "copied_only",
                     "copied_only_after_capture_wait"))]
        for name, label, ending in cases:
            with self.subTest(name=name, ending=ending):
                limit = load_budgets()[KEYS[label]][1] * MS
                samples = good()
                samples[name, ending] = Samples([limit] * 200)
                self.assertEqual(failures(samples), {}, "at the limit is left out")
                samples[name, ending] = Samples([limit] * 200 + [limit + 1] * 6)
                self.assertIn(f"6 {ending}", failures(samples)[label])
                samples[name, ending] = Samples([], 6)
                self.assertIn("6 unfinished", failures(samples)[label])

    def test_unfinished_intervals_rank_as_slow(self):
        samples = good()
        samples[HOVER, "untagged"] = Samples([], 5)
        self.assertEqual(failures(samples), {})
        samples[HOVER, "untagged"] = Samples([], 6)
        self.assertIn("too many slow endings for a p95 (6 unfinished)", failures(samples)["B05"])

    def test_search_needs_the_full_store_and_the_build_must_be_known(self):
        for rows in (None, 1_000, 99_999):
            self.assertEqual(list(failures(good(), rows=rows)), ["B07"])
        for sha in (None, "", "unknown", "HEAD"):
            self.assertEqual(list(failures(good(), sha=sha)), ["Build"])

    def session(self, commit="1a2b3c4" + "0" * 33, code_hash="ab" * 20, name="owner-session-x"):
        """A made-up owner session folder: its build record, and the export it recorded."""
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        folder = Path(temporary.name) / name
        export = folder / "bench/results/raw/x/orbit-signposts.xml"
        export.parent.mkdir(parents=True)
        export.write_bytes(FIXTURE.read_bytes())
        record = folder / "build-record.json"
        record.write_text(json.dumps({"commit": commit, "code_hash": code_hash}))
        return export, record

    def test_only_the_sessions_own_build_record_gives_a_plain_pass(self):
        def run(export, *args):
            with patch.object(signpost_report, "collect", return_value=good()), \
                 patch.object(signpost_report, "trace_problems", return_value=[]):
                return self.run_main(export, "--store-rows", 100_000, *args)
        export, record = self.session()
        code, text = run(export, "--build-record", record, "--code-hash", "ab" * 20)
        self.assertEqual(code, 0, text)
        self.assertIn("Verdict: PASS\n", text)
        self.assertNotIn(STATED, text)

        self.assertEqual(STATED, "build stated by the owner, not proven")
        for args in (("--build-sha", "1a2b3c4", "--code-hash", "ab" * 20), ("--build-sha", "1a2b3c4"), ("--build-sha", "deadbee")):
            code, text = run(export, *args)
            self.assertEqual(code, 3, text)
            self.assertIn(f"Verdict: NOT PROVEN, {STATED}", text)
            self.assertNotIn("PASS", text)

        with self.subTest("another app is installed, or its hash is unknown"):
            self.assertEqual(run(export, "--build-record", record, "--code-hash", "cd" * 20)[0], 2)
            self.assertEqual(run(export, "--build-record", record)[0], 2)
        with self.subTest("another session's trace, or a record from elsewhere"):
            self.assertEqual(run(self.session()[0], "--build-record", record, "--code-hash", "ab" * 20)[0], 2)
            self.assertEqual(run(FIXTURE, "--build-record", record, "--code-hash", "ab" * 20)[0], 2)
            elsewhere, own = self.session(name="notes")
            self.assertEqual(run(elsewhere, "--build-record", own, "--code-hash", "ab" * 20)[0], 2)
        with self.subTest("no full commit"):
            short, own = self.session(commit="1a2b3c4")
            self.assertEqual(run(short, "--build-record", own, "--code-hash", "ab" * 20)[0], 2)
        with self.subTest("a record and a stated build together"):
            self.assertEqual(run(export, "--build-record", record, "--code-hash", "ab" * 20, "--build-sha", "1a2b3c4")[0], 2)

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
        for line in ("Verdict: FAIL", f"Installed build: 1a2b3c4 ({STATED})", "Installed code hash: " + "ab" * 20, "Store rows: 100000",
                     "B04 HotkeyPanelsVisible, 3 samples: FAIL, short: 3 of 100 samples"):
            self.assertIn(line, text)
        self.assertIn("Trace export: FAIL, it mixes 2 processes", text)

    def test_verdict_prints_how_many_of_each_ending_counted(self):
        samples = good()
        samples[SEARCH, "superseded"] = Samples([MS] * 7 + [900 * MS] * 2)
        samples[SEARCH, "failed"] = Samples([MS], 3)
        with patch.object(signpost_report, "collect", return_value=samples):
            text = self.run_main(FIXTURE, "--build-sha", "1a2b3c4", "--store-rows", 100_000)[1]
        self.assertIn("B07 (limit 50 ms): 1 failed, 2 superseded, 3 unfinished / 7 superseded", text)
        self.assertIn("B04 (limit 50 ms): none / none", text)

    def test_typed_rows_are_called_typed_and_counted_ones_are_counted_by_the_script_itself(self):
        def run(*args):
            with patch.object(signpost_report, "collect", return_value=good()), \
                 patch.object(signpost_report, "trace_problems", return_value=[]), \
                 patch.object(signpost_report, "running_store_rows", return_value=100_001) as count:
                code, text = self.run_main(FIXTURE, "--build-sha", "1a2b3c4", *args)
            return code, text, count.call_args_list
        code, text, counted = run("--store-rows", 100_000)
        self.assertEqual((code, counted), (3, []))
        self.assertIn("Store rows: 100000 (typed by hand, not counted)\n", text)
        code, text, counted = run("--count-rows-of", 42)
        self.assertEqual((code, [call.args for call in counted]), (3, [("42",)]))
        self.assertIn("Store rows: 100001 (counted in the store of the running Orbit)\n", text)
        self.assertIn("Store rows: unknown\n", run()[1])
        self.assertEqual(run("--store-rows", 100_000, "--count-rows-of", 42)[0], 2)

    def test_table_only_says_it_is_no_verdict_and_flags_are_never_abbreviated(self):
        code, text = self.run_main(FIXTURE, "--table-only")
        self.assertEqual(code, 1)
        self.assertIn("Don't use it: it mixes 2 processes", text)
        with patch.object(signpost_report, "trace_problems", return_value=[]):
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
                opened = connect.call_count
                run.return_value = subprocess.CompletedProcess(
                    [], 0, f"{home}/Projects/orbit-work/test-copy/Orbit Test Copy.app/Contents/MacOS/Orbit\n")
                with self.assertRaisesRegex(ValueError, "test copy"):
                    signpost_report.running_store_rows("42")
                self.assertEqual(connect.call_count, opened, "the ordinary store is not opened for it")
            for call in connect.call_args_list:
                self.assertTrue(call.args[0].endswith("/orbit.sqlite?mode=ro"))
        self.assertEqual(signpost_report.ITEM_COUNT, "SELECT COUNT(*) FROM item")


if __name__ == "__main__":
    unittest.main()
