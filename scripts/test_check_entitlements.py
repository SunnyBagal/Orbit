"""The entitlement check, on this project and on made-up signatures. Builds and launches nothing."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import check_entitlements as check
import orbit_work

CALENDARS, USAGE = check.GUARDED["EventKit"]
DETAILS = """Identifier=com.sunnybagal.orbit
CodeDirectory v=20500 size=1 flags=0x10000(runtime) hashes=1+7 location=embedded
Authority=%s
"""
INFO = {"CFBundleIdentifier": check.BUNDLE_ID, USAGE: "Why"}


class EntitlementTests(unittest.TestCase):
    def test_this_project_declares_what_it_uses(self):
        self.assertIn((CALENDARS, USAGE), check.needed(check.ROOT))
        self.assertEqual(check.check_project(check.ROOT), [])

    def test_project_problems_are_caught(self):
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        (root / "App/Sources").mkdir(parents=True)
        for name in ("project.yml", "App/Info.plist", check.ENTITLEMENTS, "App/Sources/CalendarPage.swift"):
            shutil.copy(check.ROOT / name, root / name)
        self.assertEqual(check.check_project(root), [])

        def broken(name, change):
            path = root / name
            good = path.read_bytes()
            path.write_bytes(change(good))
            self.assertNotEqual(path.read_bytes(), good)
            problems = check.check_project(root)
            path.write_bytes(good)
            return problems

        self.assertEqual(broken(check.ENTITLEMENTS, lambda _: plistlib.dumps({})),
                         [f"{check.ENTITLEMENTS} is missing {CALENDARS}"])
        self.assertEqual(broken(check.ENTITLEMENTS, lambda _: plistlib.dumps({CALENDARS: False})),
                         [f"{check.ENTITLEMENTS} is missing {CALENDARS}"])
        self.assertIn("nothing needs", broken(check.ENTITLEMENTS, lambda _: plistlib.dumps(
            {CALENDARS: True, "com.apple.security.cs.disable-library-validation": True}))[0])
        self.assertIn("doesn't sign", broken("project.yml", lambda b: b.replace(b"CODE_SIGN_ENTITLEMENTS", b"OTHER"))[0])
        self.assertIn("hardened runtime", broken("project.yml", lambda b: b.replace(b"RUNTIME: YES", b"RUNTIME: NO"))[0])
        self.assertIn(USAGE, broken("App/Info.plist", lambda b: b.replace(USAGE.encode(), b"Other"))[0])
        (root / check.ENTITLEMENTS).unlink()
        self.assertEqual(check.check_project(root), [f"{check.ENTITLEMENTS} is missing {CALENDARS}"])

    def test_signature_problems_are_caught(self):
        wanted = [(CALENDARS, USAGE)]

        def problems(found, details=DETAILS % "Apple Development: Someone", info=INFO):
            return check.check_signature(details, found, info, wanted)

        self.assertEqual(problems({CALENDARS: True}), [])
        for signer in ("Apple Development: Someone", "Developer ID Application: Someone", "x"):
            self.assertIn(check.DEBUG, problems({CALENDARS: True, check.DEBUG: True}, DETAILS % signer)[0])
        self.assertIn(f"the app's signature is missing {CALENDARS}", problems({check.DEBUG: True}))
        release = DETAILS % "Developer ID Application: Someone"
        self.assertEqual(problems({CALENDARS: True}, release), [])
        self.assertIn(check.DEBUG, problems({CALENDARS: True, check.DEBUG: True}, release)[0])
        self.assertIn("runtime", problems({CALENDARS: True}, (DETAILS % "x").replace("0x10000(runtime)", "0x0(none)"))[0])
        self.assertIn("bundle ID", problems({CALENDARS: True}, info={**INFO, "CFBundleIdentifier": "com.example"})[0])
        self.assertIn(USAGE, problems({CALENDARS: True}, info={"CFBundleIdentifier": check.BUNDLE_ID})[0])

    def test_only_the_option_allows_a_debug_build(self):
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        app = Path(temporary.name) / "Orbit.app"
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(INFO))

        def signature(path):
            identifier = check.HELPERS.get(path.name, check.BUNDLE_ID)
            rights = {check.DEBUG: True} if path.name in check.HELPERS else {CALENDARS: True, check.DEBUG: True}
            return (DETAILS % "Apple Development: Someone").replace(check.BUNDLE_ID, identifier), rights

        valid = subprocess.CompletedProcess([], 0)
        with patch.object(check, "signature", signature), patch.object(check, "codesign", lambda *_: valid), \
                redirect_stdout(io.StringIO()) as printed:
            self.assertEqual(check.main([str(app)]), 1)
            self.assertEqual(printed.getvalue().count(check.DEBUG), 3)
            self.assertEqual(check.main(["--debug-build", str(app)]), 0)
            for wrong in (["--debug-build"], [str(app), "--debug-build"], ["--debug", str(app)]):
                with self.assertRaises(SystemExit):
                    check.main(wrong)

    def test_every_program_is_looked_at(self):
        for name, identifier in check.HELPERS.items():
            details = (DETAILS % "Apple Development: Someone").replace(check.BUNDLE_ID, identifier)
            self.assertEqual(check.check_helper(name, details, {}), [])
            for own in (identifier, "ABCDE12345." + identifier):
                self.assertEqual(check.check_helper(name, details, {check.OWN_NAME: own}), [])
            for other in (check.BUNDLE_ID, identifier + ".x", "x" + identifier, "ABCDE12345.*", True):
                self.assertIn(check.OWN_NAME, check.check_helper(name, details, {check.OWN_NAME: other})[0])
            self.assertIn(check.DEBUG, check.check_helper(name, details, {check.DEBUG: True})[0])
            self.assertIn("runtime", check.check_helper(name, details.replace("0x10000(runtime)", "0x0(none)"), {})[0])
            self.assertIn(identifier, check.check_helper(name, DETAILS % "x", {})[0])

    def test_the_project_settings_hold_for_each_target(self):
        project = (check.ROOT / "project.yml").read_text()
        self.assertEqual(list(check.targets(project)), ["Orbit", "ChatHelper", "ClaudeHelper"])
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        (root / "App/Sources").mkdir(parents=True)
        for name in ("App/Info.plist", check.ENTITLEMENTS, "App/Sources/CalendarPage.swift"):
            shutil.copy(check.ROOT / name, root / name)

        def problems(text):
            self.assertNotEqual(text, project)
            (root / "project.yml").write_text(text)
            return check.check_project(root)

        line = "        ENABLE_HARDENED_RUNTIME: YES\n"
        parts = project.split(line)
        self.assertEqual(len(parts), 4)
        for i, target in enumerate(check.targets(project)):
            without = line.join(parts[:i + 1]) + line.join(parts[i + 1:])
            self.assertEqual(problems(without), [f"project.yml doesn't turn on the hardened runtime for {target}"])
        setting = f"      {check.NO_DEBUG}: NO\n"
        for text in (project.replace(setting, ""), project.replace(setting, setting.replace("NO\n", "YES\n")),
                     project.replace("    Release:\n", "    Debug:\n"), project + f"        {check.NO_DEBUG}: YES\n"):
            self.assertEqual(problems(text), [f"project.yml doesn't keep {check.DEBUG} out of Release builds"])


if __name__ == "__main__":
    unittest.main()
