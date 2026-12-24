"""Reasons not to start a live measurement: a clipboard manager, the wrong Orbit, battery, or a full disk.

It only looks. It quits, changes and deletes nothing, and an answer it can't read counts as a reason.
  python3 -IB scripts/day_guard.py one|none [the script's own options]
"one": exactly one Orbit runs, the one in /Applications. "none": no Orbit runs, a test copy included."""

import re
import shutil
import subprocess
import sys
from pathlib import Path


ORBIT = "/Applications/Orbit.app/Contents/MacOS/Orbit"
MIN_FREE_GB = 10
LOCKED = "the screen is locked, or that can't be seen. Orbit rests then, and the numbers would look better than they are"
# By app name. Every one of them can store the test clips and push real ones out. The second line catches
# names like Clipy, CopyClip, Paste and Pastebot. It can't know a manager whose name says nothing.
MANAGERS = re.compile(r"^(Maccy|Flycut|Jumpcut|Raycast|Alfred( \d+)?|LaunchBar|Unclutter|Yippy|Keyboard Maestro( Engine)?|BetterTouchTool|Copied|Copy '?Em.*)$"
                      r"|(?<!e)clip|paste", re.IGNORECASE)


def executables(run=subprocess.run):
    """The path of every running program, or None if they can't be read."""
    try:
        listed = run(["/bin/ps", "-axww", "-o", "comm="], capture_output=True, text=True)
    except OSError:
        return None
    paths = [line.strip() for line in listed.stdout.splitlines() if line.strip()]
    return paths if listed.returncode == 0 and paths else None


def managers(paths):
    """Names of running apps that keep a clipboard history, macOS's own programs left out."""
    names = {name for path in paths if not path.startswith("/System/")
             for name in re.findall(r"([^/]+)\.app/", path)}
    return sorted(name for name in names if MANAGERS.search(name))


def orbits(paths):
    return [path for path in paths if path.endswith("/Contents/MacOS/Orbit")]


def on_mains(run=subprocess.run):
    try:
        power = run(["/usr/bin/pmset", "-g", "batt"], capture_output=True, text=True)
    except OSError:
        return False
    return power.returncode == 0 and "'AC Power'" in (power.stdout.splitlines() or [""])[0]


def locked(run=subprocess.run):
    """Orbit stops looking at the clipboard while the screen is locked. An unreadable answer counts as locked."""
    try:
        root = run(["/usr/sbin/ioreg", "-n", "Root", "-d1"], capture_output=True, text=True)
    except OSError:
        return True
    return root.returncode != 0 or '"IOConsoleLocked" = No' not in root.stdout


def free_gb(folder=None):
    return shutil.disk_usage(folder or Path.home()).free / 1000**3


def reasons(orbit, battery_ok=False, run=subprocess.run, free=free_gb):
    found = []
    paths = executables(run)
    if paths is None:
        found.append("can't see which programs run")
    else:
        for name in managers(paths):
            found.append(f"{name} is running and would record the test clips. Quit it first")
        running = orbits(paths)
        if orbit == "none" and running:
            found.append("an Orbit is already running. Quit it from its menu first; if it shows no icon, in Activity Monitor")
        if orbit == "one" and running != [ORBIT]:
            found.append("exactly one Orbit has to run, the one in Applications, and no test copy")
    if not battery_ok and not on_mains(run):
        found.append("the Mac is not on mains power. Plug it in")
    if locked(run):
        found.append(LOCKED)
    if free() < MIN_FREE_GB:
        found.append(f"less than {MIN_FREE_GB} GB are free on the disk")
    return found


def main(arguments):
    if not arguments or arguments[0] not in ("one", "none"):
        print("usage: day_guard.py one|none [options of the script it guards]", file=sys.stderr)
        return 2
    # Without the start word the script itself says so and stops.
    if "--owner-run" not in arguments:
        return 0
    found = reasons(arguments[0], battery_ok="--allow-battery" in arguments)
    for reason in found:
        print(f"Refused, nothing was started: {reason}.", file=sys.stderr)
    return 2 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
