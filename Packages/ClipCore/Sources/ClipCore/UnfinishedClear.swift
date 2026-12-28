import Foundation
import GRDB

/// On a full disk Clear All and Clear History go in parts: see `removing`. A note in the database, written with the
/// first part and removed with the last, lets the next launch go on if Orbit ends in between.
///
/// It names the newest clip's date instead of every clip, as a full disk has no room for a long list. A clip that is
/// saved or copied again later is newer, so it stays whatever becomes of the note.
extension ClipStore {
  static func noteClear(_ db: GRDB.Database, keepsPins: Bool) throws {
    try endClearNote(db)
    try db.execute(sql: "CREATE TABLE unfinished_clear (keepsPins INTEGER NOT NULL, newest DOUBLE NOT NULL)")
    try db.execute(sql: "INSERT INTO unfinished_clear SELECT ?, IFNULL(MAX(lastCopiedAt), 0) FROM item", arguments: [keepsPins])
  }

  static func endClearNote(_ db: GRDB.Database) throws {
    try db.execute(sql: "DROP TABLE IF EXISTS unfinished_clear")
  }

  /// The clear was refused and the person is told, so what is left stays until they ask again.
  func forgetClear() { try? db.write(Self.endClearNote) }

  /// At launch, before anything new can be saved. If the store refuses, the history opens and the next launch tries again.
  func resumeClear() {
    guard let note = try? db.read({ db in
      try db.tableExists("unfinished_clear") ? Row.fetchOne(db, sql: "SELECT keepsPins, newest FROM unfinished_clear") : nil
    }) else { return }
    let which = "FROM item WHERE lastCopiedAt <= ?" + (note["keepsPins"] ? " AND pinOrder IS NULL" : "")
    let newest = note["newest"] as Double
    do {
      try removing({ try String.fetchAll($0, sql: "SELECT id \(which)", arguments: [newest]) }) { db in
        try db.execute(sql: "DELETE \(which)", arguments: [newest])
        try SearchIndex.setRebuildPending(db, true)
        try Self.endClearNote(db)
      }
      try rebuildSearchIndexIfPending()
    } catch {}
    checkpointAfterRemoval()
  }
}
