"""Run and report B13 using only a disposable synthetic store."""

import argparse
import orbit_work
from contextlib import closing
from dataclasses import dataclass
import json
from pathlib import Path
import plistlib
import re
import sqlite3
import stat
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parent.parent
APP = Path("/Applications/Orbit.app")
BLOB_NAME = re.compile(r"[0-9a-f]{64}")


class CheckError(Exception):
    pass


@dataclass
class Snapshot:
    shape: dict
    unpinned: tuple
    pins: tuple
    pin_representations: tuple
    missing_blobs: set


def published_files(directory):
    files = {}
    for entry in directory.iterdir():
        if BLOB_NAME.fullmatch(entry.name):
            info = entry.stat(follow_symlinks=False)
            if stat.S_ISREG(info.st_mode):
                files[entry.name] = info.st_size
    return files


def snapshot(directory):
    database = directory / "orbit.sqlite"
    wal = directory / "orbit.sqlite-wal"
    db_bytes = database.stat().st_size
    wal_bytes = wal.stat().st_size if wal.exists() else 0
    # No writer is active during the installed trial's snapshots. A checkpointed DB can be
    # opened immutable to avoid even creating SQLite sidecars. A populated WAL must be read.
    uri = database.as_uri() + "?mode=ro"
    if wal_bytes == 0:
        uri += "&immutable=1"
    with closing(sqlite3.connect(uri, uri=True)) as connection:
        unpinned = tuple(row[0] for row in connection.execute(
            "SELECT id FROM item WHERE pinOrder IS NULL ORDER BY lastCopiedAt, id"
        ))
        pins = tuple(connection.execute(
            "SELECT id, pinOrder, lastCopiedAt FROM item WHERE pinOrder IS NOT NULL ORDER BY id"
        ))
        references = {row[0] for row in connection.execute(
            "SELECT DISTINCT blobHash FROM representation WHERE blobHash IS NOT NULL"
        )}
        pin_representations = tuple(connection.execute("""
            SELECT item.id, representation.ord, type, length(data), blobHash
            FROM item JOIN representation ON item.id = representation.itemId
            WHERE pinOrder IS NOT NULL ORDER BY item.id, representation.ord
        """))

    blobs = published_files(directory / "blobs")
    thumbnails = published_files(directory / "thumbnails")
    blob_bytes = sum(blobs.values()) + sum(thumbnails.values())
    missing = references - blobs.keys()
    return Snapshot({
        "db_bytes": db_bytes,
        "wal_bytes": wal_bytes,
        "blob_bytes": blob_bytes,
        "total_bytes": db_bytes + wal_bytes + blob_bytes,
        "item_count": len(unpinned) + len(pins),
        "pin_count": len(pins),
        "orphan_blob_count": len(blobs.keys() - references),
        "missing_blob_count": len(missing),
    }, unpinned, pins, pin_representations, missing)


def summarize(before, after, budget):
    evicted_count = len(set(before.unpinned) - set(after.unpinned))
    oldest_first = 0 < evicted_count < len(before.unpinned) and after.unpinned == before.unpinned[evicted_count:]
    pinned_hashes = {representation[-1] for representation in before.pin_representations}
    pins_untouched = (before.shape["pin_count"] > 0 and after.pins == before.pins
                      and before.pin_representations == after.pin_representations
                      and pinned_hashes.isdisjoint(after.missing_blobs))
    seed_over_budget = before.shape["total_bytes"] > budget["max"]
    within_budget = after.shape["total_bytes"] <= budget["max"]
    db_change = after.shape["db_bytes"] - before.shape["db_bytes"]
    return {
        "before": before.shape,
        "after": after.shape,
        "budget_bytes": budget["max"],
        "seed_over_budget": seed_over_budget,
        "within_budget": within_budget,
        "evicted_item_count": evicted_count,
        "oldest_unpinned_evicted_first": oldest_first,
        "pins_untouched": pins_untouched,
        "db_bytes_change": db_change,
        "db_shrank": db_change < 0,
        "passed": (seed_over_budget and within_budget and oldest_first and pins_untouched
                   and after.shape["orphan_blob_count"] <= budget["orphan_blobs"]
                   and after.shape["missing_blob_count"] == 0 and db_change < 0),
    }


def installed_executable():
    verification = subprocess.run(
        ["/usr/bin/codesign", "--verify", "--strict",
         '-R=anchor apple generic and identifier "com.sunnybagal.orbit"', APP],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if verification.returncode:
        raise CheckError("A signed /Applications/Orbit.app is required.")
    with (APP / "Contents/Info.plist").open("rb") as info:
        metadata = plistlib.load(info)
    if metadata.get("OrbitSupportsRetentionCheck") is not True:
        raise CheckError("Install a signed Release Orbit build that supports the B13 check.")
    return APP / "Contents/MacOS/Orbit"


def run_check():
    executable = installed_executable()
    budget = json.loads((ROOT / "bench/budgets.json").read_text(encoding="utf-8"))[
        "budgets"]["B13_disk_after_eviction_bytes"]
    # Leave enough headroom for several oldest rows to be removed and DB pages reclaimed.
    seed_bytes = budget["max"] + budget["max"] // 10
    with tempfile.TemporaryDirectory(prefix="orbit-retention-") as temporary:
        store = Path(temporary).resolve() / "store"
        subprocess.run([
            "swift", "run", "--quiet",
            "--scratch-path", Path(temporary) / "build", "--cache-path", Path(temporary) / "cache",
            "--config-path", Path(temporary) / "config", "--security-path", Path(temporary) / "security", "--package-path", ROOT / "Packages/ClipCore",
            "--configuration", "release", "clipcore-ingest", "--bench-seed",
            "--db", store, "--retention-bytes", str(seed_bytes),
        ], check=True, stdout=subprocess.DEVNULL)
        before = snapshot(store)
        if before.shape["total_bytes"] <= budget["max"] or not before.shape["pin_count"]:
            raise CheckError("The synthetic seed must exceed the B13 disk budget and contain pins.")
        # The dedicated launch mode quits after its startup retention pass. Waiting on the
        # exact child avoids targeting another Orbit instance or reading while it writes.
        subprocess.run([
            executable, "--retention-check", "-OrbitStoreDirectory", store,
        ], check=True, timeout=120, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return summarize(before, snapshot(store), budget)


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False, description=__doc__)
    parser.add_argument("--owner-run", required=True, action="store_true",
                        help="run against the installed, signed Release app")
    parser.parse_args()
    try:
        orbit_work.begin("retention-check",
                         "B13 launches signed Orbit in retention-only mode on synthetic data. That child exits after eviction. No clipboard or UI.")
        report = run_check()
    except CheckError as error:
        print(f"retention-check: {error}", file=sys.stderr)
    except subprocess.TimeoutExpired:
        print("retention-check: Orbit did not finish its startup retention pass.", file=sys.stderr)
    except (OSError, ValueError, sqlite3.Error, subprocess.CalledProcessError) as error:
        print(f"retention-check: trial could not complete ({type(error).__name__}).", file=sys.stderr)
    else:
        print(json.dumps(report, indent=2, sort_keys=True))
        return 0 if report["passed"] else 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
