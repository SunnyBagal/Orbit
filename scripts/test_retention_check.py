import json
import sqlite3
import subprocess
import tempfile
import unittest
from contextlib import closing
from pathlib import Path

from retention_check import ROOT, snapshot, summarize


BUDGET = {"max": 31_000, "orphan_blobs": 0, "pins_untouched": True}


class RetentionFixtureTests(unittest.TestCase):
    def setUp(self):
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.database = self.directory / "orbit.sqlite"
        self.blobs = self.directory / "blobs"
        self.thumbnails = self.directory / "thumbnails"
        self.blobs.mkdir()
        self.thumbnails.mkdir()
        self.pin, self.old, self.new = (char * 64 for char in "abc")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.executescript("""
                PRAGMA page_size = 4096;
                PRAGMA auto_vacuum = INCREMENTAL;
                CREATE TABLE item (id TEXT PRIMARY KEY, lastCopiedAt REAL, pinOrder INTEGER);
                CREATE TABLE representation (itemId TEXT, blobHash TEXT, data BLOB,
                                             ord INTEGER DEFAULT 0, type TEXT DEFAULT 'fixture');
                INSERT INTO item VALUES ('pin', 1, 1), ('first', 2, NULL),
                                        ('second', 2, NULL), ('last', 3, NULL);
            """)
            db.executemany("INSERT INTO representation (itemId, blobHash, data) VALUES (?, ?, zeroblob(?))", [
                ("pin", self.pin, 0), ("first", self.old, 16_000),
                ("second", self.new, 0), ("last", self.new, 0),
            ])
        for blob_hash, size in [(self.pin, 300), (self.old, 8_000), (self.new, 100)]:
            (self.blobs / blob_hash).write_bytes(bytes(size))
        (self.thumbnails / self.new).write_bytes(bytes(10))
        (self.blobs / ".pending-fixture").write_bytes(bytes(5_000))
        self.before = snapshot(self.directory)

    def evict(self, item, *, reclaim=True):
        with closing(sqlite3.connect(self.database)) as db:
            with db:
                db.execute("DELETE FROM representation WHERE itemId = ?", (item,))
                db.execute("DELETE FROM item WHERE id = ?", (item,))
            if reclaim:
                while db.execute("PRAGMA freelist_count").fetchone()[0]:
                    db.execute("PRAGMA incremental_vacuum").fetchall()

    def report(self):
        return summarize(self.before, snapshot(self.directory), BUDGET)

    def test_budget_and_order_pass_after_oldest_unpinned_row_is_evicted(self):
        self.evict("first")
        (self.blobs / self.old).unlink()
        report = self.report()
        self.assertTrue(report["passed"])
        self.assertTrue(report["seed_over_budget"])
        self.assertTrue(report["within_budget"])
        self.assertTrue(report["oldest_unpinned_evicted_first"])
        self.assertTrue(report["pins_untouched"])
        self.assertLess(report["db_bytes_change"], 0)
        self.assertEqual(report["before"]["blob_bytes"], 8_410)
        self.assertEqual(report["after"]["blob_bytes"], 410)
        self.assertEqual(report["before"]["item_count"], 4)
        self.assertEqual(report["after"]["item_count"], 3)
        self.assertEqual(report["after"]["pin_count"], 1)
        output = json.dumps(report)
        for private in (self.pin, self.old, self.new, '"first"', '"second"', '"last"'):
            self.assertNotIn(private, output)

    def test_orphan_remains_and_database_has_not_shrunk(self):
        self.evict("first", reclaim=False)
        report = self.report()
        self.assertFalse(report["passed"])
        self.assertEqual(report["after"]["orphan_blob_count"], 1)
        self.assertEqual(report["db_bytes_change"], 0)

    def test_wrong_tie_break_order_and_changed_pin_order(self):
        self.evict("second")
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE item SET pinOrder = 2 WHERE id = 'pin'")
        report = self.report()
        self.assertFalse(report["passed"])
        self.assertFalse(report["oldest_unpinned_evicted_first"])
        self.assertFalse(report["pins_untouched"])
        self.assertFalse(report["within_budget"])

    def test_extra_items_cannot_pass_as_retention_and_missing_pin_blob_fails(self):
        self.evict("first")
        (self.blobs / self.old).unlink()
        (self.blobs / self.pin).unlink()
        with closing(sqlite3.connect(self.database)) as db, db:
            db.execute("INSERT INTO item VALUES ('unexpected', 4, NULL)")
        report = self.report()
        self.assertFalse(report["passed"])
        self.assertFalse(report["oldest_unpinned_evicted_first"])
        self.assertFalse(report["pins_untouched"])
        self.assertEqual(report["after"]["missing_blob_count"], 1)

    def test_no_eviction_is_not_a_pass(self):
        report = self.report()
        self.assertFalse(report["passed"])
        self.assertFalse(report["oldest_unpinned_evicted_first"])
        self.assertEqual(report["evicted_item_count"], 0)

    def test_wal_bytes_and_committed_rows_are_seen_read_only(self):
        with closing(sqlite3.connect(self.database)) as writer:
            writer.execute("PRAGMA journal_mode = WAL").fetchone()
            with writer:
                writer.execute("INSERT INTO item VALUES ('wal-fixture', 4, NULL)")
            wal = self.database.with_name("orbit.sqlite-wal")
            before = wal.stat().st_size
            observed = snapshot(self.directory)
            self.assertGreater(before, 0)
            self.assertEqual(observed.shape["wal_bytes"], before)
            self.assertEqual(observed.shape["item_count"], 5)
            self.assertEqual(wal.stat().st_size, before)


class RetentionSeedFixtureTests(unittest.TestCase):
    def test_small_cli_seed_exceeds_requested_blob_size_and_pins_first_and_last(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary).resolve() / "fixture"
            result = subprocess.run([
                "swift", "run", "--quiet", "--package-path", ROOT / "Packages/ClipCore",
                "--configuration", "release", "clipcore-ingest", "--bench-seed",
                "--db", directory, "--retention-bytes", "25000000",
            ], check=True, capture_output=True)
            observed = snapshot(directory)
            self.assertEqual(json.loads(result.stdout)["itemCounts"], {"text": 7})
            self.assertEqual(observed.shape["blob_bytes"], 28_000_000)
            self.assertEqual(observed.shape["pin_count"], 2)
            self.assertEqual(observed.shape["orphan_blob_count"], 0)
            self.assertEqual(observed.shape["missing_blob_count"], 0)
            self.assertEqual(len(observed.unpinned), 5)
            self.assertEqual({row[2] for row in observed.pins}, {1_700_000_000, 1_700_000_006})
            seal = json.loads((directory / ".orbit-bench.json").read_text(encoding="utf-8"))
            self.assertEqual(seal["itemCount"], 7)


if __name__ == "__main__":
    unittest.main()
