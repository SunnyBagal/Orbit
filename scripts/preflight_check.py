"""Read-only, shape-only preflight before docs/owner-runbook.md.

Checks the installed app, power source, the running Orbit process, the data folder's
privacy metadata and the mem-gate issue 124 placeholder. It never opens the database
or anything else inside the data folder, never prints clipboard content or absolute
home paths, and never looks at Maccy. Exit 0 when no check fails (warnings allowed),
1 when any check fails.
"""

import argparse
import json
import os
import plistlib
import re
import stat
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
APP = Path("/Applications/Orbit.app")
BUNDLE_ID = "com.sunnybagal.orbit"
DATA_LABEL = "~/Library/Application Support/Orbit"
MEM_GATE = ROOT / "scripts/mem-gate.sh"
MEM_GATE_PLACEHOLDER = "full mode: fixture seeding not implemented yet"

PASS, WARN, FAIL = "pass", "warn", "fail"


def result(check, status, detail):
    return {"check": check, "status": status, "detail": detail}


def run(command):
    """Run a read-only command; a missing tool reads as a failed command."""
    try:
        return subprocess.run(command, capture_output=True, text=True)
    except OSError:
        return subprocess.CompletedProcess(command, 127, "", "")


def check_app(app=APP, run=run):
    if not app.is_dir():
        return [result("app_installed", FAIL, f"{app} is missing")]
    checks = [result("app_installed", PASS, f"{app} is present")]

    signed = run(["/usr/bin/codesign", "--verify", "--strict", str(app)]).returncode == 0
    checks.append(result("app_signature", PASS if signed else FAIL,
                         "codesign --verify --strict passed" if signed else "codesign --verify --strict failed"))

    try:
        with (app / "Contents/Info.plist").open("rb") as file:
            info = plistlib.load(file)
    except (OSError, plistlib.InvalidFileException, ValueError):
        info = None
    if not isinstance(info, dict):
        checks.append(result("bundle_id", FAIL, "Info.plist is missing or unreadable"))
        checks.append(result("retention_check_key", FAIL, "Info.plist is missing or unreadable"))
        return checks

    bundle_ok = info.get("CFBundleIdentifier") == BUNDLE_ID
    checks.append(result("bundle_id", PASS if bundle_ok else FAIL,
                         f"bundle ID is {BUNDLE_ID}" if bundle_ok else f"bundle ID is not {BUNDLE_ID}"))
    retention_ok = info.get("OrbitSupportsRetentionCheck") is True
    checks.append(result("retention_check_key", PASS if retention_ok else FAIL,
                         "OrbitSupportsRetentionCheck is true" if retention_ok
                         else "OrbitSupportsRetentionCheck is missing or not true"))
    return checks


def check_power(run=run):
    output = run(["/usr/bin/pmset", "-g", "batt"])
    first = output.stdout.splitlines()[0] if output.returncode == 0 and output.stdout else ""
    match = re.search(r"'([^']+)'", first)
    if not match:
        return result("power", FAIL, "could not read the power source from pmset")
    source = match[1]
    if source == "AC Power":
        return result("power", PASS, "on AC Power")
    return result("power", FAIL, f"on {source}; mem-gate.sh needs AC unless --allow-battery is passed")


def check_process(app=APP, run=run):
    found = run(["/usr/bin/pgrep", "-x", "Orbit"])
    pids = found.stdout.split() if found.returncode == 0 else []
    if not pids:
        return result("orbit_running", FAIL, "Orbit is not running; open /Applications/Orbit.app")
    if len(pids) != 1 or not pids[0].isdecimal():
        return result("orbit_running", FAIL, f"{len(pids)} Orbit processes are running; expected 1")
    executable = run(["/bin/ps", "-o", "comm=", "-p", pids[0]]).stdout.strip()
    if executable != str(app / "Contents/MacOS/Orbit"):
        return result("orbit_running", FAIL, f"Orbit (pid {pids[0]}) is not running from {app}")
    return result("orbit_running", PASS, f"Orbit (pid {pids[0]}) is running from {app}")


def check_data_folder(folder=None, run=run):
    folder = folder or Path.home() / "Library/Application Support/Orbit"
    try:
        info = os.lstat(folder)
    except FileNotFoundError:
        return [result("data_folder", FAIL, f"{DATA_LABEL} is missing; launch Orbit once")]
    except OSError:
        return [result("data_folder", FAIL, f"{DATA_LABEL} could not be read")]
    if not stat.S_ISDIR(info.st_mode):
        return [result("data_folder", FAIL, f"{DATA_LABEL} is not a real directory")]

    mode = stat.S_IMODE(info.st_mode)
    checks = [result("data_folder", PASS if mode == 0o700 else FAIL,
                     f"{DATA_LABEL} has mode {mode:04o}" + ("" if mode == 0o700 else ", expected 0700"))]

    # lexists reads directory metadata only; the marker file is never opened.
    indexed = os.path.lexists(folder / ".metadata_never_index")
    checks.append(result("spotlight_marker", PASS if indexed else FAIL,
                         ".metadata_never_index is present" if indexed else ".metadata_never_index is missing"))

    output = run(["/usr/bin/tmutil", "isexcluded", str(folder)])
    status = output.stdout.split(maxsplit=1)[0] if output.returncode == 0 and output.stdout.split() else ""
    if status == "[Excluded]":
        checks.append(result("time_machine", PASS, f"{DATA_LABEL} is excluded from Time Machine"))
    elif status == "[Included]":
        checks.append(result("time_machine", WARN,
                             f"{DATA_LABEL} is included in Time Machine; expected unless the "
                             "Settings switch was turned off"))
    else:
        checks.append(result("time_machine", FAIL, "could not read the Time Machine exclusion"))
    return checks


def check_mem_gate(path=MEM_GATE):
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return result("mem_gate_issue_124", FAIL, "scripts/mem-gate.sh could not be read")
    if MEM_GATE_PLACEHOLDER in text:
        return result("mem_gate_issue_124", WARN,
                      "mem-gate.sh still has the issue 124 placeholder; --mode full exits 1 until "
                      "the owner applies the edit (runbook step 3B); --mode shell works")
    return result("mem_gate_issue_124", PASS, "mem-gate.sh no longer has the issue 124 placeholder")


def collect():
    return [*check_app(), check_power(), check_process(), *check_data_folder(), check_mem_gate()]


def report(checks):
    return {"ready": all(check["status"] != FAIL for check in checks), "checks": checks}


def render(summary):
    width = max(len(check["check"]) for check in summary["checks"])
    lines = [f"{check['status'].upper():4}  {check['check']:{width}}  {check['detail']}" for check in summary["checks"]]
    failed = sum(check["status"] == FAIL for check in summary["checks"])
    warned = sum(check["status"] == WARN for check in summary["checks"])
    lines.append("")
    lines.append(f"Ready ({warned} warning(s))." if summary["ready"]
                 else f"Not ready: {failed} check(s) failed, {warned} warning(s).")
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(prog="preflight-check.sh", description=__doc__.splitlines()[0])
    parser.add_argument("--json", action="store_true", help="print the checks as JSON")
    args = parser.parse_args(argv)
    summary = report(collect())
    print(json.dumps(summary, indent=2) if args.json else render(summary))
    return 0 if summary["ready"] else 1


if __name__ == "__main__":
    sys.exit(main())
