"""Exercise the acceptance run's start with process doubles only. Never builds or runs the driver."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import orbit_work

RUN = Path(__file__).resolve().parent.parent / "tools/acceptance-driver/run.sh"

# Stands in for `swift build`: checks where everything goes, then "builds" a driver double that
# prints its arguments, writes one result and exits as told.
SWIFT = r'''
work="${TMPDIR%/tmp/}"
[[ "$work" == "$HOME/Projects/orbit-work/builds/acceptance-"* && "$TMP" == "$work/tmp" && "$TEMP" == "$work/tmp" ]]
[[ "$CLANG_MODULE_CACHE_PATH" == "$work/clang" && "$SWIFTPM_MODULECACHE_OVERRIDE" == "$work/swift" ]]
for folder in scratch:build cache:cache config:config security:security; do
  [[ "$*" == *"--${folder%%:*}-path $work/${folder##*:}"* ]]
done
mkdir -p "$work/build/bin" "$work/cache" "$work/clang"
if [[ "${!#}" == --show-bin-path ]]; then echo "$work/build/bin"; exit 0; fi
echo "build output"
cat > "$work/build/bin/orbit-acceptance" <<'STUB'
#!/bin/bash
printf '%s\n' "$@"
echo '{}' > "$3/run.json"
exit "${DRIVER_EXIT:-0}"
STUB
chmod 700 "$work/build/bin/orbit-acceptance"
'''


class AcceptanceStartTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.enterContext(patch.dict(os.environ, HOME=str(self.home)))
        self.root = orbit_work.builds()
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", TMPDIR=str(self.home))

    def fake(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -eu\n" + body)
        path.chmod(0o700)

    def start(self, *args, **env):
        return subprocess.run(["/bin/bash", RUN, *args], env=dict(self.env, **env),
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20)

    def test_without_the_owner_flag_first_nothing_starts(self):
        for name in ("swift", "python3", "git", "mkdir", "rm"):
            self.fake(name, f'echo {name} >> "$HOME/calls"\nexit 1\n')
        for args in ([], ["--owner-r"], ["--only", "A004"], ["--only", "A004", "--owner-run"], ["--help"]):
            with self.subTest(args=args):
                run = self.start(*args)
                self.assertEqual((run.returncode, run.stdout), (2, ""))
                self.assertEqual(len(run.stderr.splitlines()), 2, run.stderr)
                for text in ("Nothing was started", "keyboard, pointer and clipboard", "run.sh --owner-run"):
                    self.assertIn(text, run.stderr)
        self.assertFalse((self.home / "calls").exists())
        self.assertFalse(list(self.root.iterdir()))

    def test_reserved_switches_stop_before_workspace_creation(self):
        for name in ("swift", "python3", "git", "mkdir", "rm"):
            self.fake(name, 'echo called >> "$HOME/calls"\nexit 1\n')
        for option in ("--out", "--revision", "--out=elsewhere", "--revision=other", "--owner-run"):
            with self.subTest(option=option):
                run = self.start("--owner-run", "--only", "A004", option, "elsewhere")
                self.assertEqual(run.returncode, 2)
        self.assertFalse((self.home / "calls").exists())
        self.assertFalse(list(self.root.iterdir()))

    def test_run_keeps_private_results_passes_options_on_and_removes_the_build(self):
        self.fake("swift", SWIFT)
        options = ["--only", "A020", "--accessibility-denied", "--hotkey", "ctrl+cmd+v"]
        run = self.start("--owner-run", *options)
        self.assertEqual(run.returncode, 0, run.stderr)
        [work] = self.root.iterdir()
        results = work / "results"
        arguments = run.stdout.splitlines()
        self.assertEqual(arguments[:4], ["--owner-run", "--out", str(results), "--revision"])
        self.assertEqual(arguments[5:], options)
        self.assertEqual(sorted(path.name for path in results.iterdir()), ["build.log", "run.json"])
        self.assertEqual([path.name for path in work.iterdir()], ["results"])
        self.assertEqual((work.stat().st_mode & 0o777, results.stat().st_mode & 0o777), (0o700, 0o700))
        self.assertIn(f"Results folder: {results}", run.stderr)
        self.assertLess(run.stderr.index("Drives the real desktop"), run.stderr.index("Results folder"))

    def test_driver_exit_code_passes_through_and_each_run_has_its_own_folder(self):
        self.fake("swift", SWIFT)
        for code in (1, 2):
            self.assertEqual(self.start("--owner-run", DRIVER_EXIT=str(code)).returncode, code)
        self.assertEqual(len(list(self.root.glob("acceptance-*/results/run.json"))), 2)

    def test_failed_build_keeps_its_log_and_runs_no_driver(self):
        self.fake("swift", "echo broken\nexit 3\n")
        run = self.start("--owner-run")
        self.assertEqual((run.returncode, run.stdout), (1, ""))
        [log] = self.root.glob("acceptance-*/results/build.log")
        self.assertEqual(log.read_text(), "broken\n")
        self.assertIn(str(log), run.stderr)

    def test_missing_workspace_stops_before_the_build(self):
        self.fake("swift", 'touch "$HOME/built"\n')
        for code in (0, 1):
            self.fake("python3", f"exit {code}\n")
            self.assertEqual(self.start("--owner-run").returncode, 1)
        (self.bin / "python3").unlink()
        (self.home / "linked").mkdir()
        (self.home / "linked/Projects").symlink_to(self.home / "Projects")
        self.assertNotEqual(self.start("--owner-run", HOME=str(self.home / "linked")).returncode, 0)
        self.assertFalse((self.home / "built").exists())
        self.assertFalse(list(self.root.iterdir()))


if __name__ == "__main__":
    unittest.main()
