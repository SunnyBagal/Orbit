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
