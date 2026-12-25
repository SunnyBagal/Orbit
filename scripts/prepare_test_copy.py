#!/usr/bin/env python3
"""Owner only. Make a fresh test copy of Orbit for tools/acceptance-driver, and open it.

The copy has its own bundle ID, data folder and settings, and stores only clips the driver makes.
Your Orbit is read once, to copy the app; it must be quit before the copy is opened and while the driver runs.

  python3 -B scripts/prepare_test_copy.py --owner-run [--from ORBIT.app]"""

import argparse
import os
import plistlib
import subprocess
import sys
import time
from pathlib import Path

# tools/acceptance-driver/Sources/DriverCore/TestCopy.swift holds the same names; a test compares them.
BUNDLE_ID = "com.sunnybagal.orbit.testcopy"
CLIP_SOURCE = "com.sunnybagal.orbit.testcopy.clips"
APP_NAME = "Orbit Test Copy.app"
# While it's being built. No ending at all: macOS opens "Name.anything" with an app inside, but takes this for a folder.
UNFINISHED = "Orbit Test Copy unfinished"
FOLDER = "Projects/orbit-work/test-copy"
REAL_ID = "com.sunnybagal.orbit"
# Orbit's default, ⌃⌘V, as it saves it (App/Sources/Hotkey.swift).
HOTKEY = ("KeyboardShortcuts_OrbitOpenHistory", '{"carbonKeyCode":9,"carbonModifiers":4352}')


class Refused(Exception):
    pass


def settings():
    """What the copy starts with. The allow-list keeps every other app's copies out. The limits are
    Orbit's highest, so even a copy that opened the wrong store would throw nothing away."""
    return {"ignoreAllAppsExceptListed": True, "ignoredApps": [CLIP_SOURCE], "historyLimit": 100_000,
            "diskBudgetMB": 1_000_000, "clearOnQuit": False, "launchAtLogin": False}


def output(run, *command):
    result = run([str(part) for part in command], capture_output=True, text=True)
    if result.returncode:
        raise Refused(f"{Path(command[0]).name} failed")
    return (result.stdout or "") + (result.stderr or "")


def orbit_runs(run):
    """An Orbit of any kind: the hotkey and clicks go to the whole screen, so it could take them."""
    return run(["/usr/bin/pgrep", "-f", r"/Contents/MacOS/Orbit( |$)"], capture_output=True, text=True).returncode != 1


def identity(run, app):
    """The certificate the app is signed with. The same one keeps the copy's permissions between runs."""
    for line in output(run, "/usr/bin/codesign", "-dvv", app).splitlines():
        if line.startswith("Authority="):
            return line.removeprefix("Authority=")
    raise Refused("the app to copy has no signing certificate")


def has_link(app):
    """A link inside the app would lead a later write out of the copy, for example into the original."""
    def unreadable(problem):
        raise problem
    return any(os.path.islink(os.path.join(folder, name))
               for folder, folders, files in os.walk(app, onerror=unreadable) for name in folders + files)


def prepare(source, folder, run=subprocess.run, stamp=None):
    """The app gets its real name last. Stopped at any step, no half-made copy is left that could be opened."""
    if orbit_runs(run):
        raise Refused("Orbit is running. Quit it from its menu first; nothing was changed")
    if has_link(source):
        raise Refused("the app to copy has a link inside")
    info = plistlib.loads((source / "Contents/Info.plist").read_bytes())
    if info.get("CFBundleIdentifier") != REAL_ID:
        raise Refused("the app to copy is not Orbit")
    output(run, "/usr/bin/codesign", "--verify", "--strict", source)
    signer = identity(run, source)

    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    if folder.resolve() != folder:
        raise Refused("the test copy's folder is a link")
    app, building, home = folder / APP_NAME, folder / UNFINISHED, folder / "home"
    old = folder / f"old-{stamp or time.strftime('%Y%m%d-%H%M%S')}"
    for item in (app, building, home):
        if os.path.lexists(item):
            old.mkdir(mode=0o700, exist_ok=True)
            item.rename(old / item.name)
    home.mkdir(mode=0o700)
    (home / "Library/Application Support").mkdir(mode=0o700, parents=True)

    output(run, "/usr/bin/defaults", "write", BUNDLE_ID, "OrbitSettings", "-data",
           plistlib.dumps(settings(), fmt=plistlib.FMT_BINARY).hex())
    # The settings outlive the copy, so a hotkey saved in the last one would come back. The driver presses what is saved.
    output(run, "/usr/bin/defaults", "write", BUNDLE_ID, HOTKEY[0], "-string", HOTKEY[1])
    # Your running agents aren't its business, and their requests would lie over the notch the hover checks use.
    output(run, "/usr/bin/defaults", "write", BUNDLE_ID, "OrbitShowRunningAgents", "-bool", "NO")
    output(run, "/usr/bin/ditto", source, building)
    # LaunchServices gives the app this environment on every launch, a double click included.
    info.update(CFBundleIdentifier=BUNDLE_ID, CFBundleName="Orbit Test Copy", CFBundleDisplayName="Orbit Test Copy",
                LSEnvironment={"CFFIXED_USER_HOME": str(home)})
    (building / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    # Or System Settings would list the copy under the app's own name, beside the real one.
    for names in building.glob("Contents/Resources/*.lproj/InfoPlist.strings"):
        names.write_text('"CFBundleDisplayName" = "Orbit Test Copy";\n"CFBundleName" = "Orbit Test Copy";\n', encoding="utf-8")
    output(run, "/usr/bin/codesign", "--force", "--options", "runtime", "--preserve-metadata=entitlements",
           "--sign", signer, building)
    output(run, "/usr/bin/codesign", "--verify", "--strict", building)
    if orbit_runs(run):
        raise Refused("Orbit was opened meanwhile. Quit it and start again")
    building.rename(app)
    output(run, "/usr/bin/open", "-g", app)
    return app


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--owner-run", action="store_true")
    parser.add_argument("--from", dest="source", type=Path, default=Path("/Applications/Orbit.app"))
    args = parser.parse_args(arguments)
    if not args.owner_run:
        print("Nothing was started. Agents never run this; the owner adds --owner-run.", file=sys.stderr)
        return 2
    try:
        prepare(args.source, Path.home().resolve() / FOLDER)
    except (Refused, OSError, plistlib.InvalidFileException) as problem:
        print(f"prepare-test-copy: {problem}", file=sys.stderr)
        return 1
    print("The test copy is open: a second Orbit icon in the menu bar. Next: tools/acceptance-driver/README.md, First run.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
