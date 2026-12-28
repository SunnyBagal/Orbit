import Darwin
import Foundation
import GRDB

/// Schema and connection setup. Every history read is keyset-paged (SPEC: DD-2).
enum Schema {
  static func makeQueue(at url: URL, blobs: BlobStore) throws -> DatabaseQueue {
    try prepareDatabaseFile(at: url)
    var config = Configuration()
    // GRDB enables WAL and sets synchronous=NORMAL for this connection.
    config.journalMode = .wal
    // The last Orbit may still be finishing with the file. `stopWaiting` ends this once it is open.
    config.busyMode = .timeout(2)
    config.prepareDatabase { db in
      // No-op once tables exist; set before the first migration creates any (SPEC: F028).
      try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
      try db.execute(sql: "PRAGMA secure_delete = ON")
      try db.execute(sql: "PRAGMA foreign_keys = ON")
    }
    let queue = try DatabaseQueue(path: url.path, configuration: config)
    try migrator(blobs: blobs).migrate(queue)
    try SearchIndex.ensureSecureDelete(queue)
    return queue
  }

  /// From here on a lock is an error at once: writes and checkpoints also run where nothing may wait.
  static func stopWaiting(_ queue: DatabaseQueue) throws {
    try queue.writeWithoutTransaction { try $0.execute(sql: "PRAGMA busy_timeout = 0") }
  }

  private static func prepareDatabaseFile(at url: URL) throws {
    // SQLite takes sidecar permissions from the database. Set them before opening it,
    // including when upgrading an existing store. O_CREAT preserves existing contents.
    let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { _ = close(descriptor) }
    guard fchmod(descriptor, 0o600) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  private static func migrator(blobs: BlobStore) -> DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1-items") { db in
      try db.execute(sql: """
        CREATE TABLE item (
          id TEXT PRIMARY KEY NOT NULL,
          panel TEXT NOT NULL,
          title TEXT NOT NULL,
          firstCopiedAt DOUBLE NOT NULL,
          lastCopiedAt DOUBLE NOT NULL,
          numberOfCopies INTEGER NOT NULL DEFAULT 1,
          sourceApp TEXT,
          pinOrder INTEGER
        );
        CREATE INDEX item_page ON item(panel, lastCopiedAt DESC, id DESC);
        CREATE TABLE representation (
          itemId TEXT NOT NULL REFERENCES item(id) ON DELETE CASCADE,
          ord INTEGER NOT NULL,
          pasteboardItem INTEGER NOT NULL DEFAULT 0,
          type TEXT NOT NULL,
          data BLOB NOT NULL,
          PRIMARY KEY (itemId, ord)
        );
        """)
    }
    migrator.registerMigration("v2-panel-stats") { db in
      try db.execute(sql: """
        CREATE TABLE panel_stats (
          panel TEXT PRIMARY KEY NOT NULL,
          itemCount INTEGER NOT NULL,
          version INTEGER NOT NULL
        ) WITHOUT ROWID;
        INSERT INTO panel_stats SELECT panel, COUNT(*), 0 FROM item GROUP BY panel;

        CREATE TRIGGER panel_stats_insert AFTER INSERT ON item BEGIN
          INSERT INTO panel_stats VALUES (NEW.panel, 1, 1)
          ON CONFLICT(panel) DO UPDATE SET itemCount = itemCount + 1, version = version + 1;
        END;

        CREATE TRIGGER panel_stats_delete AFTER DELETE ON item BEGIN
          UPDATE panel_stats SET itemCount = itemCount - 1, version = version + 1 WHERE panel = OLD.panel;
        END;

        CREATE TRIGGER panel_stats_update AFTER UPDATE OF id, panel, lastCopiedAt, title ON item BEGIN
          UPDATE panel_stats SET itemCount = itemCount - 1, version = version + 1
            WHERE panel = OLD.panel AND OLD.panel <> NEW.panel;
          INSERT INTO panel_stats VALUES (NEW.panel, 1, 1)
          ON CONFLICT(panel) DO UPDATE SET
            itemCount = itemCount + (OLD.panel <> NEW.panel), version = version + 1;
        END;
        """)
    }
    migrator.registerMigration("v3-content-hash") { db in
      try db.execute(sql: """
        ALTER TABLE item ADD COLUMN contentHash TEXT;
        CREATE INDEX item_content_hash ON item(contentHash);
        """)
      // Backfill in batches: never load every item at once (DD-2).
      while true {
        let ids = try String.fetchAll(db, sql: "SELECT id FROM item WHERE contentHash IS NULL LIMIT 200")
        if ids.isEmpty { break }
        for id in ids {
          let reps = try Row.fetchAll(
            db, sql: "SELECT pasteboardItem, type, data FROM representation WHERE itemId = ? ORDER BY ord",
            arguments: [id]
          ).map { (item: $0["pasteboardItem"] as Int, type: $0["type"] as String, data: $0["data"] as Data) }
          try db.execute(sql: "UPDATE item SET contentHash = ? WHERE id = ?", arguments: [ContentHash.of(reps), id])
        }
      }
    }
    migrator.registerMigration("v4-representation-blobs") { db in
      try db.execute(sql: """
        ALTER TABLE representation ADD COLUMN blobHash TEXT;
        CREATE INDEX representation_blob_hash ON representation(blobHash) WHERE blobHash IS NOT NULL;
        """)
      // Externalize existing large text and private types a row at a time.
      // Files are reusable if SQLite rolls the migration back and it is retried.
      var cursor: Int64 = 0
      while let row = try Row.fetchOne(db, sql: """
        SELECT rowid, data FROM representation WHERE rowid > ? AND length(data) > ? ORDER BY rowid LIMIT 1
        """, arguments: [cursor, BlobStore.inlineLimit]) {
        cursor = row["rowid"]
        let data: Data = row["data"]
        let staged = try blobs.stage(data)
        defer { blobs.discard(staged) }
        try blobs.publish(staged, data: data)
        try db.execute(sql: "UPDATE representation SET data = ?, blobHash = ? WHERE rowid = ?",
                       arguments: [Data(), staged.hash, cursor])
      }
    }
    migrator.registerMigration("v5-search") { db in
      try SearchIndex.createTables(db)
      // Index existing items in batches: never load every item at once (DD-2).
      while true {
        let rows = try Row.fetchAll(db, sql: """
          SELECT id, panel, title FROM item WHERE id NOT IN (SELECT itemId FROM item_search) LIMIT 200
          """)
        if rows.isEmpty { break }
        for row in rows {
          let id: String = row["id"]
          // One file that is missing must not keep the whole history shut. `text` puts the title in, which the row still shows.
          let reps = try Row.fetchAll(db, sql: """
            SELECT pasteboardItem, type, data, blobHash FROM representation
            WHERE itemId = ? AND type IN (?, ?, ?, ?) ORDER BY pasteboardItem, ord
            """, arguments: [id, PasteboardTypes.plainText, PasteboardTypes.rtf, PasteboardTypes.html, PasteboardTypes.fileURL]
          ).map { rep -> (item: Int, type: String, data: Data) in
            guard let hash = rep["blobHash"] as String? else { return (rep["pasteboardItem"], rep["type"], rep["data"]) }
            return (rep["pasteboardItem"], rep["type"], (try? blobs.read(hash)) ?? Data())
          }
          let panel = Panel(rawValue: row["panel"]) ?? .text
          try SearchIndex.write(db, itemID: id, text: SearchIndex.text(panel: panel, title: row["title"], representations: reps))
        }
      }
    }
    migrator.registerMigration("v6-pin-indexes") { db in
      // Pins per panel, and the newest unpinned items (quick slots, initial selection),
      // stay index reads at 100,000 rows.
      try db.execute(sql: """
        CREATE INDEX item_pins ON item(panel, pinOrder) WHERE pinOrder IS NOT NULL;
        CREATE INDEX item_newest_unpinned ON item(lastCopiedAt DESC, id DESC) WHERE pinOrder IS NULL;
        """)
    }
    return migrator
  }
}

extension ItemSummary {
  init(row: Row, representationTypes: [String]) {
    self.init(
      id: ItemID(row["id"]),
      panel: Panel(rawValue: row["panel"]) ?? .text,
      title: row["title"],
      isPinned: (row["pinOrder"] as Int?) != nil,
      firstCopiedAt: Date(timeIntervalSince1970: row["firstCopiedAt"]),
      lastCopiedAt: Date(timeIntervalSince1970: row["lastCopiedAt"]),
      numberOfCopies: row["numberOfCopies"],
      representationTypes: representationTypes,
      sourceApp: row["sourceApp"]
    )
  }
}
