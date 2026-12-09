"""Summarize Orbit's performance intervals from an xctrace os-signpost export."""

import argparse
import json
import re
import xml.etree.ElementTree as ET
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from statistics import median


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
            p95_ns = ordered[(95 * count + 99) // 100 - 1]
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
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path, metavar="EXPORT.xml")
    args = parser.parse_args()
    try:
        print(render_report(parse_export(args.export), load_budgets()))
    except (ET.ParseError, OSError, ValueError, KeyError) as exc:
        parser.exit(1, f"signpost-report: {exc}\n")


if __name__ == "__main__":
    main()
