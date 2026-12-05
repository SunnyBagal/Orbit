import io
import json
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

import churn_leaks
from churn_leaks import MIB, parse_footprint, parse_leaks, summarize


ROOT = Path(__file__).resolve().parent.parent
FIXTURE = json.loads(Path(__file__).with_name("fixtures").joinpath("churn-leaks.json").read_text())
BUDGETS = json.loads((ROOT / "bench/budgets.json").read_text())["budgets"]


class ChurnLeaksTests(unittest.TestCase):
    def test_footprint_is_current_bytes_and_missing_or_ambiguous_data_fails(self):
        output = "\n".join(FIXTURE["footprint"])
        self.assertEqual(parse_footprint(output), 33 * MIB)
        for invalid in [FIXTURE["footprint"][1], output + "\n    phys_footprint: 1 B"]:
            with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "phys_footprint"):
                parse_footprint(invalid)

    def test_leaks_reads_only_the_target_process_summary(self):
        self.assertEqual(parse_leaks(FIXTURE["no_leaks"], "1234", 0), (0, 0))
        self.assertEqual(parse_leaks(FIXTURE["with_leaks"], "1234", 1), (2, 1024))
        for output, status in [
            (FIXTURE["with_leaks"], 0),
            (FIXTURE["no_leaks"], 1),
            (FIXTURE["no_leaks"], 2),
            (FIXTURE["no_leaks"].replace("1234", "1235"), 0),
            ("unrecognized response", 0),
            (FIXTURE["no_leaks"] + "\n" + FIXTURE["no_leaks"], 0),
        ]:
            with self.subTest(status=status), self.assertRaisesRegex(ValueError, "leaks"):
                parse_leaks(output, "1234", status)

    def test_b02_checks_the_absolute_and_b1_relative_limits_independently(self):
        passing = summarize(33 * MIB, (0, 0), BUDGETS, 28)["B02"]
        self.assertEqual(passing["status"], "within")
        self.assertTrue(passing["absolute_within_limit"])
        self.assertTrue(passing["b1_relative_within_limit"])
        self.assertEqual(passing["above_b1_mib"], 5)

        delta_over = summarize(33 * MIB, (0, 0), BUDGETS, 27)["B02"]
        self.assertEqual(delta_over["status"], "over")
        self.assertTrue(delta_over["absolute_within_limit"])
        self.assertFalse(delta_over["b1_relative_within_limit"])

        absolute_over = summarize(33 * MIB + 1, (0, 0), BUDGETS, 29)["B02"]
        self.assertEqual(absolute_over["status"], "over")
        self.assertFalse(absolute_over["absolute_within_limit"])
        self.assertTrue(absolute_over["b1_relative_within_limit"])

    def test_missing_b1_and_nonzero_process_leaks_remain_unresolved(self):
        report = summarize(30 * MIB, (2, 1024), BUDGETS, None)
        self.assertEqual(report["B02"]["status"], "b1_median_missing")
        self.assertIsNone(report["B02"]["b1_relative_within_limit"])
        self.assertEqual(report["B12"], {
            "leak_count": 2, "total_leaked_bytes": 1024, "max_app_code_leaks": 0,
            "status": "needs_attribution",
        })
        self.assertEqual(summarize(30 * MIB, (0, 0), BUDGETS, 28)["B12"]["status"], "within")

    def test_owner_entry_point_settles_before_sampling_and_reports_shape_only(self):
        steps = []

        def tools(command, **_options):
            steps.append(command[0])
            if command[0] == "/usr/bin/footprint":
                self.assertEqual(command[1:], ["-p", "1234", "--format", "bytes", "--noCategories"])
                return subprocess.CompletedProcess(command, 0, "\n".join(FIXTURE["footprint"]))
            self.assertEqual(command, ["/usr/bin/leaks", "--quiet", "--noContent", "--nostacks", "1234"])
            return subprocess.CompletedProcess(command, 1, FIXTURE["with_leaks"] + "\nignored diagnostic")

        output = io.StringIO()
        with patch("sys.argv", ["churn-leaks.sh", "--owner-run", "--b1-median-mib", "28"]), \
             patch.object(churn_leaks, "installed_orbit_pid", return_value="1234"), \
             patch.object(churn_leaks, "run_workload", side_effect=lambda pid: steps.append(("churn", pid))), \
             patch.object(churn_leaks.time, "sleep", side_effect=lambda seconds: steps.append(seconds)), \
             patch.object(churn_leaks.subprocess, "run", side_effect=tools), \
             redirect_stdout(output), redirect_stderr(io.StringIO()):
            churn_leaks.main()

        self.assertEqual(steps, [("churn", "1234"), 90, "/usr/bin/footprint", "/usr/bin/leaks"])
        report = json.loads(output.getvalue())
        self.assertEqual(report["workload"], {"hotkey_cycles": 25, "hover_cycles": 25, "scrolls_per_panel": 50})
        self.assertEqual(report["B12"]["total_leaked_bytes"], 1024)
        self.assertNotIn("ignored diagnostic", output.getvalue())


if __name__ == "__main__":
    unittest.main()
