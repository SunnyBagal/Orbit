"""Measure owner-run B11 pointer-moving/still CPU and active vs idle wakeups (DD-26)."""

import argparse
import orbit_work
import json
import math
import re
import select
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import burst_footprint
from burst_footprint import ROOT


ACTIVE_HID_MAX_SECONDS = 60.0
IDLE_HID_MIN_SECONDS = 60.0
IDLE_SETTLE_BUFFER_SECONDS = 2.0
DEFAULT_POINTER_HZ = 20.0
DEFAULT_IDLE_WAIT_TIMEOUT = 120.0
POLL_SLICE_SECONDS = 15.0
READY_TIMEOUT_SECONDS = 10.0

PS_TIME = re.compile(r"^(?:(\d+)-)?(?:(\d+):)?(\d+):(\d{2}(?:\.\d+)?)$")
TOP_HEADER = re.compile(r"^\s*PID\s+IDLEW\s*$")
TOP_ROW = re.compile(r"^\s*(\d+)\s+(\d+)\s*$")
HID_IDLE = re.compile(r'"HIDIdleTime"\s*=\s*(\d+)')
POWER_SOURCE = re.compile(r"Now drawing from '([^']+)'")


def parse_ps_cpu_seconds(output):
    lines = [line.strip() for line in output.splitlines() if line.strip()]
    if len(lines) != 1:
        raise ValueError("ps did not return one CPU time value")
    match = PS_TIME.fullmatch(lines[0])
    if not match:
        raise ValueError("ps returned an unrecognized CPU time format")
    days_s, hours_s, minutes_s, seconds_s = match.groups()
    days = int(days_s) if days_s is not None else 0
    hours = int(hours_s) if hours_s is not None else 0
    minutes = int(minutes_s)
    seconds = float(seconds_s)
    if hours >= 24 and days_s is not None:
        raise ValueError("ps CPU hours out of range")
    if minutes >= 60 and hours_s is not None:
        raise ValueError("ps CPU minutes out of range")
    if seconds >= 60.0 or not math.isfinite(seconds):
        raise ValueError("ps CPU seconds out of range")
    return days * 86400.0 + hours * 3600.0 + minutes * 60.0 + seconds


def parse_top_idlew(output, pid):
    lines = output.splitlines()
    header_indices = [idx for idx, line in enumerate(lines) if TOP_HEADER.match(line)]
    if len(header_indices) != 1:
        raise ValueError("top did not return one PID/IDLEW table header")
    rows = []
    for line in lines[header_indices[0] + 1 :]:
        if not line.strip():
            continue
        match = TOP_ROW.match(line)
        if not match:
            raise ValueError("top returned an unrecognized PID/IDLEW row")
        rows.append((match.group(1), int(match.group(2))))
    if len(rows) != 1 or rows[0][0] != str(pid):
        raise ValueError("top did not return one IDLEW value for Orbit")
    return rows[0][1]


def parse_hid_idle_seconds(output):
    matches = HID_IDLE.findall(output)
    if not matches:
        raise ValueError("ioreg did not return HIDIdleTime")
    unique = {int(value) for value in matches}
    if len(unique) != 1:
        raise ValueError("ioreg returned conflicting HIDIdleTime values")
    return unique.pop() / 1_000_000_000.0


def parse_power_source(output):
    first_line = output.splitlines()[0].strip() if output.splitlines() else ""
    match = POWER_SOURCE.search(first_line)
    return match.group(1) if match else "unknown"


def read_cpu_seconds(pid):
    result = subprocess.run(
        ["/bin/ps", "-o", "time=", "-p", str(pid)],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    return parse_ps_cpu_seconds(result.stdout)


def read_idle_wakeups(pid):
    result = subprocess.run(
        ["/usr/bin/top", "-l", "1", "-pid", str(pid), "-stats", "pid,idlew"],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    return parse_top_idlew(result.stdout, pid)


def read_hid_idle_seconds():
    result = subprocess.run(
        ["/usr/sbin/ioreg", "-c", "IOHIDSystem"],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    return parse_hid_idle_seconds(result.stdout)


def installed_orbit_pid():
    """The one running /Applications/Orbit.app, launched the ordinary way.

    A benchmark launch skips Workspace discovery and capture, so it would measure less work."""
    pid = burst_footprint.installed_orbit_pid()
    command = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "command="],
                             check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout
    if "-OrbitBench" in command or "-OrbitStoreDirectory" in command:
        raise ValueError("B11 needs an ordinary launch: quit this benchmark launch and open Orbit normally")
    return pid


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

    macos_version = capture("/usr/bin/sw_vers", "-productVersion")
    macos_build = capture("/usr/bin/sw_vers", "-buildVersion")
    macos = f"{macos_version} ({macos_build})" if macos_build else macos_version
    return {
        "machine": capture("/usr/sbin/sysctl", "-n", "hw.model"),
        "macos": macos,
        "power_source": power_source,
        "battery_allowed": bool(allow_battery),
    }


def build_pointer_helper(directory):
    helper = directory / "cpu-wakeups-driver"
    subprocess.run(
        [
            "/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-O",
            "-module-cache-path", str(directory / "modules"),
            str(ROOT / "scripts/cpu-wakeups.swift"), "-o", str(helper),
        ],
        check=True, stdout=subprocess.DEVNULL,
    )
    return helper


def wait_for_ready(proc, timeout=READY_TIMEOUT_SECONDS):
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("pointer driver did not become ready in time")
        if proc.poll() is not None:
            stderr = proc.stderr.read().strip() if proc.stderr else ""
            raise ValueError(stderr or "pointer driver exited before becoming ready")
        if hasattr(proc.stdout, "fileno"):
            try:
                ready, _, _ = select.select([proc.stdout], [], [], min(0.1, remaining))
            except (OSError, ValueError):
                ready = [proc.stdout]
            if not ready:
                continue
        line = proc.stdout.readline()
        if line.strip() == "READY":
            return
        if not line:
            time.sleep(min(0.05, max(0.0, deadline - time.monotonic())))


def measure_moving_phase(pid, duration_seconds, pointer_hz, helper_path):
    # Safety ceiling exceeds duration_seconds so Python controls the exact stop boundary.
    max_helper_seconds = duration_seconds + 30.0
    proc = subprocess.Popen(
        [str(helper_path), "--owner-run", str(pid), str(max_helper_seconds), str(pointer_hz)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        wait_for_ready(proc)
        time.sleep(0.5)
        if installed_orbit_pid() != pid:
            raise ValueError("Orbit changed processes before pointer-moving phase started")

        t0 = time.monotonic()
        cpu0 = read_cpu_seconds(pid)
        idlew0 = read_idle_wakeups(pid)
        hid_start = read_hid_idle_seconds()
        min_hid = hid_start
        max_hid = hid_start
        hid_samples = 1

        deadline = t0 + duration_seconds
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            time.sleep(min(POLL_SLICE_SECONDS, remaining))
            if proc.poll() is not None:
                stderr = proc.stderr.read().strip() if proc.stderr else ""
                raise ValueError(stderr or "pointer driver stopped early during moving phase")
            if installed_orbit_pid() != pid:
                raise ValueError("Orbit changed processes during pointer-moving phase")
            hid_now = read_hid_idle_seconds()
            min_hid = min(min_hid, hid_now)
            max_hid = max(max_hid, hid_now)
            hid_samples += 1

        t1 = time.monotonic()
        cpu1 = read_cpu_seconds(pid)
        idlew1 = read_idle_wakeups(pid)
        hid_end = read_hid_idle_seconds()
        min_hid = min(min_hid, hid_end)
        max_hid = max(max_hid, hid_end)
        hid_samples += 1
        if installed_orbit_pid() != pid:
            raise ValueError("Orbit changed processes at end of pointer-moving phase")
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)
        try:
            _, stderr = proc.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            _, stderr = proc.communicate()
            raise ValueError("pointer driver did not exit cleanly after SIGTERM")

    if proc.returncode != 0:
        raise ValueError(stderr.strip() or f"pointer driver failed with exit status {proc.returncode}")

    return build_phase_sample(
        elapsed_seconds=t1 - t0,
        cpu_start=cpu0,
        cpu_end=cpu1,
        idlew_start=idlew0,
        idlew_end=idlew1,
        hid_start=hid_start,
        hid_end=hid_end,
        hid_min=min_hid,
        hid_max=max_hid,
        hid_samples=hid_samples,
        hid_reset_detected=False,
    )


def wait_for_idle_threshold(pid, timeout_seconds):
    target = IDLE_HID_MIN_SECONDS + IDLE_SETTLE_BUFFER_SECONDS
    deadline = time.monotonic() + timeout_seconds
    while True:
        if installed_orbit_pid() != pid:
            raise ValueError("Orbit changed processes while waiting for HID idle threshold")
        hid = read_hid_idle_seconds()
        if hid >= target:
            return hid
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError(
                f"HIDIdleTime did not reach {target:.0f} s within {timeout_seconds:.0f} s "
                f"(last reading {hid:.1f} s; leave keyboard and pointer untouched)"
            )
        time.sleep(min(2.0, remaining))


def measure_still_phase(pid, duration_seconds, idle_wait_timeout):
    hid_start = wait_for_idle_threshold(pid, idle_wait_timeout)
    t0 = time.monotonic()
    cpu0 = read_cpu_seconds(pid)
    idlew0 = read_idle_wakeups(pid)

    min_hid = hid_start
    max_hid = hid_start
    prev_hid = hid_start
    hid_samples = 1
    hid_reset_detected = False

    deadline = t0 + duration_seconds
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        time.sleep(min(POLL_SLICE_SECONDS, remaining))
        if installed_orbit_pid() != pid:
            raise ValueError("Orbit changed processes during pointer-still phase")
        hid_now = read_hid_idle_seconds()
        if hid_now < prev_hid - 1.0 or hid_now < IDLE_HID_MIN_SECONDS:
            hid_reset_detected = True
        min_hid = min(min_hid, hid_now)
        max_hid = max(max_hid, hid_now)
        prev_hid = hid_now
        hid_samples += 1

    t1 = time.monotonic()
    cpu1 = read_cpu_seconds(pid)
    idlew1 = read_idle_wakeups(pid)
    hid_end = read_hid_idle_seconds()
    if hid_end < prev_hid - 1.0 or hid_end < IDLE_HID_MIN_SECONDS:
        hid_reset_detected = True
    min_hid = min(min_hid, hid_end)
    max_hid = max(max_hid, hid_end)
    hid_samples += 1
    if installed_orbit_pid() != pid:
        raise ValueError("Orbit changed processes at end of pointer-still phase")

    return build_phase_sample(
        elapsed_seconds=t1 - t0,
        cpu_start=cpu0,
        cpu_end=cpu1,
        idlew_start=idlew0,
        idlew_end=idlew1,
        hid_start=hid_start,
        hid_end=hid_end,
        hid_min=min_hid,
        hid_max=max_hid,
        hid_samples=hid_samples,
        hid_reset_detected=hid_reset_detected,
    )


def build_phase_sample(
    elapsed_seconds,
    cpu_start,
    cpu_end,
    idlew_start,
    idlew_end,
    hid_start,
    hid_end,
    hid_min,
    hid_max,
    hid_samples,
    hid_reset_detected,
):
    if elapsed_seconds <= 0 or not math.isfinite(elapsed_seconds):
        raise ValueError("elapsed window duration must be positive")
    cpu_delta = cpu_end - cpu_start
    if cpu_delta < 0 or not math.isfinite(cpu_delta):
        raise ValueError("CPU time counter moved backwards")
    idlew_delta = idlew_end - idlew_start
    if idlew_delta < 0:
        raise ValueError("idle wakeup counter moved backwards")
    return {
        "elapsed_seconds": round(elapsed_seconds, 3),
        "cpu_delta_seconds": round(cpu_delta, 4),
        "cpu_percent": round((cpu_delta / elapsed_seconds) * 100.0, 4),
        "idlew_delta": idlew_delta,
        "wakeups_per_sec": round(idlew_delta / elapsed_seconds, 4),
        "hid_idle_start_seconds": round(hid_start, 2),
        "hid_idle_end_seconds": round(hid_end, 2),
        "hid_idle_min_seconds": round(hid_min, 2),
        "hid_idle_max_seconds": round(hid_max, 2),
        "hid_samples": hid_samples,
        "hid_reset_detected": bool(hid_reset_detected),
    }


def evaluate_b11(moving, still, budgets, power_source):
    cpu_limits = budgets["B11_idle_cpu_percent"]
    wkup_limits = budgets["B11_wakeups_per_sec"]
    required_seconds = float(cpu_limits["minutes"]) * 60.0

    moving_eval = None
    if moving is not None:
        cpu_ok = moving["cpu_percent"] <= cpu_limits["pointer_moving_max"]
        wkup_ok = moving["wakeups_per_sec"] <= wkup_limits["active_max"]
        hid_valid = moving["hid_idle_max_seconds"] < ACTIVE_HID_MAX_SECONDS
        full_duration = moving["elapsed_seconds"] >= required_seconds - 1.0
        moving_eval = {
            **moving,
            "cpu_limit_percent": cpu_limits["pointer_moving_max"],
            "cpu_within_limit": cpu_ok,
            "wakeups_limit_per_sec": wkup_limits["active_max"],
            "wakeups_within_limit": wkup_ok,
            "hid_valid": hid_valid,
            "full_duration": full_duration,
        }

    still_eval = None
    if still is not None:
        cpu_ok = still["cpu_percent"] <= cpu_limits["pointer_still_max"]
        wkup_ok = still["wakeups_per_sec"] <= wkup_limits["idle_max"]
        hid_valid = (
            still["hid_idle_start_seconds"] >= IDLE_HID_MIN_SECONDS
            and still["hid_idle_min_seconds"] >= IDLE_HID_MIN_SECONDS
            and not still["hid_reset_detected"]
        )
        full_duration = still["elapsed_seconds"] >= required_seconds - 1.0
        still_eval = {
            **still,
            "cpu_limit_percent": cpu_limits["pointer_still_max"],
            "cpu_within_limit": cpu_ok,
            "wakeups_limit_per_sec": wkup_limits["idle_max"],
            "wakeups_within_limit": wkup_ok,
            "hid_valid": hid_valid,
            "full_duration": full_duration,
        }

    phases = [p for p in (moving_eval, still_eval) if p is not None]
    if not phases:
        raise ValueError("at least one phase must be measured")

    any_over = any((not p["cpu_within_limit"]) or (not p["wakeups_within_limit"]) for p in phases)
    any_invalid_hid = any(not p["hid_valid"] for p in phases)
    both_measured = moving_eval is not None and still_eval is not None
    all_full_duration = all(p["full_duration"] for p in phases)
    on_ac = power_source == "AC Power"

    if any_over:
        status = "over"
    elif any_invalid_hid:
        status = "invalid_hid"
    elif not (both_measured and all_full_duration and on_ac):
        status = "incomplete"
    else:
        status = "within"

    return {
        "B11": {
            "required_duration_seconds": int(required_seconds),
            "on_ac_power": on_ac,
            "both_phases_measured": both_measured,
            "all_full_duration": all_full_duration,
            "pointer_moving": moving_eval,
            "pointer_still": still_eval,
            "status": status,
            "passed": status == "within",
        }
    }


def main():
    budgets = json.loads((ROOT / "bench/budgets.json").read_text(encoding="utf-8"))["budgets"]
    default_seconds = float(budgets["B11_idle_cpu_percent"]["minutes"]) * 60.0

    parser = argparse.ArgumentParser(allow_abbrev=False, prog="cpu-wakeups.sh", description=__doc__)
    parser.add_argument("--owner-run", action="store_true", help="allow driving the pointer and measuring live Orbit")
    parser.add_argument("--phase", choices=["both", "moving", "still"], default="both",
                        help="which B11 window(s) to measure (default: both)")
    parser.add_argument("--seconds", type=float, default=default_seconds,
                        help=f"window length per phase in seconds (default: {int(default_seconds)} from budgets.json)")
    parser.add_argument("--pointer-hz", type=float, default=DEFAULT_POINTER_HZ,
                        help=f"pointer motion rate during moving phase (default: {int(DEFAULT_POINTER_HZ)} Hz)")
    parser.add_argument("--idle-wait-timeout", type=float, default=DEFAULT_IDLE_WAIT_TIMEOUT,
                        help=f"max seconds to wait for HIDIdleTime >= 60 s (default: {int(DEFAULT_IDLE_WAIT_TIMEOUT)})")
    parser.add_argument("--allow-battery", action="store_true",
                        help="allow running on battery (recorded; never produces a passing gate verdict)")
    args = parser.parse_args()

    if not args.owner_run:
        parser.error("the owner must pass --owner-run to drive the pointer and measure Orbit")
    if not math.isfinite(args.seconds) or args.seconds <= 0:
        parser.error("--seconds must be a positive finite number")
    if not math.isfinite(args.pointer_hz) or not (1.0 <= args.pointer_hz <= 60.0):
        parser.error("--pointer-hz must be between 1 and 60")
    if not math.isfinite(args.idle_wait_timeout) or args.idle_wait_timeout <= 0:
        parser.error("--idle-wait-timeout must be a positive finite number")

    try:
        orbit_work.begin("cpu-wakeups",
                         "B11 moves the real pointer and measures the running Orbit. No launch, quit or clipboard write.")
        power_source = read_power_source()
        if power_source != "AC Power" and not args.allow_battery:
            raise ValueError(
                f"AC power is required for comparable B11 runs (current: {power_source}); "
                "plug in AC or pass --allow-battery"
            )
        pid = installed_orbit_pid()
        moving = None
        still = None

        if args.phase in ("both", "moving"):
            with tempfile.TemporaryDirectory(prefix="orbit-b11-") as temporary:
                helper = build_pointer_helper(Path(temporary))
                print(
                    f"Phase 1 (pointer-moving / active): {args.seconds:.0f} s at {args.pointer_hz:.0f} Hz.",
                    file=sys.stderr, flush=True,
                )
                moving = measure_moving_phase(pid, args.seconds, args.pointer_hz, helper)

        if args.phase in ("both", "still"):
            print(
                f"Phase 2 (pointer-still / idle): waiting for HIDIdleTime >= "
                f"{IDLE_HID_MIN_SECONDS + IDLE_SETTLE_BUFFER_SECONDS:.0f} s, then measuring {args.seconds:.0f} s.",
                file=sys.stderr, flush=True,
            )
            still = measure_still_phase(pid, args.seconds, args.idle_wait_timeout)

        report = evaluate_b11(moving, still, budgets, power_source)
        report["environment"] = collect_environment(power_source, args.allow_battery)
        print(json.dumps(report, indent=2, sort_keys=True))
        sys.exit(0 if report["B11"]["passed"] else 1)
    except subprocess.CalledProcessError:
        parser.exit(2, "cpu-wakeups: a measurement or pointer-driver command failed\n")
    except (OSError, ValueError, KeyError) as exc:
        parser.exit(2, f"cpu-wakeups: {exc}\n")


if __name__ == "__main__":
    main()
