#!/usr/bin/env python3
"""Check that Orbit declares the entitlements its code needs, and no others.

  scripts/check_entitlements.py               the project files
  scripts/check_entitlements.py Orbit.app     a signed build too (read with codesign -d, never launched)

The hardened runtime refuses protected data without the matching entitlement. macOS then shows
no prompt, so the feature just never works. Prints no team ID or signing identity.
"""
import plistlib
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "com.sunnybagal.orbit"
ENTITLEMENTS = "App/Orbit.entitlements"
# Frameworks the hardened runtime guards: what each needs in the signature and in Info.plist.
GUARDED = {
    "EventKit": ("com.apple.security.personal-information.calendars", "NSCalendarsFullAccessUsageDescription"),
    "Contacts": ("com.apple.security.personal-information.addressbook", "NSContactsUsageDescription"),
    "CoreLocation": ("com.apple.security.personal-information.location", "NSLocationUsageDescription"),
    "Photos": ("com.apple.security.personal-information.photos-library", "NSPhotoLibraryUsageDescription"),
}
# Xcode adds this to development builds itself. Apple's notary refuses it in a release.
DEBUG = "com.apple.security.get-task-allow"


def needed(root):
    code = "\n".join(p.read_text() for p in sorted((root / "App/Sources").rglob("*.swift")))
    imports = set(re.findall(r"^\s*(?:@\w+\s+)*import\s+(?:(?:class|struct|enum|func)\s+)?(\w+)", code, re.M))
    return [GUARDED[name] for name in sorted(imports & GUARDED.keys())]


def usage_problems(info, wanted, where):
    return [f"{where} has no {key}" for _, key in wanted if not info.get(key)]


def entitlement_problems(found, wanted, where):
    names = {name for name, _ in wanted}
    return ([f"{where} is missing {name}" for name in sorted(names) if found.get(name) is not True]
            + [f"{where} has an entitlement nothing needs: {name}" for name in sorted(found.keys() - names)])


def check_project(root):
    wanted, project, path = needed(root), (root / "project.yml").read_text(), root / ENTITLEMENTS
    problems = usage_problems(plistlib.loads((root / "App/Info.plist").read_bytes()), wanted, "App/Info.plist")
    if not re.search(r"^\s+ENABLE_HARDENED_RUNTIME: YES\s*$", project, re.M):
        problems.append("project.yml doesn't turn on the hardened runtime")
    if not re.search(rf"^\s+CODE_SIGN_ENTITLEMENTS: {re.escape(ENTITLEMENTS)}\s*$", project, re.M):
        problems.append(f"project.yml doesn't sign with {ENTITLEMENTS}")
    found = plistlib.loads(path.read_bytes()) if path.is_file() else {}
    return problems + entitlement_problems(found, wanted, ENTITLEMENTS)


def check_signature(details, entitlements, info, wanted):
    problems = usage_problems(info, wanted, "the app's Info.plist")
    if not re.search(r"^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*\bruntime\b", details, re.M):
        problems.append("the app isn't signed with the hardened runtime")
    if f"Identifier={BUNDLE_ID}" not in details.splitlines() or info.get("CFBundleIdentifier") != BUNDLE_ID:
        problems.append(f"the app's bundle ID isn't {BUNDLE_ID}")
    found = dict(entitlements)
    if "Authority=Developer ID Application" not in details:
        found.pop(DEBUG, None)
    return problems + entitlement_problems(found, wanted, "the app's signature")


def codesign(*args):
    return subprocess.run(["/usr/bin/codesign", *args], capture_output=True)


def check_app(app, wanted):
    if codesign("--verify", "--strict", "--deep", str(app)).returncode:
        return ["the app's signature isn't valid"]
    details = codesign("-dvv", str(app)).stderr.decode()
    raw = codesign("-d", "--entitlements", "-", "--xml", str(app)).stdout
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    return check_signature(details, plistlib.loads(raw) if raw else {}, info, wanted)


def main(args):
    if len(args) > 1 or any(a.startswith("-") for a in args):
        sys.exit(__doc__)
    problems = check_project(ROOT)
    if args:
        problems += check_app(Path(args[0]), needed(ROOT))
    for problem in problems:
        print("FAIL " + problem)
    if not problems:
        print("PASS entitlements match what the code needs" + (", in the project and the app" if args else ""))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
