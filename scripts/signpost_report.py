"""Judge Orbit's performance intervals from an xctrace os-signpost export against the budgets.

Exits 0 only when every budgeted interval (B04 to B08) has enough samples and is within its budget,
B07 ran on a large enough store, and the build that was measured is known."""

import argparse
import json
import re
import sqlite3
import subprocess
import sys
import xml.etree.ElementTree as ET
from collections import defaultdict
from contextlib import closing
from dataclasses import dataclass, field
from pathlib import Path
from statistics import median

import orbit_work


SUBSYSTEM = "com.sunnybagal.orbit"
CATEGORY = "performance"
HOTKEY = "HotkeyPanelsVisible"
HOVER = "HoverPanelsVisible"
THUMBNAILS = "VisibleThumbnails"
SEARCH = "SearchResultsShown"
PASTE = "PastePosted"
OUTCOME_INTERVALS = {HOVER, SEARCH, PASTE}
OUTCOME = re.compile(r"outcome=([a-z][a-z0-9_]*)")
NS_PER_MS = 1_000_000
# SPEC.md, "Budgets and measurement method" (line 373): "Latency from `os_signpost` intervals, >= 100
# trials, p50 and p95". bench/budgets.json repeats it for B4 and B5 as "trials": 100.
MIN_TRIALS = 100
BUILD_SHA = re.compile(r"[0-9a-f]{7,40}")
ITEM_COUNT = "SELECT COUNT(*) FROM item"
BUDGET_PATH = Path(__file__).resolve().parent.parent / "bench" / "budgets.json"


@dataclass
class Samples:
    durations_ns: list[int] = field(default_factory=list)
    incomplete: int = 0


def resolve(cell, references):
    if cell is None or "ref" not in cell.attrib:
        return cell
    try:
        return references[cell.attrib["ref"]]
    except KeyError as exc:
        raise ValueError("The export contains an unresolved cell reference") from exc


def value(cell, references):
    cell = resolve(cell, references)
    if cell is None:
        return ""
    direct = (cell.text or "").strip() or cell.get("fmt", "").strip()
    if direct:
        return direct
    return "".join(cell.itertext()).strip()


def events(node):
    # A row's process cell can refer to the process nested in an earlier thread cell.
    references = {cell.attrib["id"]: cell for cell in node.iter() if "id" in cell.attrib}
    for row in node.findall("row"):
        if value(row.find("subsystem"), references) != SUBSYSTEM:
            continue
        if value(row.find("category"), references) != CATEGORY:
            continue
        phase = value(row.find("event-type"), references)
        if phase not in ("Begin", "End"):
            continue

        name = value(row.find("signpost-name"), references)
        identifier = value(row.find("os-signpost-identifier"), references)
        timestamp = value(row.find("event-time"), references)
        process = resolve(row.find("process"), references)
        pid = value(process.find("pid"), references) if process is not None else ""
        if not (name and identifier and pid and timestamp.isdecimal()):
            raise ValueError("An Orbit interval event is missing its name, ID, process or timestamp")

        outcome = ""
        if name in OUTCOME_INTERVALS and phase == "End":
            match = OUTCOME.fullmatch(value(row.find("os-log-metadata"), references))
            outcome = match[1] if match else "untagged"
        yield int(timestamp), phase, (pid, name, identifier), outcome


def parse_export(source):
    root = ET.parse(source).getroot()
    nodes = root.findall("./node/schema[@name='os-signpost']/..")
    if not nodes:
        raise ValueError("Expected an xctrace export of the os-signpost table")

    samples = defaultdict(Samples)
    for node in nodes:
        pending = {}
        for timestamp, phase, key, outcome in sorted(events(node), key=lambda event: event[0]):
            _, name, _ = key
            if phase == "Begin":
                if key in pending:
                    raise ValueError("An Orbit signpost ID was reused before its interval ended")
                pending[key] = timestamp
                continue

            group = samples[name, outcome]
            start = pending.pop(key, None)
            if start is None:
                group.incomplete += 1
            else:
                group.durations_ns.append(timestamp - start)

        for _, name, _ in pending:
            samples[name, "untagged" if name in OUTCOME_INTERVALS else ""].incomplete += 1
    return samples


def load_budgets():
    budgets = json.loads(BUDGET_PATH.read_text(encoding="utf-8"))["budgets"]
    return {
        (HOTKEY, ""): ("B04", budgets["B4_hotkey_to_visible_ms_p95"]["max"]),
        (HOVER, "visible"): ("B05", budgets["B5_hover_to_visible_ms_p95"]["max"]),
        (THUMBNAILS, ""): ("B06", budgets["B6_thumbnails_filled_ms_p95"]["max"]),
        (SEARCH, "shown"): ("B07", budgets["B7_keystroke_to_results_ms_p95"]["max"]),
        (PASTE, "posted"): ("B08", budgets["B8_return_to_cmdv_ms_p95"]["max"]),
    }


def load_minimums():
    """Samples needed per budgeted interval, and rows needed in the store for B07."""
    budgets = json.loads(BUDGET_PATH.read_text(encoding="utf-8"))["budgets"]
    trials = {
        "B04": budgets["B4_hotkey_to_visible_ms_p95"].get("trials", 0),
        "B05": budgets["B5_hover_to_visible_ms_p95"].get("trials", 0),
    }
    minimums = {label: max(MIN_TRIALS, trials.get(label, 0)) for label, _ in load_budgets().values()}
    return minimums, {"B07": budgets["B7_keystroke_to_results_ms_p95"]["rows"]}


def nearest_rank_p95(ordered):
    return ordered[(95 * len(ordered) + 99) // 100 - 1]


def judge(samples, budgets, minimums, rows_needed, build_sha, store_rows):
    """Every reason this trace is not a pass, as (label, interval name, reasons); no reasons is a pass.

    An interval that never finished has no duration. It ranks as slower than any budget, so opens
    that hang or are abandoned can't leave a fast-looking p95 behind."""
    verdicts = []
    for (name, outcome), (label, limit) in budgets.items():
        durations = samples.get((name, outcome), Samples()).durations_ns
        unfinished = sum(group.incomplete for (other, _), group in samples.items() if other == name)
        needed = minimums[label]
        reasons = []
        if not durations:
            reasons.append(f"empty: 0 of {needed} samples")
        elif len(durations) < needed:
            reasons.append(f"short: {len(durations)} of {needed} samples")
        if durations:
            p95 = nearest_rank_p95(sorted(durations) + [float("inf")] * unfinished)
            if p95 == float("inf"):
                reasons.append(f"over budget: {unfinished} intervals never finished, too many for a p95")
            elif p95 > limit * NS_PER_MS:
                reasons.append(f"over budget: p95 {p95 / NS_PER_MS:.6f} ms, limit {limit:g} ms")
        rows = rows_needed.get(label, 0)
        if rows and (store_rows is None or store_rows < rows):
            reasons.append(f"small store: {'unknown' if store_rows is None else store_rows} of {rows} rows")
        verdicts.append((label, name, reasons))
    if not build_sha or not BUILD_SHA.fullmatch(build_sha):
        verdicts.append(("Build", "installed app", ["the commit it was built from is not recorded"]))
    return verdicts


def passed(verdicts):
    return bool(verdicts) and not any(reasons for _, _, reasons in verdicts)


def render_verdict(verdicts, samples, budgets, build_sha, code_hash, store_rows):
    counts = {label: len(samples.get(key, Samples()).durations_ns) for key, (label, _) in budgets.items()}
    lines = [
        f"Verdict: {'PASS' if passed(verdicts) else 'FAIL'}",
        "",
        f"- Installed build: {build_sha or 'unknown'}",
        f"- Installed code hash: {code_hash or 'not recorded'}",
        f"- Store rows: {'unknown' if store_rows is None else store_rows}",
    ]
    for label, name, reasons in verdicts:
        count = f", {counts[label]} samples" if label in counts else ""
        lines.append(f"- {label} {name}{count}: {'FAIL, ' + '; '.join(reasons) if reasons else 'PASS'}")
    lines.append("- B08 also needs 50/50 correct pastes on this build (scripts/paste-trials.sh).")
    return "\n".join(lines)


def running_store_rows(pid):
    """Rows in the store the running Orbit has open: a seeded store it was launched with, or its own.
    Opened read-only, and only counted."""
    command = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "command="],
                             text=True, capture_output=True, check=True).stdout.strip()
    flag = " -OrbitStoreDirectory "
    if " -OrbitBenchHooks" in command or flag in command:
        orbit_work.require_fixture(pid)
        store = orbit_work.checked_store(command.split(flag)[1].split(" -", 1)[0])
    else:
        store = Path.home() / "Library/Application Support/Orbit"
    # mode=ro first in the query per CLAUDE.md.
    uri = (store / "orbit.sqlite").as_uri() + "?mode=ro"
    with closing(sqlite3.connect(uri, uri=True, timeout=5)) as connection:
        return connection.execute(ITEM_COUNT).fetchone()[0]


def render_report(samples, budgets):
    lines = [
        "| Interval | Outcome | Count | p50 ms | p95 ms | Max ms | Incomplete | p95 budget |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |",
    ]
    keys = samples.keys() | budgets.keys()
    budget_order = {name: index for index, (name, _) in enumerate(budgets)}
    for name, outcome in sorted(
        keys, key=lambda key: (budget_order.get(key[0], len(budget_order)), key[0], key not in budgets, key[1])
    ):
        group = samples.get((name, outcome), Samples())
        ordered = sorted(group.durations_ns)
        count = len(ordered)
        p50 = p95 = maximum = "-"
        if count:
            # Median for p50. For p95, use the observed sample at rank ceil(0.95 * n).
            p95_ns = nearest_rank_p95(ordered)
            p50 = f"{median(ordered) / NS_PER_MS:.6f}"
            p95 = f"{p95_ns / NS_PER_MS:.6f}"
            maximum = f"{ordered[-1] / NS_PER_MS:.6f}"

        budget = "-"
        if (name, outcome) in budgets:
            label, limit = budgets[name, outcome]
            comparison = "no samples"
            if count:
                comparison = "within" if p95_ns <= limit * NS_PER_MS else "over"
            budget = f"{label} <= {limit:g} ms ({comparison})"
        lines.append(
            f"| {name} | {outcome or '-'} | {count} | {p50} | {p95} | {maximum} | {group.incomplete} | {budget} |"
        )

    lines.extend([
        "",
        "Percentiles use complete intervals only. Incomplete counts unmatched begin or end events.",
        "p50 is the median and p95 uses nearest rank. Budget comparisons describe the observed samples.",
    ])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("export", type=Path, metavar="EXPORT.xml", nargs="?")
    parser.add_argument("--build-sha", help="commit the installed app was built from")
    parser.add_argument("--code-hash", help="CDHash of the installed app")
    parser.add_argument("--store-rows", type=int, help="rows in the store Orbit had open while recording")
    parser.add_argument("--table-only", action="store_true",
                        help="print the table without a verdict, for example for B10's 1,000-row trace")
    parser.add_argument("--count-rows-of", metavar="PID",
                        help="print the row count of the store this running Orbit has open, and stop")
    args = parser.parse_args()
    try:
        if args.count_rows_of:
            print(running_store_rows(args.count_rows_of))
            return 0
        if args.export is None:
            parser.error("EXPORT.xml is required")
        samples, budgets = parse_export(args.export), load_budgets()
        print(render_report(samples, budgets))
        if args.table_only:
            print("\nNo verdict: this table alone is not a pass.")
            return 0
        verdicts = judge(samples, budgets, *load_minimums(), args.build_sha, args.store_rows)
        print("\n" + render_verdict(verdicts, samples, budgets, args.build_sha, args.code_hash, args.store_rows))
        return 0 if passed(verdicts) else 1
    except subprocess.CalledProcessError:
        parser.exit(2, "signpost-report: could not read the running Orbit\n")
    except (ET.ParseError, OSError, ValueError, KeyError, sqlite3.Error) as exc:
        parser.exit(2, f"signpost-report: {exc}\n")


if __name__ == "__main__":
    sys.exit(main())
