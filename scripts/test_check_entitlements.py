"""The entitlement check, on this project and on made-up signatures. Builds and launches nothing."""
from pathlib import Path
import plistlib
import shutil
import tempfile
import unittest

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
        self.assertEqual(problems({CALENDARS: True, check.DEBUG: True}), [])
        # The signature every build had before the fix.
        self.assertEqual(problems({check.DEBUG: True}), [f"the app's signature is missing {CALENDARS}"])
        release = DETAILS % "Developer ID Application: Someone"
        self.assertEqual(problems({CALENDARS: True}, release), [])
        self.assertIn(check.DEBUG, problems({CALENDARS: True, check.DEBUG: True}, release)[0])
        self.assertIn("runtime", problems({CALENDARS: True}, (DETAILS % "x").replace("0x10000(runtime)", "0x0(none)"))[0])
        self.assertIn("bundle ID", problems({CALENDARS: True}, info={**INFO, "CFBundleIdentifier": "com.example"})[0])
        self.assertIn(USAGE, problems({CALENDARS: True}, info={"CFBundleIdentifier": check.BUNDLE_ID})[0])


if __name__ == "__main__":
    unittest.main()
