import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "owner-session.sh"


class OwnerSessionDryRunTests(unittest.TestCase):
    def run_script(self, *args):
        return subprocess.run(
            [str(SCRIPT), *args],
            cwd=str(ROOT),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_help_exits_zero_and_lists_steps(self):
        proc = self.run_script("--help")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        for step in ("build", "preflight", "signposts", "paste", "b09", "b11", "delete-quit"):
            self.assertIn(step, proc.stdout)
        self.assertIn("--dry-run", proc.stdout)

    def test_refuses_non_interactive_run_without_dry_run(self):
        proc = self.run_script()
        self.assertEqual(proc.returncode, 2)
        self.assertIn("--dry-run", proc.stderr)

    def test_dry_run_prints_all_steps_commands_and_feature_ids_without_creating_files(self):
        results_dir = ROOT / "bench" / "results"
        before_entries = sorted(p.relative_to(ROOT) for p in results_dir.rglob("*"))

        proc = self.run_script("--dry-run")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = proc.stdout

        # Every step header & exact repo commands from docs/owner-runbook.md and T90-budgets.md.
        expected_snippets = [
            "DRY RUN",
            "xcodegen generate",
            "xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Release",
            "codesign --verify --strict build/DerivedData/Build/Products/Release/Orbit.app",
            "ditto build/DerivedData/Build/Products/Release/Orbit.app /Applications/Orbit.app",
            "scripts/preflight-check.sh --json",
            "xcrun xctrace record --instrument os_signpost --attach Orbit",
            "xcrun xctrace export --input",
            "scripts/signpost-report.sh",
            "scripts/paste-trials.sh",
            "scripts/bench-seed.sh --db",
            "scripts/copy-latency.sh --owner-run --store-dir",
            "scripts/cpu-wakeups.sh --owner-run",
            "delete_last_hour_cancel",
            "single_delete_routes_and_undo",
            "delete_then_immediate_quit",
            "clear_on_quit",
            "bench/results/owner-session-",
            "bench/results/raw/owner-session-",
            "NOT git-ignored",
            "git-ignored",
        ]
        for snippet in expected_snippets:
            self.assertIn(snippet, out, f"missing expected snippet: {snippet}")

        # Features.json ID mappings must appear in the summary.
        for fid in ("B04", "B05", "B08", "B09", "B11"):
            self.assertIn(fid, out, f"missing features.json ID: {fid}")

        # Dry run must not create any files under bench/results/.
        after_entries = sorted(p.relative_to(ROOT) for p in results_dir.rglob("*"))
        self.assertEqual(before_entries, after_entries)

    def test_dry_run_only_and_skip_build_and_allow_battery(self):
        proc = self.run_script("--dry-run", "--only", "build,b09,b11", "--skip-build", "--allow-battery")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        out = proc.stdout
        self.assertNotIn("Step 1 [build]:", out)
        self.assertIn("Step 5 [b09]:", out)
        self.assertIn("Step 6 [b11]:", out)
        self.assertIn("scripts/cpu-wakeups.sh --owner-run --allow-battery", out)
        self.assertNotIn("Step 3 [signposts]:", out)

    def test_unknown_option_and_unknown_step_exit_two(self):
        p1 = self.run_script("--dry-run", "--bogus")
        self.assertEqual(p1.returncode, 2)
        p2 = self.run_script("--dry-run", "--only", "not-a-step")
        self.assertEqual(p2.returncode, 2)
        p3 = self.run_script("--dry-run", "--only", "build", "--skip-build")
        self.assertEqual(p3.returncode, 2)

    def test_script_is_executable(self):
        self.assertTrue(os.access(SCRIPT, os.X_OK), "scripts/owner-session.sh must be executable")


if __name__ == "__main__":
    unittest.main()
