"""The owner session's signposts step passes only on the report's own verdict."""

import re
import subprocess
import tempfile
import unittest
from pathlib import Path


HERE = Path(__file__).resolve().parent
CODE_HASH = "ab" * 20


class OwnerSessionSignpostTests(unittest.TestCase):
    """Runs only `step_signposts`, with every program it calls replaced. Nothing live is started."""

    def step(self, report=0, export=0, sha="1a2b3c4", rows="100000", pids=("42", "42"), hashes=(CODE_HASH, CODE_HASH)):
        script = (HERE / "owner-session.sh").read_text()
        body = script[script.index("step_signposts() {"):script.index("step_paste() {")]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "scripts").mkdir()
            (root / "out").mkdir()
            report_tool = root / "scripts/signpost-report.sh"
            report_tool.write_text('#!/bin/bash\n'
                                   f'if [[ "$1" == --count-rows-of ]]; then echo "{rows}"; exit 0; fi\n'
                                   f'echo "args: $*"\nexit {report}\n')
            report_tool.chmod(0o700)
            stubs = f'''
set -euo pipefail
cd "{root}"
DRY_RUN=0 BUILD_SHA="{sha}" RAW_REL=raw RESULTS_REL=out RAW_DIR="{root}/out" RESULTS_DIR="{root}/out"
print_step_header() {{ :; }}
prompt_step() {{ return 0; }}
set_status() {{ echo "STATUS $1 $2"; }}
next() {{ local n; n="$(cat "$1" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$1"; echo "$n"; }}
installed_pid() {{ local p=({" ".join(pids)}); echo "${{p[$(next pid)]}}"; }}
installed_code_hash() {{ local h=({" ".join(hashes)}); echo "${{h[$(next hash)]}}"; }}
xcrun() {{
  [[ "$2" == record ]] && {{ touch out/orbit-signposts.trace; return 0; }}
  return {export}
}}
'''
            run = subprocess.run(["/bin/bash", "-c", stubs + body + "\nstep_signposts\n"],
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL)
            saved = root / "out/signpost-report.md"
            self.assertEqual(run.returncode, 0, run.stderr)
            statuses = re.findall(r"^STATUS signposts (\w+)$", run.stdout, re.M)
            self.assertEqual(len(statuses), 1, run.stdout)
            return statuses[0], run.stdout + run.stderr, saved.read_text() if saved.exists() else ""

    def test_passes_only_on_the_reports_own_verdict_and_hands_it_the_build(self):
        status, _, saved = self.step()
        self.assertEqual(status, "PASS")
        self.assertIn(f"--build-sha 1a2b3c4 --code-hash {CODE_HASH} --store-rows 100000", saved)
        for name, case in {"failed verdict": {"report": 1}, "unreadable report": {"report": 2}, "failed export": {"export": 1},
                           "unnamed build": {"sha": ""}, "relaunched app": {"pids": ("42", "43")},
                           "replaced app": {"hashes": (CODE_HASH, "cd" * 20)}}.items():
            with self.subTest(name):
                self.assertEqual(self.step(**case)[0], "FAIL")

    def test_an_unnamed_build_and_a_small_store_are_reported_before_the_workload(self):
        self.assertNotIn("Recording", self.step(sha="")[1])
        _, text, _ = self.step(rows="1000", report=1)
        self.assertLess(text.index("too small for B07"), text.index("Recording"))

    def test_build_sha_must_be_a_commit_here(self):
        def run(*args):
            return subprocess.run([str(HERE / "owner-session.sh"), "--dry-run", "--only", "signposts", *args],
                                  capture_output=True, text=True, stdin=subprocess.DEVNULL)
        head = subprocess.run(["git", "-C", str(HERE), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        good = run("--build-sha", head)
        self.assertEqual(good.returncode, 0, good.stderr)
        self.assertRegex(good.stdout, rf"Installed build: {head[:7]}")
        for bad in ("HEAD", "0" * 40, "main"):
            self.assertEqual(run("--build-sha", bad).returncode, 2)
        self.assertEqual(run("--build-sha").returncode, 2)

    def test_dry_run_asks_for_a_hundred_of_each_and_no_optional_interval(self):
        run = subprocess.run([str(HERE / "owner-session.sh"), "--dry-run"], capture_output=True, text=True,
                             stdin=subprocess.DEVNULL)
        self.assertIn("at least 100 of each", run.stdout)
        self.assertNotIn("ptional in same trace", run.stdout)
        self.assertNotIn("optional B06", run.stdout)


if __name__ == "__main__":
    unittest.main()
