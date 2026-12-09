import io
import json
import subprocess
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

import cpu_wakeups
from cpu_wakeups import (
    build_phase_sample,
    evaluate_b11,
    parse_hid_idle_seconds,
    parse_power_source,
    parse_ps_cpu_seconds,
    parse_top_idlew,
)


ROOT = Path(__file__).resolve().parent.parent
FIXTURE = json.loads(Path(__file__).with_name("fixtures").joinpath("cpu-wakeups.json").read_text())
BUDGETS = json.loads((ROOT / "bench/budgets.json").read_text())["budgets"]


def sample(
    elapsed=600.0,
    cpu_delta=1.0,
    idlew_delta=200,
    hid_start=0.2,
    hid_end=0.2,
    hid_min=0.2,
    hid_max=0.2,
    hid_samples=42,
    hid_reset=False,
):
    return build_phase_sample(
        elapsed_seconds=elapsed,
        cpu_start=10.0,
        cpu_end=10.0 + cpu_delta,
        idlew_start=100,
        idlew_end=100 + idlew_delta,
        hid_start=hid_start,
        hid_end=hid_end,
        hid_min=hid_min,
        hid_max=hid_max,
        hid_samples=hid_samples,
        hid_reset_detected=hid_reset,
    )


class CPUWakeupsTests(unittest.TestCase):
    def test_ps_cpu_parser_handles_all_macos_time_formats_and_rejects_bad_input(self):
        self.assertAlmostEqual(parse_ps_cpu_seconds("  0:00.01\n"), 0.01)
        self.assertAlmostEqual(parse_ps_cpu_seconds("12:34.56"), 754.56)
        self.assertAlmostEqual(parse_ps_cpu_seconds("1:02:03.45"), 3723.45)
        self.assertAlmostEqual(parse_ps_cpu_seconds("2-03:04:05"), 2 * 86400 + 3 * 3600 + 245)
        self.assertAlmostEqual(parse_ps_cpu_seconds("125:00.50"), 7500.5)
        for bad in ["", "  \n", "0:01\n0:02", "not-a-time", "0:60.00", "1:60:00", "1-24:00:00", "-1:00"]:
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                parse_ps_cpu_seconds(bad)

    def test_top_idlew_parser_requires_single_matching_pid_row(self):
        self.assertEqual(parse_top_idlew("\n".join(FIXTURE["top_idlew_start"]), "1234"), 120)
        self.assertEqual(parse_top_idlew("\n".join(FIXTURE["top_idlew_moving_end"]), 1234), 1320)
        for bad in [
            "no header here",
            "\n".join(FIXTURE["top_idlew_start"]).replace("1234", "9999"),
            "\n".join(FIXTURE["top_idlew_start"]) + "\n1234   200",
            "PID IDLEW\n1234 12K",
            "PID IDLEW\n",
        ]:
            with self.subTest(bad=bad), self.assertRaisesRegex(ValueError, "top"):
                parse_top_idlew(bad, "1234")

    def test_hid_idle_and_power_source_parsers(self):
        self.assertAlmostEqual(parse_hid_idle_seconds("\n".join(FIXTURE["ioreg_active"])), 0.25)
        self.assertAlmostEqual(parse_hid_idle_seconds("\n".join(FIXTURE["ioreg_idle_start"])), 63.0)
        with self.assertRaisesRegex(ValueError, "HIDIdleTime"):
            parse_hid_idle_seconds("no hid field")
        with self.assertRaisesRegex(ValueError, "conflicting"):
            parse_hid_idle_seconds('"HIDIdleTime" = 1000\n"HIDIdleTime" = 2000')

        self.assertEqual(parse_power_source("\n".join(FIXTURE["pmset_ac"])), "AC Power")
        self.assertEqual(parse_power_source("\n".join(FIXTURE["pmset_battery"])), "Battery Power")
        self.assertEqual(parse_power_source("unexpected"), "unknown")

    def test_phase_sample_rejects_regressing_counters_or_nonpositive_duration(self):
        with self.assertRaisesRegex(ValueError, "CPU time"):
            build_phase_sample(600.0, 5.0, 4.9, 10, 20, 0.1, 0.2, 0.1, 0.2, 2, False)
        with self.assertRaisesRegex(ValueError, "wakeup"):
            build_phase_sample(600.0, 5.0, 5.1, 20, 19, 0.1, 0.2, 0.1, 0.2, 2, False)
        with self.assertRaisesRegex(ValueError, "duration"):
            build_phase_sample(0.0, 5.0, 5.1, 10, 20, 0.1, 0.2, 0.1, 0.2, 2, False)

    def test_b11_evaluation_checks_all_four_frozen_limits_and_preconditions(self):
        # Exact passing boundary across all four limits on AC for 10 min.
        moving_ok = sample(elapsed=600.0, cpu_delta=6.0, idlew_delta=1500, hid_start=0.2, hid_end=0.5, hid_max=1.0)
        still_ok = sample(elapsed=600.0, cpu_delta=1.8, idlew_delta=360, hid_start=62.0, hid_end=662.0, hid_min=62.0, hid_max=662.0)
        passing = evaluate_b11(moving_ok, still_ok, BUDGETS, "AC Power")["B11"]
        self.assertEqual(passing["status"], "within")
        self.assertTrue(passing["passed"])
        self.assertAlmostEqual(passing["pointer_moving"]["cpu_percent"], 1.0)
        self.assertAlmostEqual(passing["pointer_moving"]["wakeups_per_sec"], 2.5)
        self.assertAlmostEqual(passing["pointer_still"]["cpu_percent"], 0.3)
        self.assertAlmostEqual(passing["pointer_still"]["wakeups_per_sec"], 0.6)

        # Exceeding any single metric flips status to "over".
        over_cases = [
            ("moving cpu", sample(elapsed=600.0, cpu_delta=6.01, idlew_delta=100, hid_max=1.0), still_ok),
            ("active wakeups", sample(elapsed=600.0, cpu_delta=1.0, idlew_delta=1501, hid_max=1.0), still_ok),
            ("still cpu", moving_ok, sample(elapsed=600.0, cpu_delta=1.81, idlew_delta=100, hid_start=62.0, hid_min=62.0)),
            ("idle wakeups", moving_ok, sample(elapsed=600.0, cpu_delta=0.5, idlew_delta=361, hid_start=62.0, hid_min=62.0)),
        ]
        for label, mov, st in over_cases:
            with self.subTest(label=label):
                verdict = evaluate_b11(mov, st, BUDGETS, "AC Power")["B11"]
                self.assertEqual(verdict["status"], "over")
                self.assertFalse(verdict["passed"])

    def test_b11_evaluation_marks_invalid_hid_and_incomplete_runs_fail_closed(self):
        moving_ok = sample(elapsed=600.0, cpu_delta=1.0, idlew_delta=600, hid_max=1.0)
        still_ok = sample(elapsed=600.0, cpu_delta=0.5, idlew_delta=120, hid_start=63.0, hid_min=63.0)

        # Active window drifted into HID idle >= 60 s.
        moving_idle = sample(elapsed=600.0, cpu_delta=1.0, idlew_delta=600, hid_max=61.0)
        self.assertEqual(evaluate_b11(moving_idle, still_ok, BUDGETS, "AC Power")["B11"]["status"], "invalid_hid")

        # Still window saw user input reset HID idle.
        still_reset = sample(elapsed=600.0, cpu_delta=0.5, idlew_delta=120, hid_start=63.0, hid_min=63.0, hid_reset=True)
        self.assertEqual(evaluate_b11(moving_ok, still_reset, BUDGETS, "AC Power")["B11"]["status"], "invalid_hid")

        # Shortened duration, single phase, or battery power are recorded as "incomplete" (never "within").
        short_moving = sample(elapsed=30.0, cpu_delta=0.05, idlew_delta=30, hid_max=1.0)
        self.assertEqual(evaluate_b11(short_moving, still_ok, BUDGETS, "AC Power")["B11"]["status"], "incomplete")
        self.assertEqual(evaluate_b11(moving_ok, None, BUDGETS, "AC Power")["B11"]["status"], "incomplete")
        self.assertEqual(evaluate_b11(moving_ok, still_ok, BUDGETS, "Battery Power")["B11"]["status"], "incomplete")

    def test_cli_requires_owner_run_and_ac_power_by_default(self):
        with patch("sys.argv", ["cpu-wakeups.sh"]), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as cm:
                cpu_wakeups.main()
            self.assertEqual(cm.exception.code, 2)

        with patch("sys.argv", ["cpu-wakeups.sh", "--owner-run"]), \
             patch.object(cpu_wakeups, "read_power_source", return_value="Battery Power"), \
             redirect_stderr(io.StringIO()) as err:
            with self.assertRaises(SystemExit) as cm:
                cpu_wakeups.main()
            self.assertEqual(cm.exception.code, 2)
            self.assertIn("AC power", err.getvalue())

    def test_end_to_end_both_phases_runs_cleanly_with_mocked_tools(self):
        moving_sample = sample(elapsed=600.0, cpu_delta=2.4, idlew_delta=1200, hid_start=0.2, hid_end=0.3, hid_max=0.4)
        still_sample = sample(elapsed=600.0, cpu_delta=0.6, idlew_delta=300, hid_start=63.0, hid_end=663.0, hid_min=63.0, hid_max=663.0)
        steps = []

        def fake_moving(pid, seconds, hz, helper):
            steps.append(("moving", pid, seconds, hz))
            return moving_sample

        def fake_still(pid, seconds, timeout):
            steps.append(("still", pid, seconds, timeout))
            return still_sample

        out = io.StringIO()
        with patch("sys.argv", ["cpu-wakeups.sh", "--owner-run"]), \
             patch.object(cpu_wakeups, "read_power_source", return_value="AC Power"), \
             patch.object(cpu_wakeups, "installed_orbit_pid", return_value="1234"), \
             patch.object(cpu_wakeups, "build_pointer_helper", return_value=Path("/tmp/fake-helper")), \
             patch.object(cpu_wakeups, "measure_moving_phase", side_effect=fake_moving), \
             patch.object(cpu_wakeups, "measure_still_phase", side_effect=fake_still), \
             patch.object(cpu_wakeups, "collect_environment", return_value={"machine": "Mac", "macos": "27.2", "power_source": "AC Power", "battery_allowed": False}), \
             redirect_stdout(out), redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as cm:
                cpu_wakeups.main()
            self.assertEqual(cm.exception.code, 0)

        self.assertEqual(steps, [("moving", "1234", 600.0, 20.0), ("still", "1234", 600.0, 120.0)])
        report = json.loads(out.getvalue())
        self.assertTrue(report["B11"]["passed"])
        self.assertEqual(report["B11"]["status"], "within")
        self.assertAlmostEqual(report["B11"]["pointer_moving"]["cpu_percent"], 0.4)
        self.assertAlmostEqual(report["B11"]["pointer_moving"]["wakeups_per_sec"], 2.0)
        self.assertAlmostEqual(report["B11"]["pointer_still"]["cpu_percent"], 0.1)
        self.assertAlmostEqual(report["B11"]["pointer_still"]["wakeups_per_sec"], 0.5)

    def test_measure_moving_phase_ready_handshake_and_sigterm_cleanup(self):
        class FakeProc:
            def __init__(self):
                self.stdout = io.StringIO("READY\n")
                self.stderr = io.StringIO("")
                self.returncode = None
                self.signals = []

            def poll(self):
                return self.returncode

            def send_signal(self, sig):
                self.signals.append(sig)
                self.returncode = 0

            def communicate(self, timeout=None):
                if self.returncode is None:
                    self.returncode = 0
                return ("", "")

        proc = FakeProc()
        # monotonic calls: wait_for_ready (deadline + loop check), t0, loop check 1 (rem 5s), loop check 2 (rem 0s), t1
        clock = iter([100.0, 100.0, 100.0, 105.0, 110.0, 110.0])
        cpus = iter([1.0, 1.05])
        idlews = iter([100, 115])
        # Intermediate sample (0.05) is lower than both start (0.2) and end (0.3).
        hids = iter([0.2, 0.05, 0.3])

        with patch.object(cpu_wakeups.subprocess, "Popen", return_value=proc), \
             patch.object(cpu_wakeups.time, "monotonic", side_effect=lambda: next(clock)), \
             patch.object(cpu_wakeups.time, "sleep"), \
             patch.object(cpu_wakeups, "installed_orbit_pid", return_value="1234"), \
             patch.object(cpu_wakeups, "read_cpu_seconds", side_effect=lambda _pid: next(cpus)), \
             patch.object(cpu_wakeups, "read_idle_wakeups", side_effect=lambda _pid: next(idlews)), \
             patch.object(cpu_wakeups, "read_hid_idle_seconds", side_effect=lambda: next(hids)):
            result = cpu_wakeups.measure_moving_phase("1234", 10.0, 20.0, Path("/tmp/helper"))

        self.assertEqual(proc.signals, [cpu_wakeups.signal.SIGTERM])
        self.assertAlmostEqual(result["elapsed_seconds"], 10.0)
        self.assertAlmostEqual(result["cpu_percent"], 0.5)
        self.assertAlmostEqual(result["wakeups_per_sec"], 1.5)
        self.assertAlmostEqual(result["hid_idle_min_seconds"], 0.05)
        self.assertAlmostEqual(result["hid_idle_max_seconds"], 0.3)

    def test_measure_still_phase_waits_for_hid_idle_and_flags_midwindow_reset(self):
        # monotonic calls: wait_for_idle_threshold (deadline, remaining), t0, loop check 1 (rem 5s), loop check 2 (rem 0s), t1
        clock = iter([0.0, 10.0, 200.0, 205.0, 210.0, 210.0])
        cpus = iter([2.0, 2.02])
        idlews = iter([500, 504])
        # First reading below 62 s triggers one wait, then 63 s starts the window,
        # then a drop to 5.0 s mid-window flags hid_reset_detected, then 10.0 s at end.
        hids = iter([40.0, 63.0, 5.0, 10.0])

        with patch.object(cpu_wakeups.time, "monotonic", side_effect=lambda: next(clock)), \
             patch.object(cpu_wakeups.time, "sleep"), \
             patch.object(cpu_wakeups, "installed_orbit_pid", return_value="1234"), \
             patch.object(cpu_wakeups, "read_cpu_seconds", side_effect=lambda _pid: next(cpus)), \
             patch.object(cpu_wakeups, "read_idle_wakeups", side_effect=lambda _pid: next(idlews)), \
             patch.object(cpu_wakeups, "read_hid_idle_seconds", side_effect=lambda: next(hids)):
            result = cpu_wakeups.measure_still_phase("1234", 10.0, 120.0)

        self.assertTrue(result["hid_reset_detected"])
        self.assertAlmostEqual(result["hid_idle_start_seconds"], 63.0)
        self.assertAlmostEqual(result["hid_idle_min_seconds"], 5.0)
        verdict = evaluate_b11(None, result, BUDGETS, "AC Power")["B11"]
        self.assertEqual(verdict["status"], "invalid_hid")
        self.assertFalse(verdict["passed"])


if __name__ == "__main__":
    unittest.main()
