"""The owner session's signposts step passes only on the report's own verdict, for a build of its own."""

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path


HERE = Path(__file__).resolve().parent
CODE_HASH = "ab" * 20


class OwnerSessionSignpostTests(unittest.TestCase):
    """Runs only `step_signposts`, with every program it calls replaced. Nothing live is started."""

    def step(self, report=0, export=0, sha="1a2b3c4", record="own/build-record.json", rows="100000", pids=("42", "42"), hashes=(CODE_HASH, CODE_HASH)):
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
DRY_RUN=0 WORK=own BUILD_SHA="{sha}" BUILD_RECORD="{record}" RAW_REL=raw RESULTS_REL=out RAW_DIR="{root}/out" RESULTS_DIR="{root}/out"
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
        self.assertIn(f"--build-record own/build-record.json --code-hash {CODE_HASH} --count-rows-of 42", saved)
        self.assertNotIn("--store-rows", saved, "the report counts the rows itself")
        self.assertNotIn("--build-sha", saved)
        for name, case in {"failed verdict": {"report": 1}, "unreadable report": {"report": 2}, "failed export": {"export": 1},
                           "unnamed build": {"sha": ""}, "relaunched app": {"pids": ("42", "43")},
                           "replaced app": {"hashes": (CODE_HASH, "cd" * 20)}}.items():
            with self.subTest(name):
                self.assertEqual(self.step(**case)[0], "FAIL")

    def test_a_stated_build_never_passes_and_is_named_as_such(self):
        status, text, saved = self.step(record="", report=3)
        self.assertEqual(status, "UNPROVEN")
        self.assertIn(f"--build-sha 1a2b3c4 --code-hash {CODE_HASH}", saved)
        self.assertLess(text.index("Build stated by the owner, not proven"), text.index("Recording"))
        self.assertEqual(self.step(record="", report=0)[0], "FAIL", "even if the report said PASS")
        self.assertEqual(self.step(record="", report=1)[0], "FAIL")

    def test_the_record_holds_the_commit_and_code_hash_of_what_was_built_and_is_never_replaced(self):
        script = (HERE / "owner-session.sh").read_text()
        function = script[script.index("write_build_record() {"):script.index("bench_running() {")]
        with tempfile.TemporaryDirectory() as work:
            def write(commit, code_hash):
                stubs = f'''WORK="{work}" BUILD_RECORD=""
code_hash_of() {{ [[ "$1" == "$WORK/source/"*/Release/Orbit.app ]] && echo "{code_hash}"; }}
'''
                return subprocess.run(["/bin/bash", "-c", stubs + function + f'write_build_record "{commit}"; echo "$? $BUILD_RECORD"'],
                                      capture_output=True, text=True).stdout.strip()
            record = Path(work) / "build-record.json"
            for commit, code_hash in (("1a2b3c4", CODE_HASH), ("1a" * 20, ""), ("", CODE_HASH)):
                self.assertEqual(write(commit, code_hash), "1")
                self.assertFalse(record.exists())
            self.assertEqual(write("1a" * 20, CODE_HASH), f"0 {record}")
            self.assertEqual(json.loads(record.read_text()), {"commit": "1a" * 20, "code_hash": CODE_HASH})
            self.assertEqual(write("2b" * 20, CODE_HASH), "1")
            self.assertIn("1a" * 20, record.read_text())
        build = script[script.index("step_build() {"):script.index("step_preflight() {")]
        self.assertIn('git archive "$commit" |', build)
        self.assertLess(build.index("open /Applications/Orbit.app); then"), build.index('write_build_record "$commit"'))
        self.assertEqual(script.count("write_build_record "), 1, "only the build step records a build")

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
