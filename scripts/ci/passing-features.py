#!/usr/bin/env python3
"""OWNER-PROTECTED. Count passing feature IDs from a `swift test` console log.

A feature ID (F001, B13, ...) counts as passing when at least one test names it
in its display name and every test naming it passed. Test names may name several
IDs ("F018/F021-F023 ...", "F030 / B13 ..."). A skipped or cancelled test or
suite ("➜ ... skipped" / "➜ ... was cancelled") counts as NOT passing for every ID it
names, so skipping a test can never make a feature look green. Also reports whether
the "Harness self-tests" suite passed.

Usage: passing-features.py <swift-test.log>   → JSON on stdout
"""
import json
import re
import sys

RESULT = re.compile(r'^[✔✘] Test "(?P<name>.*?)"(?: with \d+ test cases?)? (?P<status>passed|failed) after')
IDS = re.compile(r"\b([FAB])(\d{2,3})(?:\s*-\s*\1?(\d{2,3}))?\b")
# swift-testing prints skips and cancellations with ➜, e.g.
#   ➜ Test "F001 ..." skipped: "reason"   ➜ Suite "F0xx ..." skipped.   ➜ Test "..." was cancelled after 0.1 seconds.
NOT_RUN = re.compile(r'^➜ (?:Test|Suite) "(?P<name>.*?)"(?: with \d+ test cases?)? (?:skipped|was cancelled)')
HARNESS_OK = re.compile(r'^✔ Suite "Harness self-tests" passed')
HARNESS_SEEN = re.compile(r'^[✔✘] Suite "Harness self-tests"')


def ids_in(name: str) -> set[str]:
    found = set()
    # Only the leading token(s) carry IDs, e.g. "F018/F021-F023" or "F030 / B13".
    lead = re.match(r"^([FAB]\d{2,3}(?:\s*[-/]\s*[FAB]?\d{2,3})*)", name)
    if not lead:
        return found
    for prefix, start, end in IDS.findall(lead.group(1)):
        width = len(start)
        for n in range(int(start), int(end or start) + 1):
            found.add(f"{prefix}{n:0{width}d}")
    return found


def main(path: str) -> None:
    status: dict[str, bool] = {}
    harness_ok = harness_seen = False
    with open(path, encoding="utf-8", errors="replace") as log:
        for line in log:
            line = line.rstrip("\n")
            harness_ok |= bool(HARNESS_OK.match(line))
            harness_seen |= bool(HARNESS_SEEN.match(line))
            m = RESULT.match(line)
            if m:
                passed = m.group("status") == "passed"
            elif m := NOT_RUN.match(line):
                passed = False
            else:
                continue
            for fid in ids_in(m.group("name")):
                status[fid] = status.get(fid, True) and passed
    passing = sorted(f for f, ok in status.items() if ok)
    print(json.dumps({
        "harness_ok": harness_ok and harness_seen,
        "passing_count": len(passing),
        "passing": passing,
        "tested_ids": sorted(status),
    }, indent=2))


if __name__ == "__main__":
    main(sys.argv[1])
