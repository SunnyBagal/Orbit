"""Judge Orbit's performance intervals from an xctrace os-signpost export against the budgets.

Exits 0 only when every budgeted interval (B04 to B08) has enough samples and is within its budget,
B07 ran on a large enough store, the trace holds one process and no interval twice, and the owner
session that recorded it also built the app. Exits 3 when only the build is unproven, 1 on a fail."""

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
BUILD_RECORD = "build-record.json"
COUNTED = "counted in the store of the running Orbit"
TYPED = "typed by hand, not counted"
STATED = "build stated by the owner, not proven"
# How an interval that isn't a sample counts. These may only be left out when they were as fast as a
# sample must be. Any other ending (failed, no outcome, an outcome this script doesn't know, or none
# at all) is always slow. A capture wait that timed out or failed is a failed paste, and so
# is a paste that only copied because Orbit had no Accessibility permission: nothing was pasted.
SLOW_IF_OVER_LIMIT = {
    "superseded", "cancelled", "capture_wait_cancelled", "posted_after_capture_wait",
    "copied_only", "copied_only_after_capture_wait",
}
ITEM_COUNT = "SELECT COUNT(*) FROM item"
BUDGET_PATH = Path(__file__).resolve().parent.parent / "bench" / "budgets.json"


@dataclass
class Samples:
    durations_ns: list[int] = field(default_factory=list)
    incomplete: int = 0


@dataclass
class Build:
    """The commit the measured app was built from. Proven only by the record of the session that built it."""
    sha: str = ""
    proven: bool = False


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


def read_tables(source):
    """Orbit's interval events in time order, one list per os-signpost table."""
    root = ET.parse(source).getroot()
    nodes = root.findall("./node/schema[@name='os-signpost']/..")
    if not nodes:
        raise ValueError("Expected an xctrace export of the os-signpost table")
    return [sorted(events(node), key=lambda event: event[0]) for node in nodes]


def trace_problems(tables):
    """Why the samples of this export can't be counted as one run of one app."""
    seen, repeated, processes = set(), 0, set()
    for table in tables:
        for timestamp, phase, key, _ in table:
            processes.add(key[0])
            repeated += (timestamp, phase, key) in seen
            seen.add((timestamp, phase, key))
    problems = []
    if repeated:
        problems.append(f"{repeated} events are in the export more than once")
    if len(processes) > 1:
        problems.append(f"it mixes {len(processes)} processes")
    return problems


def parse_export(source):
    return collect(read_tables(source))


def collect(tables):
    samples = defaultdict(Samples)
    for table in tables:
        pending = {}
        for timestamp, phase, key, outcome in table:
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


def other_endings(samples, name, counted, limit_ns):
    """The intervals of `name` that aren't samples: how many rank as slow and how many are left out, by ending."""
    slow, left_out = defaultdict(int), defaultdict(int)
    for (other, outcome), group in samples.items():
        if other != name:
            continue
        if group.incomplete:
            slow["unfinished"] += group.incomplete
        if outcome == counted:
            continue
        for duration in group.durations_ns:
            if outcome in SLOW_IF_OVER_LIMIT and duration <= limit_ns:
                left_out[outcome] += 1
            else:
                slow[outcome or "untagged"] += 1
    return dict(slow), dict(left_out)


def counts_text(counts):
    return ", ".join(f"{count} {ending}" for ending, count in sorted(counts.items())) or "none"


def judge(samples, budgets, minimums, rows_needed, build, store_rows, problems=()):
    """Every reason this trace is not a pass, as (label, interval name, reasons); no reasons is a pass.

    Slow endings (`other_endings`) join the samples and rank as slower than any budget, so opens that
    hang, searches that are overtaken and pastes that fail can't leave a fast-looking p95 behind."""
    verdicts = [("Trace", "export", list(problems))] if problems else []
    for (name, outcome), (label, limit) in budgets.items():
        durations = samples.get((name, outcome), Samples()).durations_ns
        slow, _ = other_endings(samples, name, outcome, limit * NS_PER_MS)
        needed = minimums[label]
        reasons = []
        if not durations:
            reasons.append(f"empty: 0 of {needed} samples")
        elif len(durations) < needed:
            reasons.append(f"short: {len(durations)} of {needed} samples")
        if durations:
            p95 = nearest_rank_p95(sorted(durations) + [float("inf")] * sum(slow.values()))
            if p95 == float("inf"):
                reasons.append(f"over budget: too many slow endings for a p95 ({counts_text(slow)})")
            elif p95 > limit * NS_PER_MS:
                reasons.append(f"over budget: p95 {p95 / NS_PER_MS:.6f} ms, limit {limit:g} ms")
        rows = rows_needed.get(label, 0)
        if rows and (store_rows is None or store_rows < rows):
            reasons.append(f"small store: {'unknown' if store_rows is None else store_rows} of {rows} rows")
        verdicts.append((label, name, reasons))
    if not build.sha or not BUILD_SHA.fullmatch(build.sha):
        verdicts.append(("Build", "installed app", ["the commit it was built from is not recorded"]))
    return verdicts


def recorded_build(record, export, code_hash):
    """The build in `record`, which owner-session.sh writes in its own folder right after it built and
    installed the app: only for a trace from that same folder, and only while the app is still that one."""
    session = record.absolute().parent
    if record.name != BUILD_RECORD or record.is_symlink() or not session.name.startswith("owner-session-") \
            or session.resolve() not in export.resolve().parents:
        raise ValueError("The build record is not from the session that recorded this trace")
    build = json.loads(record.read_text(encoding="utf-8"))
    if not re.fullmatch(r"[0-9a-f]{40}", str(build["commit"])):
        raise ValueError("The build record names no commit")
    if not code_hash or build["code_hash"] != code_hash:
        raise ValueError("The installed app is not the one this session built")
    return Build(build["commit"], proven=True)


def passed(verdicts):
    return bool(verdicts) and not any(reasons for _, _, reasons in verdicts)


def render_verdict(verdicts, samples, budgets, build, code_hash, store_rows, counted):
    counts = {label: len(samples.get(key, Samples()).durations_ns) for key, (label, _) in budgets.items()}
    verdict = "FAIL" if not passed(verdicts) else "PASS" if build.proven else f"NOT PROVEN, {STATED}"
    lines = [
        f"Verdict: {verdict}",
        "",
        f"- Installed build: {build.sha or 'unknown'}" + (f" ({STATED})" if build.sha and not build.proven else ""),
        f"- Installed code hash: {code_hash or 'not recorded'}",
        f"- Store rows: {'unknown' if store_rows is None else f'{store_rows} ({COUNTED if counted else TYPED})'}",
    ]
    for label, name, reasons in verdicts:
        count = f", {counts[label]} samples" if label in counts else ""
        lines.append(f"- {label} {name}{count}: {'FAIL, ' + '; '.join(reasons) if reasons else 'within budget'}")
    lines.append("- Other endings, counted as slow / left out because they were within the limit:")
    for (name, outcome), (label, limit) in budgets.items():
        slow, left_out = other_endings(samples, name, outcome, limit * NS_PER_MS)
        lines.append(f"  - {label} (limit {limit:g} ms): {counts_text(slow)} / {counts_text(left_out)}")
    lines.append("- B08 also needs 50/50 correct pastes on this build (scripts/paste-trials.sh).")
    return "\n".join(lines)


def running_store_rows(pid):
    """Rows in the store the running Orbit has open: a seeded store it was launched with, or its own.
    Opened read-only, and only counted."""
    command = subprocess.run(["/bin/ps", "-ww", "-p", str(pid), "-o", "command="],
                             text=True, capture_output=True, check=True).stdout.strip()
    flag = " -OrbitStoreDirectory "
    if "/Orbit Test Copy.app/" in command:
        raise ValueError("that PID is the test copy, whose own store isn't counted; give the PID of the Orbit you measured")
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
    build_source = parser.add_mutually_exclusive_group()
    build_source.add_argument("--build-sha", default="", help=f"commit you say the app was built from; never a plain PASS ({STATED})")
    build_source.add_argument("--build-record", type=Path, help=f"{BUILD_RECORD} of the owner session that built and measured the app")
    parser.add_argument("--code-hash", help="CDHash of the installed app")
    rows_source = parser.add_mutually_exclusive_group()
    rows_source.add_argument("--store-rows", type=int, help=f"rows you say Orbit's store had while recording; reported as {TYPED}")
    parser.add_argument("--table-only", action="store_true",
                        help="print the table without a verdict, for example for B10's 1,000-row trace")
    rows_source.add_argument("--count-rows-of", metavar="PID",
                             help="count the rows of the store this running Orbit has open; without EXPORT.xml, print them and stop")
    args = parser.parse_args()
    try:
        if args.count_rows_of and args.export is None:
            print(running_store_rows(args.count_rows_of))
            return 0
        if args.export is None:
            parser.error("EXPORT.xml is required")
        tables, budgets = read_tables(args.export), load_budgets()
        samples, problems = collect(tables), trace_problems(tables)
        print(render_report(samples, budgets))
        if args.table_only:
            print("\nNo verdict: this table alone is not a pass.")
            if problems:
                print(f"Don't use it: {'; '.join(problems)}.")
            return 1 if problems else 0
        build = recorded_build(args.build_record, args.export, args.code_hash) if args.build_record else Build(args.build_sha)
        rows = running_store_rows(args.count_rows_of) if args.count_rows_of else args.store_rows
        verdicts = judge(samples, budgets, *load_minimums(), build, rows, problems)
        print("\n" + render_verdict(verdicts, samples, budgets, build, args.code_hash, rows, bool(args.count_rows_of)))
        return 1 if not passed(verdicts) else 0 if build.proven else 3
    except subprocess.CalledProcessError:
        parser.exit(2, "signpost-report: could not read the running Orbit\n")
    except (ET.ParseError, OSError, ValueError, KeyError, sqlite3.Error) as exc:
        parser.exit(2, f"signpost-report: {exc}\n")


if __name__ == "__main__":
    sys.exit(main())
