"""How the owner's scripts tell the installed Orbit, the test copy and everything else apart, and what lifts a refusal.
Real `pgrep` patterns run over made-up command lines; every program they could start is replaced."""
import os
import pty
import re
import subprocess
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import prepare_test_copy as copy
import signpost_report

HERE = Path(__file__).resolve().parent
INSTALLED = "/Applications/Orbit.app/Contents/MacOS/Orbit"
TEST_COPY = "/Users/someone/Projects/orbit-work/test-copy/Orbit Test Copy.app/Contents/MacOS/Orbit"
BUILT = "/Users/someone/Projects/orbit-work/builds/x/Release/Orbit.app/Contents/MacOS/Orbit"
OTHERS = ["/Applications/Orbital.app/Contents/MacOS/Orbital", "/usr/bin/tail -f Orbit", "/Applications/Orbit.app/Contents/MacOS/OrbitHelper"]


def matching(pattern, commands):
    """The commands `pgrep -f pattern` would list, by the same extended regular expressions (`grep -E`)."""
    found = subprocess.run(["/usr/bin/grep", "-E", "--", pattern], input="\n".join(commands) + "\n", capture_output=True, text=True)
    return found.stdout.splitlines()


def functions(*names):
    """These functions as owner-session.sh has them."""
    script = (HERE / "owner-session.sh").read_text()
    return "\n".join(re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", script, re.M | re.S).group(0) for name in names)


class RunningOrbitTests(unittest.TestCase):
    def test_c1_preparing_a_copy_finds_every_running_orbit_and_nothing_else(self):
        def run(command, **_):
            self.assertEqual(command[:2], ["/usr/bin/pgrep", "-f"])
            listed = matching(command[2], running)
            return SimpleNamespace(returncode=0 if listed else 1, stdout="", stderr="")
        for orbit in (INSTALLED, TEST_COPY, BUILT, INSTALLED + " -OrbitBenchHooks YES"):
            running = [*OTHERS, orbit]
            self.assertTrue(copy.orbit_runs(run), orbit)
        running = OTHERS
        self.assertFalse(copy.orbit_runs(run))

    def test_d4_only_the_installed_app_counts_as_installed(self):
        pattern = re.search(r"pgrep -f '([^']+)'", functions("installed_pid")).group(1)
        self.assertEqual(matching(pattern, [INSTALLED, TEST_COPY, BUILT, *OTHERS, INSTALLED + " -x"]), [INSTALLED, INSTALLED + " -x"])

    def test_f2_the_test_copys_rows_are_never_counted_wherever_it_lies_and_however_it_was_started(self):
        folder = "/Users/someone/Projects/orbit-work/test-copy"
        for command in (TEST_COPY, TEST_COPY + " -NSDocumentRevisionsDebugMode YES", TEST_COPY + " -OrbitBenchHooks YES -OrbitStoreDirectory /x",
                        f"{folder}/old-20261224-101010/{copy.APP_NAME}/Contents/MacOS/Orbit --flag"):
            with self.subTest(command), patch.object(signpost_report.subprocess, "run") as run, \
                 patch.object(signpost_report.sqlite3, "connect", side_effect=AssertionError("a store was opened")):
                run.return_value = subprocess.CompletedProcess([], 0, command + "\n")
                with self.assertRaisesRegex(ValueError, "test copy"):
                    signpost_report.running_store_rows("42")


class RefusalTests(unittest.TestCase):
    def refuse(self, dry_run, **run):
        code = f"DRY_RUN={dry_run}\nset_status() {{ echo \"STATUS $1 $2\"; }}\n" + functions("refuse_installed") + "refuse_installed paste && echo STOPPED\n"
        return subprocess.run(["/bin/bash", "-c", code], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, **run).stdout.splitlines()

    def test_d1_a_real_terminal_does_not_lift_it(self):
        parent, terminal = pty.openpty()
        self.addCleanup(os.close, parent)
        self.addCleanup(os.close, terminal)
        for stdin in (terminal, subprocess.DEVNULL):
            self.assertEqual(self.refuse(0, stdin=stdin), ["STATUS paste REFUSED", "STOPPED"])
        self.assertEqual(self.refuse(1, stdin=terminal), [], "the preview goes on")

    def test_d2_nothing_in_the_environment_lifts_it(self):
        # Every variable a shell function could ask for is answered. Bash names the one it asks for in `set -u`; none may be left.
        body = functions("refuse_installed")
        asked = set(re.findall(r"\$\{?([A-Za-z_]\w*)", body))
        self.assertEqual(asked, {"DRY_RUN"})
        lines = [line.strip() for line in body.splitlines()[1:-1]]
        self.assertEqual(lines[0], '[[ "$DRY_RUN" -eq 1 ]] && return 1', "its only condition")
        self.assertEqual([line.split()[0] for line in lines[1:]], ["echo", "set_status"])
        environment = dict(os.environ, **{name: "1" for name in asked - {"DRY_RUN"}}, ORBIT_ALLOW="1", FORCE="1", CI="1", OWNER_RUN="1")
        self.assertEqual(self.refuse(0, stdin=subprocess.DEVNULL, env=environment), ["STATUS paste REFUSED", "STOPPED"])


if __name__ == "__main__":
    unittest.main()
