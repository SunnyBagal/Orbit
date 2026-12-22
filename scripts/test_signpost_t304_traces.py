"""T304's made-up traces through the report's command line. Trace 08 once gave a PASS it shouldn't have."""

import unittest

from signpost_report import HOTKEY, HOVER, PASTE, SEARCH
from test_signpost_traces import Trace


class T304Traces(unittest.TestCase):
    # Its report() builds the made-up owner session and runs the report.
    from test_signpost_traces import SignpostTraceTests as _Traces
    report, assert_fails = _Traces.report, _Traces.assert_fails
    del _Traces

    def test_01_control(self):
        self.assertEqual(self.report(Trace().table)[0], 0)

    def test_08_pastes_that_only_copied_because_accessibility_was_missing(self):
        for ending in ("copied_only_missing_accessibility", "copied_only_missing_accessibility_after_capture_wait"):
            self.assert_fails(Trace().add(PASTE, ending, 5, 900), f"900 {ending}")

    def test_10_searches_that_failed_fast(self):
        self.assert_fails(Trace().add(SEARCH, "failed", 1, 6), "6 failed")

    def test_11_mixed_bad_endings(self):
        trace = Trace().add(PASTE, "failed", 1, 2).add(PASTE, "", 1, 2, end=False).add(PASTE, "posted", 400, 2)
        self.assert_fails(trace, "over budget")

    def test_12_another_process_adds_one_fast_hover(self):
        self.assert_fails(Trace().add(HOVER, "visible", 5, 1, pid=2), "it mixes 2 processes")

    def test_16_17_an_outcome_the_report_does_not_know(self):
        self.assert_fails(Trace(skip=PASTE).add(PASTE, "posted maybe", 5, 100), "empty: 0 of 100 samples")
        self.assert_fails(Trace(skip=HOVER).add(HOVER, "Visible", 5, 100), "empty: 0 of 100 samples")

    def test_19_hotkey_opens_that_hang(self):
        self.assert_fails(Trace(count=95).add(HOTKEY, "", 5, 5, end=False), "short: 95 of 100 samples")

    def test_20_slow_capture_waits(self):
        self.assert_fails(Trace().add(PASTE, "posted_after_capture_wait", 200, 6), "6 posted_after_capture_wait")


if __name__ == "__main__":
    unittest.main()
