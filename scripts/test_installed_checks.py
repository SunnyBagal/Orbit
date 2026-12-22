"""B02, B11 and B12 fail unless what they measured is a pass."""

import json
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

import churn_leaks
import cpu_wakeups
from churn_leaks import MIB, exit_status, summarize


HERE = Path(__file__).resolve().parent
BUDGETS = json.loads((HERE.parent / "bench/budgets.json").read_text())["budgets"]
APP = "/Applications/Orbit.app/Contents/MacOS/Orbit"


class ChurnStatusTests(unittest.TestCase):
    def test_only_two_results_within_budget_exit_zero(self):
        cases = {
            0: [(33, (0, 0), 28)],
            1: [(34, (0, 0), 30), (33, (0, 0), 27), (30, (0, 0), None), (30, (1, 64), 28)],
        }
        for code, runs in cases.items():
            for footprint, leaks, b1 in runs:
                with self.subTest(footprint=footprint, leaks=leaks, b1=b1):
                    self.assertEqual(exit_status(summarize(footprint * MIB, leaks, BUDGETS, b1)), code)
        self.assertIn("sys.exit(main())", (HERE / "churn_leaks.py").read_text())
        self.assertIn("return exit_status(report)", (HERE / "churn_leaks.py").read_text())

    def test_the_workload_keeps_hotkey_hover_and_scroll_and_finds_panels_on_their_own_level(self):
        source = (HERE / "churn-leaks.swift").read_text()
        for text in ("for hoverOpen in [false, true]", "scroll(panels.images.center", "scroll(panels.text.center",
                     "panelLayer = statusLayer + 1", "statusLayer: panelLayer)",
                     "layer == statusLayer || layer == panelLayer"):
            self.assertIn(text, source)
        self.assertIn("layer == statusLayer || layer == panelLayer", (HERE / "cpu-wakeups.swift").read_text())
        panels = (HERE.parent / "App/Sources/Panels.swift").read_text()
        self.assertIn("contentLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)", panels)


class OrdinaryLaunchTests(unittest.TestCase):
    def test_b11_refuses_a_benchmark_launch(self):
        with patch.object(cpu_wakeups.burst_footprint, "installed_orbit_pid", return_value="42"), \
             patch.object(cpu_wakeups.subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 0, APP + "\n")
            self.assertEqual(cpu_wakeups.installed_orbit_pid(), "42")
            for flags in (" -OrbitBenchHooks YES", " -OrbitBenchOffscreen YES", " -OrbitStoreDirectory /x"):
                run.return_value = subprocess.CompletedProcess([], 0, APP + flags + "\n")
                with self.subTest(flags=flags), self.assertRaisesRegex(ValueError, "ordinary launch"):
                    cpu_wakeups.installed_orbit_pid()


if __name__ == "__main__":
    unittest.main()
