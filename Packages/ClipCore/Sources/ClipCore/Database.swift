import Foundation
import GRDB

/// Schema and connection setup. Every history read is keyset-paged (SPEC: DD-2).
enum Schema {
  static func makeQueue(at url: URL) throws -> DatabaseQueue {
    var config = Configuration()
    config.prepareDatabase { db in
      // No-op once tables exist; set before the first migration creates any (SPEC: F028).
      try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
      try db.execute(sql: "PRAGMA secure_delete = ON")
      try db.execute(sql: "PRAGMA foreign_keys = ON")
    }
    let queue = try DatabaseQueue(path: url.path, configuration: config)
    try migrator.migrate(queue)
    return queue
  }

  static var migrator: DatabaseMigrator {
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
