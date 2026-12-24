"""The live steps that still act on the installed Orbit refuse until they are moved to the test copy.
Only the refusing code runs here, with everything it could call replaced. Nothing live is started."""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
WHY = "still uses your installed Orbit and its real history"


class InstalledOrbitRefusalTests(unittest.TestCase):
    def step(self, name, dry_run):
        script = (HERE / "owner-session.sh").read_text()
        function = "step_" + name.replace("-", "_")

        def body(of):
            start = script.index(f"\n{of}() {{")
            return script[start:re.compile(r"\n\w+\(\) \{").search(script, start + 1).start()]
        with tempfile.TemporaryDirectory() as folder:
            (Path(folder) / "scripts").mkdir()
            trials = Path(folder) / "scripts/paste-trials.sh"
            trials.write_text("#!/bin/bash\necho STARTED\n")
            trials.chmod(0o700)
            stubs = f'''
set -euo pipefail
cd "{folder}"
DRY_RUN={int(dry_run)} RESULTS_REL=out RAW_REL=raw RAW_DIR="{folder}" RESULTS_DIR="{folder}" GIT_SHA=x
print_step_header() {{ echo "HEADER $1"; }}
prompt_step() {{ echo ASKED; return 0; }}
set_status() {{ echo "STATUS $1 $2"; }}
'''
            return subprocess.run(["/bin/bash", "-c", stubs + body("refuse_installed") + body(function) + f"\n{function}\n"],
                                  stdin=subprocess.DEVNULL, capture_output=True, text=True)

    def test_paste_and_delete_quit_refuse_with_one_sentence_before_they_ask_or_start_anything(self):
        for name in ("paste", "delete-quit"):
            with self.subTest(name):
                run = self.step(name, dry_run=False)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(run.stdout.splitlines(), [f"HEADER {name}", f"STATUS {name} REFUSED"])
                self.assertEqual(len(run.stderr.splitlines()), 1, run.stderr)
                self.assertIn(WHY, run.stderr)
                self.assertIn("test copy", run.stderr)

    def test_the_preview_still_shows_what_the_steps_will_do(self):
        for name in ("paste", "delete-quit"):
            run = self.step(name, dry_run=True)
            self.assertIn(f"STATUS {name} DRY_RUN", run.stdout)
            self.assertNotIn("ASKED", run.stdout)

    def test_the_paste_runner_refuses_first_with_and_without_the_arguments_its_script_passes(self):
        # Built from the real source, in a folder that paste-trials.sh doesn't make: with the refusal gone it
        # would stop at the next check, without a word. So nothing starts here either way.
        started = re.search(r'^"\$SCRATCH/runner" (.+)$', (HERE / "paste-trials.sh").read_text(), re.M).group(1)
        self.assertEqual(started, """--owner-run "${1:-17}" "$SCRATCH" "$LOG" "$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || printf '?')\"""")
        with tempfile.TemporaryDirectory(prefix="orbit-paste-refusal-") as folder:
            runner = Path(folder) / "runner"
            sources = [HERE / "paste-trials.swift", HERE / "paste-trial-types.swift", HERE / "paste-key-code.swift",
                       HERE.parent / "Packages/ClipCore/Sources/ClipCore/PasteKeyCode.swift"]
            build = subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-module-cache-path", Path(folder) / "modules",
                                    *sources, "-o", runner], capture_output=True, text=True)
            self.assertEqual(build.returncode, 0, build.stderr)
            for arguments in ([], ["--owner-run"], ["--owner-run", "17", folder, f"{folder}/log.md", "abc1234"]):
                with self.subTest(arguments=len(arguments)):
                    run = subprocess.run([runner, *arguments], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)
                    self.assertEqual((run.returncode, run.stdout), (2, ""))
                    self.assertEqual(len(re.findall(r"\S.*\n", run.stderr)), 1, run.stderr)
                    self.assertIn(WHY, run.stderr)

    def test_nothing_but_an_edit_turns_the_paste_runner_on(self):
        source = (HERE / "paste-trials.swift").read_text()
        self.assertEqual(re.findall(r"^.*usesTestCopy.*$", source, re.M), ["let usesTestCopy = false", "  guard usesTestCopy else {"])


if __name__ == "__main__":
    unittest.main()
