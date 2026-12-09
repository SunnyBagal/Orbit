import io
import unittest
from pathlib import Path

from signpost_report import load_budgets, parse_export, render_report


FIXTURE = Path(__file__).with_name("fixtures") / "signpost-export.xml"


class SignpostReportTests(unittest.TestCase):
    def test_pairs_references_by_process_and_filters_subsystem_and_category(self):
        samples = parse_export(FIXTURE)
        self.assertEqual(samples["HotkeyPanelsVisible", ""].durations_ns, [30_000_000, 49_000_000, 50_000_000])
        self.assertEqual(samples["HotkeyPanelsVisible", ""].incomplete, 1)
        self.assertEqual(samples["HoverPanelsVisible", "untagged"].durations_ns, [75_000_000])
        self.assertEqual(samples["PastePosted", "posted"].durations_ns, [10_000_000, 30_000_000])

    def test_keeps_each_paste_outcome_even_when_an_interval_is_incomplete(self):
        samples = parse_export(FIXTURE)
        paste = {outcome: group for (name, outcome), group in samples.items() if name == "PastePosted"}
        self.assertEqual(
            {outcome: group.durations_ns for outcome, group in paste.items()},
            {
                "posted": [10_000_000, 30_000_000],
                "posted_after_capture_wait": [70_000_000],
                "capture_wait_timed_out": [200_000_000],
                "failed": [15_000_000],
                "copied_only_missing_accessibility": [20_000_000],
                "capture_wait_cancelled": [],
                "untagged": [30_000_000],
            },
        )
        self.assertEqual(paste["capture_wait_cancelled"].incomplete, 1)

    def test_hotkey_and_immediate_paste_budget_comparisons(self):
        samples = parse_export(FIXTURE)
        budgets = load_budgets()
        report = render_report(samples, budgets)
        self.assertIn("| HotkeyPanelsVisible | - | 3 | 49.000000 | 50.000000 | 50.000000 | 1 | B04 <= 50 ms (within) |", report)
        self.assertIn("| PastePosted | posted | 2 | 20.000000 | 30.000000 | 30.000000 | 0 | B08 <= 30 ms (within) |", report)
        self.assertIn("| PastePosted | posted_after_capture_wait | 1 | 70.000000 | 70.000000 | 70.000000 | 0 | - |", report)
        self.assertIn("| PastePosted | capture_wait_cancelled | 0 | - | - | - | 1 | - |", report)
        self.assertEqual(report.count("B08 <="), 1)

        posted = samples["PastePosted", "posted"]
        posted.durations_ns[:] = [30_000_001]
        self.assertIn("B08 <= 30 ms (over)", render_report(samples, budgets))

    def test_p95_nearest_rank_is_not_always_the_maximum(self):
        samples = parse_export(FIXTURE)
        samples["HotkeyPanelsVisible", ""].durations_ns[:] = [n * 1_000_000 for n in range(1, 21)]
        report = render_report(samples, load_budgets())
        self.assertIn("| 20 | 10.500000 | 19.000000 | 20.000000 |", report)

    def test_hover_and_search_compare_successes_and_keep_other_outcomes(self):
        samples = parse_export(FIXTURE)
        report = render_report(samples, load_budgets())
        self.assertIn("| HoverPanelsVisible | visible | 1 | 45.000000 | 45.000000 | 45.000000 | 0 | B05 <= 50 ms (within) |", report)
        self.assertIn("| HoverPanelsVisible | cancelled | 1 | 90.000000 | 90.000000 | 90.000000 | 0 | - |", report)
        self.assertIn("| HoverPanelsVisible | untagged | 1 | 75.000000 | 75.000000 | 75.000000 | 0 | - |", report)
        self.assertIn("| SearchResultsShown | shown | 1 | 55.000000 | 55.000000 | 55.000000 | 0 | B07 <= 50 ms (over) |", report)
        self.assertIn("| SearchResultsShown | superseded | 1 | 1.000000 | 1.000000 | 1.000000 | 0 | - |", report)
        self.assertIn("| SearchResultsShown | failed | 1 | 100.000000 | 100.000000 | 100.000000 | 0 | - |", report)
        self.assertEqual(report.count("B05 <="), 1)
        self.assertEqual(report.count("B07 <="), 1)

    def test_thumbnails_compares_complete_intervals_to_b06(self):
        samples = parse_export(FIXTURE)
        thumbnails = samples["VisibleThumbnails", ""]
        self.assertEqual(thumbnails.durations_ns, [80_000_000, 100_000_000])
        self.assertEqual(thumbnails.incomplete, 1)
        report = render_report(samples, load_budgets())
        self.assertIn(
            "| VisibleThumbnails | - | 2 | 90.000000 | 100.000000 | 100.000000 | 1 | B06 <= 100 ms (within) |",
            report,
        )
        thumbnails.durations_ns.append(100_000_001)
        self.assertIn("B06 <= 100 ms (over)", render_report(samples, load_budgets()))

    def test_distinguishes_empty_export_from_wrong_table(self):
        empty = io.StringIO('<trace-query-result><node><schema name="os-signpost"/></node></trace-query-result>')
        report = render_report(parse_export(empty), load_budgets())
        self.assertIn("B04 <= 50 ms (no samples)", report)
        self.assertIn("B05 <= 50 ms (no samples)", report)
        self.assertIn("B06 <= 100 ms (no samples)", report)
        self.assertIn("B07 <= 50 ms (no samples)", report)
        self.assertIn("B08 <= 30 ms (no samples)", report)

        wrong = io.StringIO('<trace-query-result><node><schema name="time-profile"/></node></trace-query-result>')
        with self.assertRaisesRegex(ValueError, "os-signpost"):
            parse_export(wrong)

    def test_strips_fmt_whitespace_and_reads_child_only_metadata(self):
        xml = io.StringIO("""
        <trace-query-result>
          <node>
            <schema name="os-signpost"/>
            <row>
              <event-time>1000000</event-time>
              <process id="1"><pid>42</pid></process>
              <event-type>Begin</event-type>
              <os-signpost-identifier>1</os-signpost-identifier>
              <signpost-name>PastePosted</signpost-name>
              <subsystem>com.sunnybagal.orbit</subsystem>
              <category>performance</category>
            </row>
            <row>
              <event-time>11000000</event-time>
              <process ref="1"/>
              <event-type>End</event-type>
              <os-signpost-identifier>1</os-signpost-identifier>
              <signpost-name>PastePosted</signpost-name>
              <subsystem>com.sunnybagal.orbit</subsystem>
              <category>performance</category>
              <os-log-metadata fmt=" outcome=posted "><string>outcome=posted</string></os-log-metadata>
            </row>
            <row>
              <event-time>20000000</event-time>
              <process ref="1"/>
              <event-type>Begin</event-type>
              <os-signpost-identifier>2</os-signpost-identifier>
              <signpost-name>HoverPanelsVisible</signpost-name>
              <subsystem>com.sunnybagal.orbit</subsystem>
              <category>performance</category>
            </row>
            <row>
              <event-time>35000000</event-time>
              <process ref="1"/>
              <event-type>End</event-type>
              <os-signpost-identifier>2</os-signpost-identifier>
              <signpost-name>HoverPanelsVisible</signpost-name>
              <subsystem>com.sunnybagal.orbit</subsystem>
              <category>performance</category>
              <os-log-metadata><string>outcome=visible</string></os-log-metadata>
            </row>
          </node>
        </trace-query-result>
        """)
        samples = parse_export(xml)
        self.assertEqual(samples["PastePosted", "posted"].durations_ns, [10_000_000])
        self.assertEqual(samples["HoverPanelsVisible", "visible"].durations_ns, [15_000_000])


if __name__ == "__main__":
    unittest.main()
