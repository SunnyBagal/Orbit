import Foundation
import GRDB

/// On a full disk Clear All and Clear History go in parts: see `removing`. A note in the database, written with the
/// first part and removed with the last, tells the next launch if Orbit ended in between.
///
/// It only says that a clear didn't finish. Nothing goes because of it: what the person wants to keep can have
/// changed since then, so the app asks, and a yes is a new clear.
extension ClipStore {
  static func noteClear(_ db: GRDB.Database, keepsPins: Bool) throws {
    try endClearNote(db)
    try db.execute(sql: "CREATE TABLE unfinished_clear (keepsPins INTEGER NOT NULL)")
    try db.execute(sql: "INSERT INTO unfinished_clear VALUES (?)", arguments: [keepsPins])
  }

  static func endClearNote(_ db: GRDB.Database) throws {
    try db.execute(sql: "DROP TABLE IF EXISTS unfinished_clear")
  }

  /// The clear that didn't finish, and how many clips it would remove now, which can be none. Nil if there is no such clear.
  public func unfinishedClear() throws -> (command: ClearCommand, clipsLeft: Int)? {
    try db.read { db in
      guard try db.tableExists("unfinished_clear"),
            let keepsPins = try Bool.fetchOne(db, sql: "SELECT keepsPins FROM unfinished_clear") else { return nil }
      let left = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item" + (keepsPins ? " WHERE pinOrder IS NULL" : "")) ?? 0
      return (keepsPins ? .clearHistory : .clearAll, left)
    }
  }

  /// The person knows: the clear was refused, or they keep what is left. If the store refuses this, they are only asked once more.
  public func forgetUnfinishedClear() { try? db.write(Self.endClearNote) }
}
