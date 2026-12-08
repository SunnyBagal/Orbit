import io
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

import preflight_check
from preflight_check import (
    FAIL, MEM_GATE_PLACEHOLDER, PASS, WARN,
    check_app, check_data_folder, check_mem_gate, check_power, check_process, render, report,
)


def fake_run(outputs):
    """Answers each command by its program name; records every command it saw."""
    seen = []

    def run(command):
        seen.append(command)
        code, stdout = outputs.get(Path(command[0]).name, (127, ""))
        return subprocess.CompletedProcess(command, code, stdout, "")

    run.seen = seen
    return run


def statuses(checks):
    return {check["check"]: check["status"] for check in checks}


class PreflightTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)

    def make_app(self, info):
        app = self.dir / "Orbit.app"
        (app / "Contents").mkdir(parents=True)
        if info is not None:
            with (app / "Contents/Info.plist").open("wb") as file:
                plistlib.dump(info, file, fmt=plistlib.FMT_BINARY)
        return app

    def test_installed_signed_app_with_bundle_id_and_retention_key_passes(self):
        app = self.make_app({"CFBundleIdentifier": "com.sunnybagal.orbit", "OrbitSupportsRetentionCheck": True})
        run = fake_run({"codesign": (0, "")})
        self.assertEqual(statuses(check_app(app, run)), {
            "app_installed": PASS, "app_signature": PASS, "bundle_id": PASS, "retention_check_key": PASS,
        })
        self.assertEqual(run.seen, [["/usr/bin/codesign", "--verify", "--strict", str(app)]])

    def test_app_failures_are_reported_separately(self):
        self.assertEqual(statuses(check_app(self.dir / "Missing.app", fake_run({}))), {"app_installed": FAIL})

        app = self.make_app({"CFBundleIdentifier": "com.example.other", "OrbitSupportsRetentionCheck": "YES"})
        self.assertEqual(statuses(check_app(app, fake_run({"codesign": (1, "")}))), {
            "app_installed": PASS, "app_signature": FAIL, "bundle_id": FAIL, "retention_check_key": FAIL,
        })

    def test_missing_or_corrupt_info_plist_fails_both_plist_checks(self):
        app = self.make_app(None)
        self.assertEqual(statuses(check_app(app, fake_run({"codesign": (0, "")})))["bundle_id"], FAIL)
        (app / "Contents/Info.plist").write_bytes(b"not a plist")
        checks = statuses(check_app(app, fake_run({"codesign": (0, "")})))
        self.assertEqual((checks["bundle_id"], checks["retention_check_key"]), (FAIL, FAIL))

    def test_power_requires_ac(self):
        ac = "Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t100%; charged; 0:00 remaining present: true\n"
        battery = "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t80%; discharging\n"
        self.assertEqual(check_power(fake_run({"pmset": (0, ac)}))["status"], PASS)
        on_battery = check_power(fake_run({"pmset": (0, battery)}))
        self.assertEqual(on_battery["status"], FAIL)
        self.assertIn("--allow-battery", on_battery["detail"])
        for broken in [(0, ""), (0, "garbled"), (1, ac)]:
            with self.subTest(broken=broken):
                self.assertEqual(check_power(fake_run({"pmset": broken}))["status"], FAIL)

    def test_process_must_be_one_orbit_from_applications(self):
        app = Path("/Applications/Orbit.app")
        installed = "/Applications/Orbit.app/Contents/MacOS/Orbit\n"
        run = fake_run({"pgrep": (0, "4242\n"), "ps": (0, installed)})
        self.assertEqual(check_process(app, run)["status"], PASS)
        self.assertEqual(run.seen, [["/usr/bin/pgrep", "-x", "Orbit"], ["/bin/ps", "-o", "comm=", "-p", "4242"]])

        for outputs in [
            {"pgrep": (1, "")},
            {"pgrep": (0, "4242\n4343\n"), "ps": (0, installed)},
            {"pgrep": (0, "4242\n"), "ps": (0, "/tmp/build/Orbit.app/Contents/MacOS/Orbit\n")},
            {"pgrep": (0, "4242\n"), "ps": (1, "")},
        ]:
            with self.subTest(outputs=outputs):
                self.assertEqual(check_process(app, fake_run(outputs))["status"], FAIL)

    def test_process_check_only_ever_asks_about_orbit(self):
        run = fake_run({"pgrep": (0, "4242\n"), "ps": (0, "")})
        check_process(Path("/Applications/Orbit.app"), run)
        self.assertNotIn("maccy", json.dumps(run.seen).lower())

    def make_folder(self, mode=0o700, marker=True):
        folder = self.dir / "Orbit"
        folder.mkdir()
        if marker:
            (folder / ".metadata_never_index").touch()
        os.chmod(folder, mode)
        self.addCleanup(os.chmod, folder, 0o700)
        return folder

    def test_private_unindexed_excluded_folder_passes(self):
        folder = self.make_folder()
        run = fake_run({"tmutil": (0, f"[Excluded]  {folder}\n")})
        checks = check_data_folder(folder, run)
        self.assertEqual(statuses(checks), {"data_folder": PASS, "spotlight_marker": PASS, "time_machine": PASS})
        self.assertEqual(run.seen, [["/usr/bin/tmutil", "isexcluded", str(folder)]])

    def test_folder_mode_marker_and_backup_problems(self):
        folder = self.make_folder(mode=0o755, marker=False)
        checks = statuses(check_data_folder(folder, fake_run({"tmutil": (0, f"[Included]  {folder}\n")})))
        self.assertEqual(checks, {"data_folder": FAIL, "spotlight_marker": FAIL, "time_machine": WARN})
        for broken in [(0, f"[UNKNOWN]   {folder}\n"), (0, ""), (1, "")]:
            with self.subTest(broken=broken):
                self.assertEqual(statuses(check_data_folder(folder, fake_run({"tmutil": broken})))["time_machine"],
                                 FAIL)

    def test_missing_folder_or_symlink_fails_without_further_checks(self):
        run = fake_run({})
        self.assertEqual(statuses(check_data_folder(self.dir / "Missing", run)), {"data_folder": FAIL})
        target = self.make_folder()
        link = self.dir / "Link"
        link.symlink_to(target)
        self.assertEqual(statuses(check_data_folder(link, run)), {"data_folder": FAIL})
        self.assertEqual(run.seen, [])

    def test_folder_output_never_contains_the_real_path(self):
        folder = self.make_folder()
        checks = check_data_folder(folder, fake_run({"tmutil": (0, f"[Excluded]  {folder}\n")}))
        self.assertNotIn(str(folder), json.dumps(checks))
        self.assertNotIn(str(Path.home()), json.dumps(checks))

    def test_data_folder_contents_are_never_opened(self):
        folder = self.make_folder()
        (folder / "orbit.sqlite").write_bytes(b"")
        real_open = open

        def guarded_open(path, *args, **kwargs):
            self.assertFalse(str(path).startswith(str(folder)), "opened a file in the data folder")
            return real_open(path, *args, **kwargs)

        with patch("builtins.open", guarded_open), patch.object(Path, "open", side_effect=AssertionError):
            check_data_folder(folder, fake_run({"tmutil": (0, "[Excluded]  x\n")}))

    def test_mem_gate_placeholder_warns_and_its_removal_passes(self):
        gate = self.dir / "mem-gate.sh"
        gate.write_text(f'log "{MEM_GATE_PLACEHOLDER}"\n', encoding="utf-8")
        self.assertEqual(check_mem_gate(gate)["status"], WARN)
        gate.write_text('scripts/bench-seed.sh --db "$fixture_store"\n', encoding="utf-8")
        self.assertEqual(check_mem_gate(gate)["status"], PASS)
        self.assertEqual(check_mem_gate(self.dir / "missing.sh")["status"], FAIL)

    def test_main_branch_mem_gate_is_detected(self):
        # The frozen gate on main holds the placeholder until the owner applies issue 124's edit.
        text = preflight_check.MEM_GATE.read_text(encoding="utf-8")
        self.assertEqual(check_mem_gate()["status"], WARN if MEM_GATE_PLACEHOLDER in text else PASS)

    def test_ready_only_when_nothing_fails_and_exit_code_follows(self):
        passing = [{"check": "a", "status": PASS, "detail": "ok"}, {"check": "b", "status": WARN, "detail": "w"}]
        failing = passing + [{"check": "c", "status": FAIL, "detail": "bad"}]
        self.assertTrue(report(passing)["ready"])
        self.assertFalse(report(failing)["ready"])
        self.assertIn("Ready (1 warning(s)).", render(report(passing)))
        self.assertIn("Not ready: 1 check(s) failed, 1 warning(s).", render(report(failing)))

        for checks, code in [(passing, 0), (failing, 1)]:
            for argv in [[], ["--json"]]:
                with self.subTest(code=code, argv=argv), patch.object(preflight_check, "collect", return_value=checks):
                    out = io.StringIO()
                    with redirect_stdout(out):
                        self.assertEqual(preflight_check.main(argv), code)
                    if argv:
                        self.assertEqual(json.loads(out.getvalue()), {"ready": code == 0, "checks": checks})


if __name__ == "__main__":
    unittest.main()
