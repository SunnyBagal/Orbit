"""Step 7: the pointer twitches during the pictures, so that Orbit looks twice a second and not every 2 seconds."""
import contextlib
import io
import json
import re
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import burst_footprint
import day_steps
import test_day_findings as findings

HERE = Path(__file__).resolve().parent


class TwitchTests(unittest.TestCase):
    def measure(self, window):
        """main() with every live part replaced. The exit code and what it says."""
        out, err = io.StringIO(), io.StringIO()
        with tempfile.TemporaryDirectory() as folder:
            def generate(command, **_):
                for number in range(20):
                    (Path(folder) / f"{number:06}.png").touch()
            with patch("sys.argv", ["burst", "--owner-run"]), patch.object(burst_footprint.orbit_work, "begin"), \
                 patch.object(burst_footprint.orbit_work, "require_fixture"), \
                 patch.object(burst_footprint, "installed_orbit_pid", return_value="42"), \
                 patch.object(burst_footprint, "build_helper", return_value="helper"), \
                 patch.object(burst_footprint.subprocess, "run", side_effect=generate), \
                 patch.object(burst_footprint.tempfile, "TemporaryDirectory", lambda **_: contextlib.nullcontext(folder)), \
                 patch.object(burst_footprint, "collect", return_value=([], window)), \
                 patch.object(burst_footprint, "summarize", return_value={"sampling_valid": True}), \
                 contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    code = burst_footprint.main()
                except SystemExit as end:
                    code = end.code
        return code, out.getvalue(), err.getvalue()

    def test_a_burst_during_which_orbit_took_the_mac_for_idle_gives_no_result(self):
        window = {"firstCopy": 1.0, "lastCopy": 20.0, "copies": 20}
        code, out, _ = self.measure({**window, "longestIdle": 1.1})
        self.assertEqual((code, json.loads(out)["workload"]["longest_idle_seconds"]), (0, 1.1))
        for idle in ({"longestIdle": 60.0}, {"longestIdle": 125.0}, {}):
            code, out, err = self.measure({**window, **idle})
            self.assertEqual((code, out), (1, ""))
            self.assertIn("pointer", err)

    def test_the_helper_twitches_before_the_first_picture_and_before_every_one(self):
        source = (HERE / "burst-footprint.swift").read_text()
        copying = source[source.index("func copyImages("):]
        before, loop = copying.split("for file in files {", 1)
        self.assertRegex(before, r"try twitch\(\)\n\s+Thread\.sleep\(forTimeInterval: 3\)")
        self.assertLess(loop.index("try twitch()"), loop.index("clearContents()"))
        self.assertLess(loop.index("try twitch()"), loop.index("secondsSinceLastEventType"))

    def test_it_is_the_small_twitch_of_step_4(self):
        def point(name):
            text = (HERE / f"{name}.swift").read_text()
            return re.search(r"private static func safeNudgePoint\(\).*?\n  }\n", text, re.S)[0]
        self.assertEqual(point("burst-footprint"), point("copy-latency"))
        source = (HERE / "burst-footprint.swift").read_text()
        self.assertIn("nudgeToggle ? 2 : -2", source)
        self.assertIn("AXIsProcessTrusted(), CGPreflightPostEventAccess()", source)
        self.assertEqual(re.findall(r"mouseType: (\.\w+)", source), [".mouseMoved"], "it never clicks")


class StepTests(findings.FindingCase):
    def test_the_step_says_that_the_pointer_moves_by_itself(self):
        step = next(step for step in day_steps.STEPS if step.key == "burst")
        self.assertIn("pointer twitches by itself", step.screen)
        self.assertEqual(step.hands, "off")

    def test_one_missing_picture_is_enough_for_no_verdict(self):
        self.put("memory", {"idle_mib": 20.0}, 5)
        for self.mac.stored, verdict in ((19, "can't judge"), (20, "pass")):
            self.assertEqual(self.start("burst", "--again"), 0)
            self.assertEqual(self.row("B03")[3], verdict)


if __name__ == "__main__":
    unittest.main()
