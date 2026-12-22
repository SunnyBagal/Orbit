"""Exercise the installed Orbit for B02 and report B02/B12 as shape-only JSON."""

import argparse
import orbit_work
import json
import math
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from burst_footprint import FOOTPRINT, MIB, ROOT, installed_orbit_pid


CYCLES_PER_MODE = 25
SETTLE_SECONDS = 90
LEAK_SUMMARY = re.compile(
    r"Process (\d+): (\d+(?:,\d{3})*) leaks? for (\d+(?:,\d{3})*) total leaked bytes?\."
)


def parse_footprint(output):
    matches = [match for line in output.splitlines() if (match := FOOTPRINT.fullmatch(line.strip()))]
    if len(matches) != 1:
        raise ValueError("footprint did not return one phys_footprint measurement")
    return int(matches[0][1])


def parse_leaks(output, pid, status):
    matches = [match for line in output.splitlines() if (match := LEAK_SUMMARY.fullmatch(line.strip()))]
    if status not in (0, 1) or len(matches) != 1 or matches[0][1] != pid:
        raise ValueError("leaks did not return one valid summary for Orbit")
    count, total = (int(value.replace(",", "")) for value in matches[0].groups()[1:])
    if status != int(count > 0) or bool(count) != bool(total):
        raise ValueError("leaks returned inconsistent totals or exit status")
    return count, total


def summarize(footprint_bytes, leaks, budgets, b1_median):
    b02 = budgets["B2_after_use_footprint_mb"]
    measured_mib = footprint_bytes / MIB
    absolute = footprint_bytes <= b02["max"] * MIB
    delta = None if b1_median is None else measured_mib - b1_median
    relative = None if delta is None else delta <= b02["max_over_B1_median"]
    if not absolute or relative is False:
        status = "over"
    elif relative is None:
        status = "b1_median_missing"
    else:
        status = "within"
    max_app_leaks = budgets["B12_leaks_in_app_code"]["max"]
    count, total = leaks
    return {
        "B02": {
            "settle_seconds": SETTLE_SECONDS,
            "after_use_footprint_mib": measured_mib,
            "absolute_limit_mib": b02["max"],
            "absolute_within_limit": absolute,
            "b1_median_mib": b1_median,
            "above_b1_mib": delta,
            "above_b1_limit_mib": b02["max_over_B1_median"],
            "b1_relative_within_limit": relative,
            "status": status,
        },
        "B12": {
            "leak_count": count,
            "total_leaked_bytes": total,
            "max_app_code_leaks": max_app_leaks,
            # Process totals cannot attribute nonzero leaks to Orbit code.
            "status": "within" if count <= max_app_leaks else "needs_attribution",
        },
    }


def exit_status(report):
    """0 only when both are within budget: over, a missing B1 median and unattributed leaks are not a pass."""
    return 0 if all(report[key]["status"] == "within" for key in ("B02", "B12")) else 1


def run_workload(pid):
    orbit_work.require_fixture(pid)
    # Compile the acceptance driver's pure panel geometry read-only. Its input harness
    # is private to the acceptance executable, so the benchmark has its own small driver.
    geometry = ROOT / "tools/acceptance-driver/Sources/DriverCore/Geometry.swift"
    with tempfile.TemporaryDirectory(prefix="orbit-churn-") as temporary:
        directory = Path(temporary)
        helper = directory / "churn"
        subprocess.run(
            ["/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-O", "-module-cache-path", directory / "modules",
             ROOT / "scripts/churn-leaks.swift", geometry, "-o", helper],
            check=True, stdout=subprocess.DEVNULL,
        )
        subprocess.run([helper, "--owner-run", pid, str(CYCLES_PER_MODE)], check=True, stdout=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False, prog="churn-leaks.sh", description=__doc__)
    parser.add_argument("--owner-run", action="store_true", help="allow driving the keyboard and pointer")
    parser.add_argument("--b1-median-mib", type=float, help="measured loaded-fixture B1 median")
    args = parser.parse_args()
    if not args.owner_run:
        parser.error("the owner must pass --owner-run to drive the keyboard and pointer")
    if args.b1_median_mib is not None and (not math.isfinite(args.b1_median_mib) or args.b1_median_mib <= 0):
        parser.error("--b1-median-mib must be a positive finite number")

    try:
        orbit_work.begin("churn-leaks",
                         "B02/B12 opens and closes the running Orbit panels using real keyboard, pointer and scroll input on a seeded store.")
        budgets = json.loads((ROOT / "bench/budgets.json").read_text(encoding="utf-8"))["budgets"]
        pid = installed_orbit_pid()
        run_workload(pid)
        print(f"Panels closed. Settling for {SETTLE_SECONDS} seconds.", file=sys.stderr, flush=True)
        time.sleep(SETTLE_SECONDS)
        if installed_orbit_pid() != pid:
            raise ValueError("Orbit changed processes during the run")

        footprint = subprocess.run(
            ["/usr/bin/footprint", "-p", pid, "--format", "bytes", "--noCategories"],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        footprint_bytes = parse_footprint(footprint.stdout)
        leaks = subprocess.run(
            ["/usr/bin/leaks", "--quiet", "--noContent", "--nostacks", pid],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        counts = parse_leaks(leaks.stdout, pid, leaks.returncode)
        report = summarize(footprint_bytes, counts, budgets, args.b1_median_mib)
        report["workload"] = {
            "hotkey_cycles": CYCLES_PER_MODE, "hover_cycles": CYCLES_PER_MODE,
            "scrolls_per_panel": 2 * CYCLES_PER_MODE,
        }
        print(json.dumps(report, indent=2, sort_keys=True))
        return exit_status(report)
    except subprocess.CalledProcessError:
        parser.exit(2, "churn-leaks: the workload or measurement command failed\n")
    except (OSError, ValueError, KeyError) as exc:
        parser.exit(2, f"churn-leaks: {exc}\n")


if __name__ == "__main__":
    sys.exit(main())
