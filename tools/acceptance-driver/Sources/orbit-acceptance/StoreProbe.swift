import AcceptanceChecks
import DriverCore
import Foundation
import SQLite3

/// The test copy's store, opened read-only (`file:…?mode=ro`). Runs only `StoreQueries`: IDs,
/// timestamps, counts, pin state and byte sizes. Never titles or representation bytes.
final class StoreProbe {
  struct Item: Equatable {
    let id: String
    let panel: String
    let firstCopiedAt: Double
    let lastCopiedAt: Double
    let copies: Int
    let pinned: Bool
  }

  struct Failure: Error { let reason: String }

  private var db: OpaquePointer?

  private let directory: URL

  /// The confirmed test copy's store. There is no way to name another one.
  init(_ copy: TestCopy.Confirmed) throws {
    directory = URL(fileURLWithPath: copy.place.storeFolder, isDirectory: true)
    let file = directory.appendingPathComponent("orbit.sqlite")
    guard FileManager.default.fileExists(atPath: file.path) else { throw Failure(reason: "Orbit's store not found") }
    // mode=ro first in the query (CLAUDE.md); the flags say the same.
    let uri = file.absoluteString + "?mode=ro"
    guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
      sqlite3_close(db)
      db = nil
      throw Failure(reason: "could not open Orbit's store read-only")
    }
    sqlite3_busy_timeout(db, 500)
  }

  deinit { sqlite3_close(db) }

  private enum Bind { case text(String), real(Double) }

  private func query<T>(_ sql: String, _ binds: [Bind], row: (OpaquePointer) -> T) throws -> [T] {
    precondition(StoreQueries.all.contains(sql), "the driver runs only StoreQueries")
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
      throw Failure(reason: "store query failed to prepare")
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (offset, bind) in binds.enumerated() {
      let index = Int32(offset + 1)
      switch bind {
      case .text(let value): sqlite3_bind_text(statement, index, value, -1, transient)
      case .real(let value): sqlite3_bind_double(statement, index, value)
      }
    }
    var rows: [T] = []
    while true {
      let step = sqlite3_step(statement)
      if step == SQLITE_DONE { break }
      guard step == SQLITE_ROW else { throw Failure(reason: "store query failed") }
      rows.append(row(statement))
    }
    return rows
  }

  private static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
  }

  private static func item(_ statement: OpaquePointer) -> Item {
    Item(id: text(statement, 0), panel: text(statement, 1),
         firstCopiedAt: sqlite3_column_double(statement, 2), lastCopiedAt: sqlite3_column_double(statement, 3),
         copies: Int(sqlite3_column_int64(statement, 4)), pinned: sqlite3_column_int64(statement, 5) != 0)
  }

  private func count(_ sql: String, _ binds: [Bind] = []) throws -> Int {
    try query(sql, binds) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
  }

  func itemCount() throws -> Int { try count(StoreQueries.itemCount) }

  /// A023: rows holding the driver's own marker `key` (counts only).
  func markerCounts(_ key: String) throws -> (items: Int, index: Int) {
    let like = MarkedCopies.likePattern(key)
    let items = try count(StoreQueries.markerItemRows, [.text(like)])
    let index = try count(StoreQueries.markerIndexRows, [.text(MarkedCopies.ftsPhrase(key))])
      + count(StoreQueries.markerPreviewRows, [.text(like)])
    return (items, index)
  }

  /// Rows holding `key`, the driver's own marker (a count only).
  func markedItems(_ key: String) throws -> Int {
    try count(StoreQueries.markerItemRows, [.text(MarkedCopies.likePattern(key))])
  }

  /// IDs of the items copied after `time`.
  func capturedIDs(after time: Double) throws -> [String] {
    try query(StoreQueries.capturedSince, [.real(time)]) { Self.text($0, 0) }
  }

  func itemCount(panel: String) throws -> Int { try count(StoreQueries.panelItemCount, [.text(panel)]) }

  /// Whether Orbit's blob store holds a file with this name (existence only, never opened).
  func blobExists(_ name: String) -> Bool {
    guard name.count == 64, name.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return false }
    return FileManager.default.fileExists(atPath: directory.appendingPathComponent("blobs/\(name)").path)
  }

  func newestItem() throws -> Item? { try query(StoreQueries.newestItem, [], row: Self.item).first }

  func item(_ id: String) throws -> Item? { try query(StoreQueries.itemByID, [.text(id)], row: Self.item).first }

  func plainTextBytes(_ id: String) throws -> Int { try count(StoreQueries.plainTextBytes, [.text(id)]) }

  func representations(_ id: String, type: String) throws -> Int {
    try count(StoreQueries.representationCount, [.text(id), .text(type)])
  }

  /// (id, panel) for ⌘1–9, newest first.
  func quickSlots() throws -> [(id: String, panel: String)] {
    try query(StoreQueries.quickSlots, []) { (Self.text($0, 0), Self.text($0, 1)) }
  }

  func pinnedIDs() throws -> Set<String> { Set(try query(StoreQueries.pinnedIDs, []) { Self.text($0, 0) }) }

  func pinCount(panel: String) throws -> Int { try count(StoreQueries.pinCount, [.text(panel)]) }

  /// A panel's unpinned item IDs, newest first (up to 12).
  func unpinnedIDs(panel: String) throws -> [String] {
    try query(StoreQueries.unpinnedInPanel, [.text(panel)]) { Self.text($0, 0) }
  }

  /// A panel's pinned item IDs in display order.
  func pinnedIDs(panel: String) throws -> [String] {
    try query(StoreQueries.pinsInPanel, [.text(panel)]) { Self.text($0, 0) }
  }

  /// Position of an unpinned item among its panel's unpinned items, newest first.
  func unpinnedRank(_ item: Item) throws -> Int {
    try count(StoreQueries.unpinnedRank, [.text(item.panel), .real(item.lastCopiedAt), .text(item.id)])
  }
}

extension StoreProbe: ClipStoreReads {
  func newestCopyTime() throws -> Double? { try newestItem()?.lastCopiedAt }
  func quickSlotIDs() throws -> [String] { try quickSlots().map(\.id) }
}
