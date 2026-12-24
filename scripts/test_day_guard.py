"""The refusals before a live measurement, with made-up process lists. Nothing real is asked or started."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import day_guard
from day_guard import ORBIT, reasons

HERE = Path(__file__).resolve().parent
WRAPPERS = {"burst-footprint": "one", "churn-leaks": "one", "copy-latency": "one", "cpu-wakeups": "one",
            "scale-footprint": "none"}
QUIET = ["/sbin/launchd", "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
         "/System/Applications/Clips.app/Contents/MacOS/Clips", "/Applications/Eclipse.app/Contents/MacOS/eclipse"]


def mac(paths, power="Now drawing from 'AC Power'", status=0, lock='"IOConsoleLocked" = No'):
    def run(command, **_options):
        if command[0] == "/bin/ps":
            return subprocess.CompletedProcess(command, status, "\n".join(paths) + "\n", "")
        if command == ["/usr/bin/pmset", "-g", "batt"]:
            return subprocess.CompletedProcess(command, 0, power + "\n", "")
        if command[0] == "/usr/sbin/ioreg":
            return subprocess.CompletedProcess(command, 0, lock + "\n", "")
        raise AssertionError(command)
    return run


def why(paths, orbit="none", free=50, **options):
    battery_ok = options.pop("battery_ok", False)
    return reasons(orbit, battery_ok, mac(paths, **options), lambda: free)


class GuardTests(unittest.TestCase):
    def test_a_quiet_mac_on_mains_with_room_gives_no_reason(self):
        self.assertEqual(why(QUIET), [])
        self.assertEqual(why([*QUIET, ORBIT], "one"), [])

    def test_maccy_and_other_clipboard_managers_are_named(self):
        for name in ("Maccy", "Clipy", "Flycut", "CopyClip 2", "Paste", "Pastebot", "Raycast", "Alfred 5"):
            with self.subTest(name):
                found = why([*QUIET, f"/Applications/{name}.app/Contents/MacOS/{name}"])
                self.assertEqual(len(found), 1)
                self.assertTrue(found[0].startswith(f"{name} is running"), found)

    def test_a_managers_helper_counts_wherever_it_lies(self):
        self.assertIn("Maccy", why([*QUIET, "/Users/x/Apps/Maccy.app/Contents/Library/Helper"])[0])

    def test_any_orbit_counts_when_none_may_run(self):
        for path in (ORBIT, "/x/Orbit Test Copy.app/Contents/MacOS/Orbit", "/x/build/Orbit.app/Contents/MacOS/Orbit"):
            with self.subTest(path):
                self.assertIn("already running", why([*QUIET, path])[0])

    def test_only_the_installed_orbit_may_run_beside_a_measuring_script(self):
        copy = "/x/Orbit Test Copy.app/Contents/MacOS/Orbit"
        for running in ([], [copy], [ORBIT, copy], [ORBIT, ORBIT]):
            with self.subTest(running):
                self.assertIn("exactly one Orbit", why([*QUIET, *running], "one")[0])

    def test_battery_or_an_unreadable_power_source_refuses_unless_allowed(self):
        for power in ("Now drawing from 'Battery Power'", "", "nonsense"):
            with self.subTest(power):
                self.assertIn("mains", why(QUIET, power=power)[0])
                self.assertEqual(why(QUIET, power=power, battery_ok=True), [])

    def test_too_little_disk_refuses(self):
        self.assertIn("10 GB", why(QUIET, free=9.9)[0])
        self.assertEqual(why(QUIET, free=10), [])

    def test_an_unreadable_process_list_refuses(self):
        for options in ({"paths": QUIET, "status": 1}, {"paths": []}):
            self.assertIn("can't see", why(**options)[0])


class WrapperTests(unittest.TestCase):
    """The five scripts with a stand-in for python3 on PATH, so neither the guard nor a measurement really runs."""

    def start(self, name, *arguments, refuse):
        with tempfile.TemporaryDirectory() as folder:
            python, calls = Path(folder) / "python3", Path(folder) / "calls"
            python.write_text('#!/bin/bash\necho "$@" >> "$CALLS"\n[[ "$*" != *day_guard.py* ]] || exit "$GUARD"\n')
            python.chmod(0o700)
            env = dict(os.environ, PATH=f"{folder}:/usr/bin:/bin", CALLS=str(calls), GUARD="2" if refuse else "0")
            run = subprocess.run(["/bin/bash", HERE / f"{name}.sh", *arguments], env=env, stdin=subprocess.DEVNULL,
                                 capture_output=True, text=True, timeout=20)
            return run.returncode, calls.read_text().splitlines()

    def test_each_script_asks_first_and_starts_nothing_after_a_refusal(self):
        for name, orbit in WRAPPERS.items():
            with self.subTest(name):
                code, calls = self.start(name, "--owner-run", "--x", refuse=True)
                self.assertEqual((code, calls), (2, [f"-IB {HERE}/day_guard.py {orbit} --owner-run --x"]))

    def test_each_script_measures_with_its_own_options_when_nothing_is_wrong(self):
        for name, _ in WRAPPERS.items():
            with self.subTest(name):
                code, calls = self.start(name, "--owner-run", "--x", refuse=False)
                self.assertEqual((code, len(calls)), (0, 2))
                self.assertEqual(calls[1], f"-B {HERE}/{name.replace('-', '_')}.py --owner-run --x")

    def test_without_the_start_word_the_guard_leaves_the_word_to_the_script(self):
        with patch.object(day_guard, "reasons", side_effect=AssertionError):
            self.assertEqual(day_guard.main(["one"]), 0)
            self.assertEqual(day_guard.main([]), 2)

    def test_a_reason_stops_with_code_2_and_battery_is_only_let_through_when_asked(self):
        with patch.object(day_guard, "reasons", return_value=["no"]) as asked, patch("sys.stderr"):
            self.assertEqual(day_guard.main(["one", "--owner-run"]), 2)
            asked.assert_called_with("one", battery_ok=False)
            day_guard.main(["none", "--owner-run", "--allow-battery"])
            asked.assert_called_with("none", battery_ok=True)


if __name__ == "__main__":
    unittest.main()
