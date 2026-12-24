#!/usr/bin/env python3
"""Check that Orbit declares the entitlements its code needs, and no others.

  scripts/check_entitlements.py               the project files
  scripts/check_entitlements.py Orbit.app     a signed Release build too (read with codesign -d, never launched)
  scripts/check_entitlements.py --debug-build Orbit.app
                                              a Debug build: Xcode's get-task-allow may be in it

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
# The other programs in the app, with the names they are signed with. They need no entitlements.
HELPERS = {"agents-helper": "com.sunnybagal.orbit.agents", "chats-helper": "com.sunnybagal.orbit.chats"}
# Frameworks the hardened runtime guards: what each needs in the signature and in Info.plist.
GUARDED = {
    "EventKit": ("com.apple.security.personal-information.calendars", "NSCalendarsFullAccessUsageDescription"),
    "Contacts": ("com.apple.security.personal-information.addressbook", "NSContactsUsageDescription"),
    "CoreLocation": ("com.apple.security.personal-information.location", "NSLocationUsageDescription"),
    "Photos": ("com.apple.security.personal-information.photos-library", "NSPhotoLibraryUsageDescription"),
}
# Xcode adds this to development builds itself, unless the project says not to. No Release build may have it.
DEBUG = "com.apple.security.get-task-allow"
# Xcode signs a command-line program with its own name too. It gives no right.
OWN_NAME = "com.apple.application-identifier"
NO_DEBUG = "CODE_SIGN_INJECT_BASE_ENTITLEMENTS"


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


def targets(project):
    """{target: its lines} of project.yml."""
    found, name = {}, None
    for line in project.partition("\ntargets:\n")[2].splitlines():
        if match := re.fullmatch(r"  (\w+):", line):
            name = match[1]
            found[name] = []
        elif name:
            found[name].append(line)
    return {name: "\n".join(lines) for name, lines in found.items()}


def check_project(root):
    wanted, project, path = needed(root), (root / "project.yml").read_text(), root / ENTITLEMENTS
    problems = usage_problems(plistlib.loads((root / "App/Info.plist").read_bytes()), wanted, "App/Info.plist")
    found = targets(project)
    if not found:
        problems.append("project.yml has no targets")
    for name, lines in found.items():
        if not re.search(r"^\s+ENABLE_HARDENED_RUNTIME: YES\s*$", lines, re.M):
            problems.append(f"project.yml doesn't turn on the hardened runtime for {name}")
    # For the whole project, so that no target can be forgotten.
    values = re.findall(rf"^( *){NO_DEBUG}: *(\S+)", project, re.M)
    release = re.search(rf"^settings:\n(?:  .*\n)*?  configs:\n    Release:\n(?:      .*\n)*?      {NO_DEBUG}: NO$", project, re.M)
    if not release or [value for _, value in values] != ["NO"]:
        problems.append(f"project.yml doesn't keep {DEBUG} out of Release builds")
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
    return problems + entitlement_problems(entitlements, wanted, "the app's signature")


def check_helper(name, details, entitlements):
    problems = []
    if not re.search(r"^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*\bruntime\b", details, re.M):
        problems.append(f"{name} isn't signed with the hardened runtime")
    if f"Identifier={HELPERS[name]}" not in details.splitlines():
        problems.append(f"{name} isn't signed as {HELPERS[name]}")
    own = re.fullmatch(rf"(\w{{10}}\.)?{re.escape(HELPERS[name])}", str(entitlements.get(OWN_NAME)))
    found = {key: value for key, value in entitlements.items() if not (own and key == OWN_NAME)}
    return problems + entitlement_problems(found, [], name)


def codesign(*args):
    return subprocess.run(["/usr/bin/codesign", *args], capture_output=True)


def signature(path):
    raw = codesign("-d", "--entitlements", "-", "--xml", str(path)).stdout
    return codesign("-dvv", str(path)).stderr.decode(), plistlib.loads(raw) if raw.strip() else {}


def check_app(app, wanted, debug=False):
    if codesign("--verify", "--strict", "--deep", str(app)).returncode:
        return ["the app's signature isn't valid"]
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    def look(path):
        details, found = signature(path)
        return details, {name: value for name, value in found.items() if not (debug and name == DEBUG)}

    problems = check_signature(*look(app), info, wanted)
    for name in HELPERS:
        problems += check_helper(name, *look(app / "Contents/MacOS" / name))
    return problems


def main(args):
    debug = args[:1] == ["--debug-build"]
    if debug:
        args = args[1:]
    if len(args) > 1 or debug and not args or any(a.startswith("-") for a in args):
        sys.exit(__doc__)
    problems = check_project(ROOT)
    if args:
        problems += check_app(Path(args[0]), needed(ROOT), debug)
    for problem in problems:
        print("FAIL " + problem)
    if not problems:
        print("PASS entitlements match what the code needs" + (", in the project and the app" if args else ""))
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
