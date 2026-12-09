#!/usr/bin/env python3
"""Summarize Orbit shadow-week per-type pasteboard read durations (shape-only)."""

from __future__ import annotations

import argparse
import json
import math
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path
from typing import Callable, Iterable, Sequence

SUBSYSTEM = "com.sunnybagal.orbit"
CATEGORY = "capture"
LOG_PREDICATE = f'subsystem == "{SUBSYSTEM}" AND category == "{CATEGORY}"'

# Matches `read type=<printable ASCII UTI> ms=<non-negative decimal>` emitted by CaptureService.
READ_RE = re.compile(r"^read type=([\x20-\x7e]{1,200}?) ms=([0-9]+(?:\.[0-9]+)?)$")
WINDOW_RE = re.compile(r"^[1-9][0-9]*[smhd]$")


def nearest_rank_percentile(sorted_values: Sequence[float], percentile: float) -> float:
    if not sorted_values:
        raise ValueError("percentile requires at least one value")
    rank = math.ceil((percentile / 100.0) * len(sorted_values))
    index = max(0, min(len(sorted_values) - 1, rank - 1))
    return sorted_values[index]


def parse_message(message: str) -> tuple[str, float] | None:
    match = READ_RE.match(message.strip())
    if not match:
        return None
    uti = match.group(1).strip()
    if not uti or " ms=" in uti:
        return None
    try:
        ms = float(match.group(2))
    except ValueError:
        return None
    if not math.isfinite(ms) or ms < 0:
        return None
    return uti, ms


def parse_lines(lines: Iterable[str]) -> tuple[dict[str, list[float]], int]:
    """Parse NDJSON (`log show --style ndjson`) or plain-text lines without echoing rejects."""
    samples: dict[str, list[float]] = defaultdict(list)
    skipped = 0
    for raw_line in lines:
        stripped = raw_line.strip()
        if not stripped:
            continue
        message: str | None = None
        if stripped.startswith("{"):
            try:
                record = json.loads(stripped)
            except json.JSONDecodeError:
                skipped += 1
                continue
            if not isinstance(record, dict):
                skipped += 1
                continue
            subsystem = record.get("subsystem")
            category = record.get("category")
            if subsystem is not None and subsystem != SUBSYSTEM:
                skipped += 1
                continue
            if category is not None and category != CATEGORY:
                skipped += 1
                continue
            raw_msg = record.get("eventMessage")
            if isinstance(raw_msg, str):
                message = raw_msg
        else:
            message = stripped

        parsed = parse_message(message) if message is not None else None
        if parsed is None:
            skipped += 1
            continue
        uti, ms = parsed
        samples[uti].append(ms)
    return dict(samples), skipped


def summarize(
    samples: dict[str, list[float]],
    *,
    skipped_lines: int = 0,
    threshold_ms: float = 50.0,
) -> dict[str, object]:
    entries: list[dict[str, object]] = []
    total_reads = 0
    for uti, values in samples.items():
        if not values:
            continue
        ordered = sorted(values)
        count = len(ordered)
        total_reads += count
        p50 = round(nearest_rank_percentile(ordered, 50.0), 2)
        p95 = round(nearest_rank_percentile(ordered, 95.0), 2)
        maximum = round(ordered[-1], 2)
        entries.append(
            {
                "type": uti,
                "count": count,
                "p50_ms": p50,
                "p95_ms": p95,
                "max_ms": maximum,
                "slow": p95 > threshold_ms,
            }
        )

    entries.sort(key=lambda item: (-float(item["p95_ms"]), -float(item["max_ms"]), str(item["type"])))
    slow_candidates = [str(item["type"]) for item in entries if bool(item["slow"])]
    return {
        "threshold_ms": round(threshold_ms, 2),
        "total_reads": total_reads,
        "skipped_lines": skipped_lines,
        "slow_candidates": slow_candidates,
        "types": entries,
    }


def fetch_unified_log_lines(window: str) -> list[str]:
    command = [
        "/usr/bin/log",
        "show",
        "--predicate",
        LOG_PREDICATE,
        "--debug",
        "--style",
        "ndjson",
        "--last",
        window,
    ]
    completed = subprocess.run(command, capture_output=True, text=True, check=False)
    if completed.returncode != 0:
        raise RuntimeError(f"log show exited with status {completed.returncode}")
    return completed.stdout.splitlines()


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Summarize Orbit shadow-week per-type pasteboard read timings (shape-only)."
    )
    parser.add_argument(
        "--input",
        type=Path,
        default=None,
        help="Read offline NDJSON or plain-text log file instead of running /usr/bin/log show.",
    )
    parser.add_argument(
        "--last",
        default="7d",
        help="Unified log time window passed to `log show --last` (e.g. 30m, 24h, 7d). Default: 7d.",
    )
    parser.add_argument(
        "--slow-ms",
        type=float,
        default=50.0,
        help="Flag types whose p95 read duration exceeds this threshold in milliseconds. Default: 50.0.",
    )
    return parser


def main(
    argv: Sequence[str] | None = None,
    *,
    log_fetcher: Callable[[str], list[str]] = fetch_unified_log_lines,
) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if not math.isfinite(args.slow_ms) or args.slow_ms < 0:
        print("error: --slow-ms must be a finite non-negative number", file=sys.stderr)
        return 2
    if args.input is None and not WINDOW_RE.match(args.last):
        print("error: --last must match <positive-int>[s|m|h|d] (e.g. 24h, 7d)", file=sys.stderr)
        return 2

    try:
        if args.input is not None:
            lines = args.input.read_text(encoding="utf-8", errors="replace").splitlines()
        else:
            lines = log_fetcher(args.last)
    except OSError as exc:
        print(f"error: could not read input ({type(exc).__name__})", file=sys.stderr)
        return 2
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    samples, skipped = parse_lines(lines)
    report = summarize(samples, skipped_lines=skipped, threshold_ms=args.slow_ms)
    print(json.dumps(report, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
