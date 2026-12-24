"""Measure one owner-run B03 clipboard burst and report shape-only JSON."""

import argparse
import orbit_work
import json
import math
import re
import subprocess
import tempfile
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
MIB = 1 << 20
SAMPLE_HZ = 8
MIN_SAMPLE_HZ = 4
SAMPLE_MARGIN_SECONDS = 10
IDLE_SECONDS = 60  # from here on Orbit looks at the clipboard only every 2 seconds
FOOTPRINT = re.compile(r"phys_footprint:\s*(\d+)\s*B")


def build_helper(directory):
    helper = directory / "burst-helper"
    synthetic = ROOT / "Packages/ClipCore/Sources/ClipCoreTestSupport/Synthetic.swift"
    subprocess.run(
        ["/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-O", "-module-cache-path", directory / "modules",
         ROOT / "scripts/burst-footprint.swift", synthetic, "-o", helper],
        check=True, stdout=subprocess.DEVNULL,
    )
    return helper


def read_samples(lines):
    timestamp = None
    for line in lines:
        if line.startswith("Time: "):
            if timestamp is not None:
                raise ValueError("footprint sample is missing phys_footprint")
            timestamp = datetime.fromisoformat(line[6:].strip()).timestamp()
        elif (match := FOOTPRINT.fullmatch(line.strip())) is not None:
            if timestamp is None:
                raise ValueError("footprint sample is missing its timestamp")
            yield timestamp, int(match[1])
            timestamp = None
    if timestamp is not None:
        raise ValueError("footprint sample is missing phys_footprint")


def summarize(samples, first_copy, last_copy, limits, b1_median_mib=None):
    # Allow one more copy interval for Orbit to ingest the final image.
    end = last_copy + 1
    before = [value for timestamp, value in samples if timestamp < first_copy]
    during = [(timestamp, value) for timestamp, value in samples if first_copy <= timestamp <= end]
    if not before or not during or samples[-1][0] < end or last_copy < first_copy:
        raise ValueError("footprint sampling does not cover the full burst")
    if any(right[0] <= left[0] for left, right in zip(samples, samples[1:])):
        raise ValueError("footprint timestamps are not strictly increasing")

    baseline = before[-1]
    peak = max(value for _, value in during)
    delta = peak - baseline
    b1_delta = None if b1_median_mib is None else peak / MIB - b1_median_mib
    boundaries = [first_copy, *(timestamp for timestamp, _ in during), end]
    max_gap = max(right - left for left, right in zip(boundaries, boundaries[1:]))
    observed_hz = len(during) / (end - first_copy)
    return {
        "baseline_mib": baseline / MIB,
        "peak_mib": peak / MIB,
        "peak_minus_baseline_mib": delta / MIB,
        "peak_limit_mib": limits["max"],
        "delta_limit_mib": limits["max_over_B1_median"],
        "peak_within_limit": peak <= limits["max"] * MIB,
        "pre_burst_delta_within_limit": delta <= limits["max_over_B1_median"] * MIB,
        "b1_median_mib": b1_median_mib,
        "peak_minus_b1_median_mib": b1_delta,
        "b1_median_delta_within_limit": None if b1_delta is None else b1_delta <= limits["max_over_B1_median"],
        "sample_count": len(during),
        "target_sample_hz": SAMPLE_HZ,
        "observed_sample_hz": observed_hz,
        "max_sample_gap_seconds": max_gap,
        "burst_sample_window_seconds": end - first_copy,
        "sampling_valid": observed_hz >= MIN_SAMPLE_HZ and max_gap <= 1 / MIN_SAMPLE_HZ,
    }


def installed_orbit_pid():
    match = subprocess.run(
        ["/usr/bin/pgrep", "-f", r"^/Applications/Orbit\.app/Contents/MacOS/Orbit( |$)"],
        capture_output=True, text=True,
    )
    pids = match.stdout.split()
    if match.returncode != 0 or len(pids) != 1 or not pids[0].isdecimal():
        raise ValueError("expected exactly one running /Applications/Orbit.app process")
    return pids[0]


@contextmanager
def running(command, **options):
    with subprocess.Popen(command, **options) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.kill()


def collect(pid, helper, images):
    command = ["/usr/bin/footprint", "-p", pid, "--format", "bytes", "--noCategories",
               "--sample", str(1 / SAMPLE_HZ), "--sample-duration", str(len(images) + SAMPLE_MARGIN_SECONDS)]
    with running(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) as sampler:
        stream = read_samples(sampler.stdout)
        first_sample = next(stream, None)
        if first_sample is None:
            raise ValueError("footprint could not sample the installed process before copying")

        copy = [helper, "copy", "--owner-run", *images]
        with running(copy, stdout=subprocess.PIPE, text=True) as copier:
            samples = [first_sample, *stream]
            if sampler.wait() != 0:
                raise ValueError("footprint sampling failed during the burst")
            output, _ = copier.communicate(timeout=10)
            if copier.returncode != 0:
                raise ValueError("the clipboard helper did not complete the burst")
    window = json.loads(output)
    if window["copies"] != len(images):
        raise ValueError("the clipboard helper did not copy the full workload")
    return samples, window


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False, description=__doc__)
    parser.add_argument("--owner-run", action="store_true", help="allow overwriting the general pasteboard")
    parser.add_argument("--b1-median-mib", type=float, help="measured loaded-fixture B1 median")
    args = parser.parse_args()
    if not args.owner_run:
        parser.error("the owner must pass --owner-run to replace the general pasteboard")
    if args.b1_median_mib is not None and (not math.isfinite(args.b1_median_mib) or args.b1_median_mib <= 0):
        parser.error("--b1-median-mib must be a positive finite number")

    try:
        orbit_work.begin("burst-footprint",
                         "B03 moves the pointer a little, replaces the live clipboard with synthetic PNGs and leaves the last one. Orbit must already run on a seeded store.")
        budgets = json.loads((ROOT / "bench/budgets.json").read_text(encoding="utf-8"))["budgets"]
        limits = budgets["B3_burst_peak_footprint_mb"]
        workload = ROOT / limits["workload"]
        generation = json.loads(workload.read_text(encoding="utf-8"))["generate"]
        batch = generation["images"][0]
        with tempfile.TemporaryDirectory(prefix="orbit-burst-") as scratch:
            directory = Path(scratch)
            helper = build_helper(directory)
            subprocess.run([helper, "generate", workload, directory], check=True, stdout=subprocess.DEVNULL)
            images = sorted(directory.glob("*.png"))
            if len(images) != batch["count"]:
                raise ValueError("the image generator did not produce the full workload")
            pid = installed_orbit_pid()
            orbit_work.require_fixture(pid)
            samples, window = collect(pid, helper, images)
        if not window.get("longestIdle", math.inf) < IDLE_SECONDS:
            raise ValueError("the pointer didn't move during the pictures, so Orbit looked too seldom")

        report = summarize(samples, window["firstCopy"], window["lastCopy"], limits, args.b1_median_mib)
        report["workload"] = {
            "copies": window["copies"], "seed": generation["seed"], "format": batch["format"],
            "width": batch["w"], "height": batch["h"], "target_seconds_between_copies": 1,
            "first_to_last_copy_seconds": window["lastCopy"] - window["firstCopy"],
            "longest_idle_seconds": window["longestIdle"],
        }
        print(json.dumps(report, indent=2, sort_keys=True))
        return 0 if report["sampling_valid"] else 1
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        parser.exit(1, f"burst-footprint: {exc}\n")


if __name__ == "__main__":
    raise SystemExit(main())
