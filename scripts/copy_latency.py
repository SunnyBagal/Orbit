"""Measure owner-run B09 copy-to-visible latency against a disposable synthetic store."""

import argparse
import orbit_work
from contextlib import closing
import json
import math
from pathlib import Path
import random
import re
import select
import sqlite3
import subprocess
import sys
import tempfile
import time

from burst_footprint import ROOT, installed_orbit_pid


ACTIVE_HID_MAX_SECONDS = 60.0
DEFAULT_TRIALS = 20
MIN_GATE_TRIALS = 10
DEFAULT_TIMEOUT_SECONDS = 3.0
POLL_INTERVAL_SECONDS = 0.01
NUDGE_SETTLE_SECONDS = 0.1
READY_TIMEOUT_SECONDS = 10.0
MIN_IMAGE_SIDE = 48
MAX_IMAGE_SIDE = 256
IMAGE_SIDE_STEP = 2
HID_IDLE = re.compile(r'"HIDIdleTime"\s*=\s*(\d+)')


def image_side_for_trial(idx):
    steps = ((MAX_IMAGE_SIDE - MIN_IMAGE_SIDE) // IMAGE_SIDE_STEP) + 1
    return MIN_IMAGE_SIDE + ((idx // 2) % steps) * IMAGE_SIDE_STEP


def ordinary_store_dir():
    return (Path.home() / "Library/Application Support/Orbit").resolve()


def is_ordinary_store_dir(path):
    try:
        resolved = Path(path).expanduser().resolve()
        ordinary = ordinary_store_dir()
        return resolved == ordinary or ordinary in resolved.parents
    except OSError:
        return True


def parse_hid_idle_seconds(output):
    matches = HID_IDLE.findall(output)
    if not matches:
        raise ValueError("ioreg did not return HIDIdleTime")
    unique = {int(value) for value in matches}
    if len(unique) != 1:
        raise ValueError("ioreg returned conflicting HIDIdleTime values")
    return unique.pop() / 1_000_000_000.0


def read_hid_idle_seconds():
    result = subprocess.run(
        ["/usr/sbin/ioreg", "-c", "IOHIDSystem"],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
    )
    return parse_hid_idle_seconds(result.stdout)


def nearest_rank_percentile(sorted_values, pct):
    if not sorted_values:
        return None
    rank = max(1, math.ceil((pct / 100.0) * len(sorted_values)))
    return sorted_values[min(rank, len(sorted_values)) - 1]


def open_store_readonly(store_dir):
    database = Path(store_dir) / "orbit.sqlite"
    if not database.is_file():
        raise ValueError("orbit.sqlite not found in --store-dir")
    # mode=ro first in the query per CLAUDE.md.
    uri = database.as_uri() + "?mode=ro"
    connection = sqlite3.connect(uri, uri=True, timeout=0.5)
    connection.execute("PRAGMA query_only = ON")
    return connection


def find_captured_item(connection, kind, min_epoch, expected_text_bytes, seen_ids):
    """Shape-only query: reads only item ID, panel, timestamps, representation type, and byte length."""
    if kind == "text":
        rows = connection.execute(
            """
            SELECT item.id, item.lastCopiedAt
            FROM item
            JOIN representation ON representation.itemId = item.id
            WHERE item.panel = 'text'
              AND item.lastCopiedAt >= ?
              AND representation.type = 'public.utf8-plain-text'
              AND representation.blobHash IS NULL
              AND length(representation.data) = ?
            ORDER BY item.lastCopiedAt DESC, item.id DESC
            LIMIT 8
            """,
            (min_epoch, expected_text_bytes),
        ).fetchall()
    elif kind == "image":
        rows = connection.execute(
            """
            SELECT item.id, item.lastCopiedAt
            FROM item
            JOIN representation ON representation.itemId = item.id
            WHERE item.panel = 'images'
              AND item.lastCopiedAt >= ?
              AND representation.type = 'public.png'
              AND (representation.blobHash IS NOT NULL OR length(representation.data) > 0)
            ORDER BY item.lastCopiedAt DESC, item.id DESC
            LIMIT 8
            """,
            (min_epoch,),
        ).fetchall()
    else:
        raise ValueError(f"unknown trial kind: {kind}")

    for item_id, _last_copied_at in rows:
        if item_id not in seen_ids:
            return item_id
    return None


def wait_for_capture(store_dir, kind, min_epoch, expected_text_bytes, seen_ids, timeout_seconds):
    deadline = time.monotonic() + timeout_seconds
    while True:
        try:
            with closing(open_store_readonly(store_dir)) as conn:
                item_id = find_captured_item(conn, kind, min_epoch, expected_text_bytes, seen_ids)
                if item_id is not None:
                    return item_id, time.monotonic()
        except sqlite3.OperationalError:
            # Transient busy/lock during Orbit's WAL commit; retry until deadline.
            pass
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None, None
        time.sleep(min(POLL_INTERVAL_SECONDS, remaining))


def build_helper(directory):
    helper = directory / "copy-latency-helper"
    subprocess.run(
        [
            "/usr/bin/xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", "-O",
            "-module-cache-path", str(directory / "modules"),
            str(ROOT / "scripts/copy-latency.swift"), "-o", str(helper),
        ],
        check=True, stdout=subprocess.DEVNULL,
    )
    return helper


def read_helper_line(proc, timeout=READY_TIMEOUT_SECONDS):
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("copy-latency helper timed out")
        if proc.poll() is not None:
            stderr = proc.stderr.read().strip() if proc.stderr else ""
            raise ValueError(stderr or "copy-latency helper exited unexpectedly")
        if hasattr(proc.stdout, "fileno"):
            try:
                ready, _, _ = select.select([proc.stdout], [], [], min(0.1, remaining))
            except (OSError, ValueError):
                ready = [proc.stdout]
            if not ready:
                continue
        line = proc.stdout.readline()
        if line:
            return line.strip()
        time.sleep(min(0.02, max(0.0, deadline - time.monotonic())))


def send_helper_command(proc, command, timeout=READY_TIMEOUT_SECONDS):
    proc.stdin.write(command + "\n")
    proc.stdin.flush()
    return read_helper_line(proc, timeout=timeout)


def summarize_samples(latencies_ms, misses):
    ordered = sorted(latencies_ms)
    return {
        "captured": len(ordered),
        "misses": misses,
        "min_ms": round(ordered[0], 2) if ordered else None,
        "p50_ms": round(nearest_rank_percentile(ordered, 50), 2) if ordered else None,
        "p95_ms": round(nearest_rank_percentile(ordered, 95), 2) if ordered else None,
        "max_ms": round(ordered[-1], 2) if ordered else None,
    }


def evaluate_b09(records, planned_trials, budgets):
    limit_seconds = float(budgets["B9_copy_to_visible_s"]["max"])
    limit_ms = limit_seconds * 1000.0
    if planned_trials <= 0 or len(records) != planned_trials:
        raise ValueError("recorded trial count does not match planned trials")

    all_latencies = []
    text_latencies = []
    image_latencies = []
    all_misses = 0
    text_misses = 0
    image_misses = 0
    max_hid = 0.0

    for rec in records:
        kind = rec["kind"]
        hid = float(rec["hid_idle_before_copy_seconds"])
        if not math.isfinite(hid) or hid < 0:
            raise ValueError("invalid HID idle reading in trial record")
        max_hid = max(max_hid, hid)
        latency = rec["latency_ms"]
        if latency is None:
            all_misses += 1
            if kind == "text":
                text_misses += 1
            elif kind == "image":
                image_misses += 1
            else:
                raise ValueError(f"unknown kind in record: {kind}")
        else:
            latency = float(latency)
            if not math.isfinite(latency) or latency < 0:
                raise ValueError("invalid latency in trial record")
            all_latencies.append(latency)
            if kind == "text":
                text_latencies.append(latency)
            elif kind == "image":
                image_latencies.append(latency)
            else:
                raise ValueError(f"unknown kind in record: {kind}")

    combined = summarize_samples(all_latencies, all_misses)
    text_stats = summarize_samples(text_latencies, text_misses)
    image_stats = summarize_samples(image_latencies, image_misses)

    hid_valid = max_hid < ACTIVE_HID_MAX_SECONDS
    enough_trials = planned_trials >= MIN_GATE_TRIALS
    within_budget = (all_misses == 0) and (combined["max_ms"] is not None) and (combined["max_ms"] <= limit_ms)

    if all_misses > 0:
        status = "missed"
    elif not within_budget:
        status = "over"
    elif not hid_valid:
        status = "invalid_hid"
    elif not enough_trials:
        status = "incomplete"
    else:
        status = "within"

    return {
        "B09": {
            "planned_trials": planned_trials,
            "min_gate_trials": MIN_GATE_TRIALS,
            "limit_seconds": limit_seconds,
            "limit_ms": limit_ms,
            "max_hid_idle_seconds": round(max_hid, 3),
            "hid_valid": hid_valid,
            "within_budget": within_budget,
            "all": combined,
            "text": text_stats,
            "image": image_stats,
            "status": status,
            "passed": status == "within",
        }
    }


def run_trials(pid, store_dir, trials, timeout_seconds, nudge, seed, helper_path):
    mode = "nudge" if nudge else "no-nudge"
    proc = subprocess.Popen(
        [str(helper_path), "--owner-run", str(pid), mode],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    rng = random.Random(seed)
    seen_ids = set()
    records = []

    try:
        ready = read_helper_line(proc)
        if ready != "READY":
            raise ValueError(f"unexpected helper greeting: {ready}")

        for idx in range(trials):
            if installed_orbit_pid() != pid:
                raise ValueError("Orbit changed processes during B09 run")
            if nudge:
                resp = send_helper_command(proc, "NUDGE")
                if not resp.startswith("OK "):
                    raise ValueError("pointer nudge failed")
                # Allow IOHIDSystem to register the async CGEvent before reading HIDIdleTime.
                time.sleep(NUDGE_SETTLE_SECONDS)
            hid_before = read_hid_idle_seconds()
            kind = "text" if idx % 2 == 0 else "image"

            if kind == "text":
                # Unique UTF-8 length per trial so read-only match never inspects content.
                text_bytes = 128 + idx * 7
                resp = send_helper_command(proc, f"COPY_TEXT {text_bytes} {idx}")
                copied_mono = time.monotonic()
            else:
                text_bytes = None
                side = image_side_for_trial(idx)
                resp = send_helper_command(proc, f"COPY_IMAGE {side} {idx}")
                copied_mono = time.monotonic()

            parts = resp.split()
            if len(parts) != 3 or parts[0] != "COPIED":
                raise ValueError("helper did not confirm pasteboard write")
            copied_epoch = float(parts[1])

            item_id, seen_mono = wait_for_capture(
                store_dir=store_dir,
                kind=kind,
                min_epoch=copied_epoch - 0.1,
                expected_text_bytes=text_bytes,
                seen_ids=seen_ids,
                timeout_seconds=timeout_seconds,
            )
            if item_id is not None and seen_mono is not None:
                seen_ids.add(item_id)
                latency_ms = max(0.0, (seen_mono - copied_mono) * 1000.0)
            else:
                latency_ms = None

            records.append({
                "trial": idx,
                "kind": kind,
                "hid_idle_before_copy_seconds": round(hid_before, 3),
                "latency_ms": round(latency_ms, 2) if latency_ms is not None else None,
            })

            if idx + 1 < trials:
                # Sample different phases of Orbit's 0.5 s active poll.
                time.sleep(rng.uniform(0.13, 0.67))

        if send_helper_command(proc, "CHECK_CLOSED") != "OK":
            raise ValueError("Orbit panels did not remain closed")
        send_helper_command(proc, "QUIT")
        _, stderr = proc.communicate(timeout=5)
        if proc.returncode != 0:
            raise ValueError(stderr.strip() or f"helper exited with status {proc.returncode}")
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()

    if installed_orbit_pid() != pid:
        raise ValueError("Orbit changed processes at end of B09 run")
    return records


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False, prog="copy-latency.sh", description=__doc__)
    parser.add_argument("--owner-run", action="store_true", help="allow writing synthetic copies to the pasteboard")
    parser.add_argument("--store-dir", required=True, help="path to Orbit's disposable synthetic store directory")
    parser.add_argument("--trials", type=int, default=DEFAULT_TRIALS,
                        help=f"number of alternating text/image trials (default: {DEFAULT_TRIALS}, gate min: {MIN_GATE_TRIALS})")
    parser.add_argument("--timeout-seconds", type=float, default=DEFAULT_TIMEOUT_SECONDS,
                        help=f"max seconds to wait for each copy to appear in the store (default: {DEFAULT_TIMEOUT_SECONDS})")
    parser.add_argument("--no-nudge", action="store_true",
                        help="do not nudge pointer before copies (requires user/external activity to keep HIDIdleTime < 60 s)")
    parser.add_argument("--seed", type=int, default=176, help="PRNG seed for inter-trial poll-phase jitter")
    args = parser.parse_args()

    if not args.owner_run:
        parser.error("the owner must pass --owner-run to write synthetic copies")
    if args.trials <= 0 or args.trials > 500:
        parser.error("--trials must be between 1 and 500")
    if not math.isfinite(args.timeout_seconds) or args.timeout_seconds <= 0:
        parser.error("--timeout-seconds must be a positive finite number")
    if is_ordinary_store_dir(args.store_dir):
        parser.error("--store-dir must point to a disposable synthetic store, never the ordinary Orbit store")

    try:
        orbit_work.begin("copy-latency",
                         "B09 writes synthetic text and PNGs to the live clipboard and may move the pointer. Keep Orbit panels closed.")
        budgets = json.loads((ROOT / "bench/budgets.json").read_text(encoding="utf-8"))["budgets"]
        store_dir = orbit_work.checked_store(Path(args.store_dir).expanduser())
        pid = installed_orbit_pid()
        orbit_work.require_fixture(pid, store_dir)
        # Fail fast if orbit.sqlite is missing or unreadable before driving the pasteboard.
        with closing(open_store_readonly(store_dir)):
            pass
        with tempfile.TemporaryDirectory(prefix="orbit-b09-") as temporary:
            helper = build_helper(Path(temporary))
            records = run_trials(
                pid=pid,
                store_dir=store_dir,
                trials=args.trials,
                timeout_seconds=args.timeout_seconds,
                nudge=not args.no_nudge,
                seed=args.seed,
                helper_path=helper,
            )
        report = evaluate_b09(records, args.trials, budgets)
        report["trials"] = records
        print(json.dumps(report, indent=2, sort_keys=True))
        sys.exit(0 if report["B09"]["passed"] else 1)
    except subprocess.CalledProcessError:
        parser.exit(2, "copy-latency: helper compilation or system probe failed\n")
    except (OSError, ValueError, KeyError, sqlite3.Error) as exc:
        parser.exit(2, f"copy-latency: {exc}\n")


if __name__ == "__main__":
    main()
