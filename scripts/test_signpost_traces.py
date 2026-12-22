"""Whole made-up traces through the report's command line. Ten of them once gave a PASS they shouldn't have."""

import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import signpost_report
from signpost_report import HOTKEY, HOVER, PASTE, SEARCH, THUMBNAILS


GOOD = [(HOTKEY, ""), (HOVER, "visible"), (THUMBNAILS, ""), (SEARCH, "shown"), (PASTE, "posted")]
CODE_HASH = "ab" * 20


class Trace:
    def __init__(self, count=100, skip=None, pids=(1,)):
        self.rows, self.time, self.identifier = [], 0, 0
        for pid in pids:
            for name, outcome in GOOD:
                if name != skip:
                    self.add(name, outcome, 20, count, pid=pid)

    def event(self, time, phase, name, outcome, pid):
        self.rows.append(
            f"<row><event-time>{time}</event-time><process><pid>{pid}</pid></process><event-type>{phase}</event-type>"
            f"<os-signpost-identifier>{self.identifier}</os-signpost-identifier><signpost-name>{name}</signpost-name>"
            "<subsystem>com.sunnybagal.orbit</subsystem><category>performance</category>"
            + (f'<os-log-metadata fmt="outcome={outcome}"/>' if outcome else "") + "</row>")

    def add(self, name, outcome, milliseconds, count, pid=1, begin=True, end=True):
        for _ in range(count):
            self.identifier += 1
            if begin:
                self.event(self.time, "Begin", name, "", pid)
            if end:
                self.event(self.time + milliseconds * 1_000_000, "End", name, outcome, pid)
            self.time += 10**10
        return self

    @property
    def table(self):
        return '<node><schema name="os-signpost"/>' + "".join(self.rows) + "</node>"


class SignpostTraceTests(unittest.TestCase):
    def report(self, tables, *build, rows=100_000):
        """The exit code and output for an export recorded in a made-up owner session that built the app."""
        with tempfile.TemporaryDirectory() as temporary:
            session = Path(temporary) / "owner-session-x"
            session.mkdir()
            export, record = session / "trace.xml", session / "build-record.json"
            export.write_text(f"<trace-query-result>{tables}</trace-query-result>")
            record.write_text(json.dumps({"commit": "1a" * 20, "code_hash": CODE_HASH}))
            build = build or ("--build-record", str(record), "--code-hash", CODE_HASH)
            out = io.StringIO()
            with patch("sys.argv", ["signpost-report.sh", str(export), *build, *(["--store-rows", str(rows)] if rows else [])]), \
                 contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                try:
                    code = signpost_report.main()
                except SystemExit as exc:
                    code = exc.code
            return code, out.getvalue()

    def assert_fails(self, trace, reason):
        code, text = self.report(trace if isinstance(trace, str) else trace.table)
        self.assertEqual(code, 1, text)
        self.assertIn("Verdict: FAIL", text)
        self.assertIn(reason, text)

    def test_a_hundred_good_samples_of_each_pass(self):
        code, text = self.report(Trace().table)
        self.assertEqual(code, 0, text)
        self.assertIn("Verdict: PASS", text)

    # The ten traces of T276.

    def test_a_stated_build_is_not_a_pass(self):
        for build in (("--build-sha", "1a2b3c4"), ("--build-sha", "deadbee")):
            code, text = self.report(Trace().table, *build)
            self.assertEqual(code, 3, text)
            self.assertNotIn("PASS", text)
            self.assertIn("build stated by the owner, not proven", text)

    def test_a_table_exported_twice_is_not_a_hundred_samples(self):
        self.assert_fails(Trace(count=50).table * 2, "500 events are in the export more than once")
        self.assert_fails(Trace().table * 2, "more than once")

    def test_two_processes_are_not_one_run(self):
        self.assert_fails(Trace(count=50, pids=(1, 2)), "it mixes 2 processes")

    def test_slow_or_failed_endings_beside_good_samples_fail(self):
        for name, outcome, label, reason in (
            (PASTE, "posted_after_capture_wait", "B08", "100 posted_after_capture_wait"), (PASTE, "failed", "B08", "100 failed"),
            (SEARCH, "superseded", "B07", "100 superseded"), (SEARCH, "failed", "B07", "100 failed"),
            (HOVER, "", "B05", "100 untagged"), (HOVER, "cancelled", "B05", "100 cancelled"),
        ):
            with self.subTest(name=name, outcome=outcome):
                self.assert_fails(Trace().add(name, outcome, 900, 100),
                                  f"- {label} {name}, 100 samples: FAIL, over budget: too many slow endings for a p95 ({reason})")

    # What was already refused stays refused.

    def test_missing_short_slow_and_broken_intervals_fail(self):
        for name, outcome in GOOD:
            with self.subTest(name=name):
                self.assert_fails(Trace(skip=name), "empty: 0 of 100")
                self.assert_fails(Trace(skip=name).add(name, outcome, 20, 99), "short: 99 of 100")
                self.assert_fails(Trace(skip=name).add(name, outcome, 20, 94).add(name, outcome, 500, 6), "over budget: p95")
                self.assert_fails(Trace().add(name, outcome, 20, 6, end=False), "6 unfinished")
                self.assert_fails(Trace().add(name, outcome, 20, 6, begin=False), "6 unfinished")

    def test_no_table_empty_table_and_small_store_fail(self):
        self.assertEqual(self.report("")[0], 2)
        self.assert_fails('<node><schema name="os-signpost"/></node>', "empty: 0 of 100")
        for rows in (None, 99_999, -1):
            self.assertEqual(self.report(Trace().table, rows=rows)[0], 1)

    def test_fast_overtaken_searches_are_left_out_and_counted(self):
        code, text = self.report(Trace().add(SEARCH, "superseded", 5, 300).table)
        self.assertEqual(code, 0, text)
        self.assertIn("B07 (limit 50 ms): none / 300 superseded", text)


if __name__ == "__main__":
    unittest.main()
