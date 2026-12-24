"""Compare Orbit idle phys_footprint at 1,000 vs 100,000 rows (B10, interleaved A/B)."""

import argparse
import orbit_work
from contextlib import closing
import json
import math
from pathlib import Path
import re
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time

from burst_footprint import FOOTPRINT, MIB, ROOT


APP = Path("/Applications/Orbit.app")
DEFAULT_RUNS = 5
MIN_GATE_RUNS = 5
DEFAULT_IDLE_SECONDS = 120.0
MIN_GATE_IDLE_SECONDS = 120.0
SINGLE_RUN_OVERAGE_FACTOR = 1.10
POWER_SOURCE = re.compile(r"Now drawing from '([^']+)'")


class ScaleCheckError(Exception):
    pass


def parse_footprint_bytes(output):
    matches = [m for line in output.splitlines() if (m := FOOTPRINT.fullmatch(line.strip()))]
    if len(matches) != 1:
        raise ScaleCheckError("footprint did not return one phys_footprint measurement")
    return int(matches[0][1])


def parse_power_source(output):
    first_line = output.splitlines()[0].strip() if output.splitlines() else ""
    match = POWER_SOURCE.search(first_line)
    return match.group(1) if match else "unknown"


def read_power_source():
    result = subprocess.run(
        ["/usr/bin/pmset", "-g", "batt"],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    return parse_power_source(result.stdout)


def collect_environment(power_source, allow_battery):
    def capture(*command):
        try:
            return subprocess.run(
                command, check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True
            ).stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            return ""

    version = capture("/usr/bin/sw_vers", "-productVersion")
    build = capture("/usr/bin/sw_vers", "-buildVersion")
    macos = f"{version} ({build})" if build else version
    return {
        "machine": capture("/usr/sbin/sysctl", "-n", "hw.model"),
        "macos": macos,
        "power_source": power_source,
        "battery_allowed": bool(allow_battery),
    }


def verify_installed_executable():
    result = subprocess.run(
        [
            "/usr/bin/codesign", "--verify", "--strict",
            '-R=anchor apple generic and identifier "com.sunnybagal.orbit"',
            str(APP),
        ],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if result.returncode != 0:
        raise ScaleCheckError("a signed /Applications/Orbit.app is required")
    executable = APP / "Contents/MacOS/Orbit"
    if not executable.is_file():
        raise ScaleCheckError("Orbit executable not found inside /Applications/Orbit.app")
    return executable


def ensure_no_orbit_running():
    result = subprocess.run(
        ["/usr/bin/pgrep", "-x", "Orbit"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    if result.returncode == 0:
        raise ScaleCheckError("quit any running Orbit instance before running B10 scale trials")
    if result.returncode not in (0, 1):
        raise ScaleCheckError("could not check whether Orbit is running")


def count_store_items_readonly(store_dir):
    database = Path(store_dir) / "orbit.sqlite"
    if not database.is_file():
        raise ScaleCheckError("seeded store is missing orbit.sqlite")
    # mode=ro first in the query per CLAUDE.md.
    uri = database.as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True, timeout=1.0)) as conn:
        conn.execute("PRAGMA query_only = ON")
        row = conn.execute("SELECT COUNT(*) FROM item").fetchone()
    if not row:
        raise ScaleCheckError("could not read item count from seeded store")
    return int(row[0])


def seed_store(store_dir, scale_rows):
    cmd = [str(ROOT / "scripts/bench-seed.sh"), "--db", str(store_dir)]
    if scale_rows is not None:
        cmd += ["--scale", str(int(scale_rows))]
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL)
    count = count_store_items_readonly(store_dir)
    if count != scale_rows:
        raise ScaleCheckError(f"seeded store has {count} items, expected {scale_rows}")
    return count


def measure_launch_footprint_bytes(executable, store_dir, idle_seconds):
    ensure_no_orbit_running()
    proc = subprocess.Popen(
        [str(executable), "-OrbitBenchHooks", "YES", "-OrbitStoreDirectory", str(store_dir)],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    try:
        deadline = time.monotonic() + idle_seconds
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            if proc.poll() is not None:
                raise ScaleCheckError(f"Orbit exited early during idle settle (status {proc.returncode})")
            time.sleep(min(2.0, remaining))
        if proc.poll() is not None:
            raise ScaleCheckError(f"Orbit exited before footprint sample (status {proc.returncode})")
        orbit_work.require_open_history(proc.pid, Path(store_dir))
        fp = subprocess.run(
            ["/usr/bin/footprint", "-p", str(proc.pid), "--format", "bytes", "--noCategories"],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        return parse_footprint_bytes(fp.stdout)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)


def summarize_mib(byte_values):
    mibs = [round(b / MIB, 3) for b in byte_values]
    return {
        "n": len(mibs),
        "median_mib": round(statistics.median(mibs), 3),
        "min_mib": min(mibs),
        "max_mib": max(mibs),
        "runs_mib": mibs,
    }


def evaluate_b10(small_bytes, large_bytes, budgets, idle_seconds, power_source):
    if not small_bytes or len(small_bytes) != len(large_bytes):
        raise ScaleCheckError("equal non-empty sample counts are required for both scales")
    b10 = budgets["B10_scale_footprint_delta_mb"]
    b01 = budgets["B1_idle_footprint_mb"]
    small_rows, large_rows = b10["rows"]
    delta_limit = float(b10["max"])
    single_run_delta_limit = round(delta_limit * SINGLE_RUN_OVERAGE_FACTOR, 4)
    b01_limit = float(b01["max"])

    small_summary = summarize_mib(small_bytes)
    large_summary = summarize_mib(large_bytes)
    paired_deltas = [round((large - small) / MIB, 3) for small, large in zip(small_bytes, large_bytes)]
    median_delta = round(large_summary["median_mib"] - small_summary["median_mib"], 3)
    max_paired_delta = max(paired_deltas)

    median_within = median_delta <= delta_limit
    # Single-run tolerance from budgets.json _pass_rule: no single paired delta > 10% over limit.
    single_runs_within = max_paired_delta <= single_run_delta_limit
    enough_runs = len(small_bytes) >= MIN_GATE_RUNS
    full_idle = idle_seconds >= MIN_GATE_IDLE_SECONDS
    on_ac = power_source == "AC Power"

    if not median_within or not single_runs_within:
        status = "over"
    elif not (enough_runs and full_idle and on_ac):
        status = "incomplete"
    else:
        status = "within"

    return {
        "B10": {
            "rows": [small_rows, large_rows],
            "runs_per_scale": len(small_bytes),
            "min_gate_runs": MIN_GATE_RUNS,
            "idle_seconds": idle_seconds,
            "on_ac_power": on_ac,
            "small_scale": small_summary,
            "large_scale": large_summary,
            "paired_deltas_mib": paired_deltas,
            "median_delta_mib": median_delta,
            "max_paired_delta_mib": max_paired_delta,
            "delta_limit_mib": delta_limit,
            "single_run_delta_limit_mib": single_run_delta_limit,
            "median_within_limit": median_within,
            "single_runs_within_limit": single_runs_within,
            "b01_idle_limit_mib": b01_limit,
            "small_median_within_b01": small_summary["median_mib"] <= b01_limit,
            "large_median_within_b01": large_summary["median_mib"] <= b01_limit,
            "status": status,
            "passed": status == "within",
        }
    }


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False, prog="scale-footprint.sh", description=__doc__)
    parser.add_argument("--owner-run", action="store_true", help="allow launching /Applications/Orbit.app")
    parser.add_argument("--runs", type=int, default=DEFAULT_RUNS,
                        help=f"interleaved fresh launches per scale (default: {DEFAULT_RUNS}, gate min: {MIN_GATE_RUNS})")
    parser.add_argument("--idle-seconds", type=float, default=DEFAULT_IDLE_SECONDS,
                        help=f"idle settle seconds per launch (default: {int(DEFAULT_IDLE_SECONDS)})")
    parser.add_argument("--allow-battery", action="store_true",
                        help="allow running on battery (recorded; never produces a passing gate verdict)")
    args = parser.parse_args()

    if not args.owner_run:
        parser.error("the owner must pass --owner-run to launch /Applications/Orbit.app")
    if args.runs <= 0 or args.runs > 50:
        parser.error("--runs must be between 1 and 50")
    if not math.isfinite(args.idle_seconds) or args.idle_seconds <= 0:
        parser.error("--idle-seconds must be a positive finite number")

    try:
        orbit_work.begin("scale-footprint",
                         "B10 starts and stops signed bench Orbit children on synthetic stores. Normal idle status item and clipboard monitoring remain active.")
        budgets = json.loads((ROOT / "bench/budgets.json").read_text(encoding="utf-8"))["budgets"]
        small_rows, large_rows = budgets["B10_scale_footprint_delta_mb"]["rows"]
        power_source = read_power_source()
        if power_source != "AC Power" and not args.allow_battery:
            raise ScaleCheckError(
                f"AC power is required for comparable B10 runs (current: {power_source}); "
                "plug in AC or pass --allow-battery"
            )
        executable = verify_installed_executable()
        ensure_no_orbit_running()

        small_bytes = []
        large_bytes = []
        with tempfile.TemporaryDirectory(prefix="orbit-b10-") as temporary:
            root = Path(temporary).resolve()
            store_small = root / f"store-{small_rows}"
            store_large = root / f"store-{large_rows}"
            print(f"Seeding {small_rows}-row synthetic store...", file=sys.stderr, flush=True)
            seed_store(store_small, small_rows)
            print(f"Seeding {large_rows}-row synthetic store...", file=sys.stderr, flush=True)
            seed_store(store_large, large_rows)

            # Interleaved A/B launches cancel drift across rounds.
            for idx in range(1, args.runs + 1):
                print(f"Round {idx}/{args.runs}: {small_rows} rows ({args.idle_seconds:.0f} s idle)...",
                      file=sys.stderr, flush=True)
                small_bytes.append(measure_launch_footprint_bytes(executable, store_small, args.idle_seconds))
                print(f"Round {idx}/{args.runs}: {large_rows} rows ({args.idle_seconds:.0f} s idle)...",
                      file=sys.stderr, flush=True)
                large_bytes.append(measure_launch_footprint_bytes(executable, store_large, args.idle_seconds))

        report = evaluate_b10(small_bytes, large_bytes, budgets, args.idle_seconds, power_source)
        report["environment"] = collect_environment(power_source, args.allow_battery)
        print(json.dumps(report, indent=2, sort_keys=True))
        sys.exit(0 if report["B10"]["passed"] else 1)
    except subprocess.CalledProcessError:
        parser.exit(2, "scale-footprint: a seeding or measurement command failed\n")
    except (ScaleCheckError, OSError, ValueError, KeyError, sqlite3.Error) as exc:
        parser.exit(2, f"scale-footprint: {exc}\n")


if __name__ == "__main__":
    main()
