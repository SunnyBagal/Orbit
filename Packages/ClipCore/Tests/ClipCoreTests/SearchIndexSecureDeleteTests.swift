@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Opening a store restores the FTS5 `secure-delete` option without touching history.
/// The option is a setting: none of these tests claims that deleted terms leave the index.
@Suite("Search index secure-delete setting")
struct SearchIndexSecureDeleteTests {
  private enum Setting: Equatable { case unset, off, on, other }

  private func setting(_ db: GRDB.Database) throws -> Setting {
    switch try Int.fetchAll(db, sql: "SELECT v FROM item_fts_config WHERE k = 'secure-delete'") {
    case []: .unset
    case [0]: .off
    case [1]: .on
    default: .other
    }
  }

  private func turnOff(_ db: GRDB.Database) throws {
    try db.execute(sql: "INSERT INTO item_fts(item_fts, rank) VALUES ('secure-delete', 0)")
  }

  private func totalChanges(_ queue: DatabaseQueue) throws -> Int? {
    try queue.read { try Int.fetchOne($0, sql: "SELECT total_changes()") }
  }

  /// A bare FTS5 table under the index's name, whose option was never set.
  private func makeBareIndex(_ queue: DatabaseQueue) throws {
    try queue.write { db in
      try db.execute(sql: "CREATE VIRTUAL TABLE item_fts USING fts5(text, tokenize='trigram')")
    }
  }

  private struct History: Equatable {
    let ids: [ItemID]
    let pins: [ItemID]
    let ftsHits: [ItemID]
    let previewHits: [ItemID]
    let pinnedHits: [ItemID]
    let migrations: Int?
  }

  private func history(_ store: ClipStore) throws -> History {
    let fts = try store.search("synthetic", in: .text)
    return History(
      ids: try store.allItems(.text).map(\.id),
      pins: try store.pins(.text).map(\.id),
      ftsHits: fts.unpinned.items.map(\.id),
      previewHits: try store.search("sy", in: .text).unpinned.items.map(\.id),
      pinnedHits: fts.pins.map(\.id),
      migrations: try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM grdb_migrations") })
  }

  /// Fills a store with one pinned and two unpinned items, then closes it.
  private func makeClosedStore(in directory: URL, clock: Clock) throws -> History {
    weak var closed: ClipStore?
    let before: History
    do {
      let store = try ClipStore(directory: directory)
      closed = store
      let pinned = try #require(try store.copyText("synthetic pinned entry", clock: clock).itemID)
      try store.pin(pinned)
      try store.copyText("synthetic first entry", clock: clock)
      try store.copyText("synthetic second entry", clock: clock)
      before = try history(store)
    }
    try #require(closed == nil, "The store must be closed before it is opened again")
    let filled = before.ids.count == 3 && before.pins.count == 1 && before.pinnedHits.count == 1
      && before.ftsHits.count == 2 && before.previewHits.count == 2
    try #require(filled, "The fixture must hold searchable history")
    return before
  }

  @Test("Opening a filled store with the option off turns it on and keeps history and search")
  func knownOffIsRestored() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Clock()
    let before = try makeClosedStore(in: directory, clock: clock)
    do {
      let editor = try DatabaseQueue(path: directory.appendingPathComponent("orbit.sqlite").path)
      try editor.write(turnOff)
      try #require(try editor.read(setting) == .off)
      try editor.close()
    }

    let store = try ClipStore(directory: directory)
    #expect(try store.db.read(setting) == .on)
    let unchanged = try history(store) == before
    #expect(unchanged)

    // The repaired index still takes deletes and new copies.
    try store.delete(try #require(before.ftsHits.first))
    try store.copyText("synthetic later entry", clock: clock)
    let after = try history(store)
    #expect(after.ids.count == 3)
    #expect(after.ftsHits.count == 2)
    #expect(after.ftsHits.contains(try #require(before.ftsHits.last)))
    #expect(after.pinnedHits == before.pinnedHits)
    #expect(try store.db.read(setting) == .on)
  }

  @Test("Opening a filled store repeatedly keeps the option on and history unchanged")
  func repeatedOpens() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let before = try makeClosedStore(in: directory, clock: Clock())
    for _ in 0..<3 {
      weak var closed: ClipStore?
      do {
        let store = try ClipStore(directory: directory)
        closed = store
        #expect(try store.db.read(setting) == .on)
        let unchanged = try history(store) == before
        #expect(unchanged)
      }
      try #require(closed == nil)
    }
  }

  @Test("An option that was never set is turned on once, then left alone")
  func unsetIsTurnedOnOnce() throws {
    let queue = try DatabaseQueue()
    try makeBareIndex(queue)
    try #require(try queue.read(setting) == .unset)
    let start = try #require(try totalChanges(queue))

    try SearchIndex.ensureSecureDelete(queue)
    #expect(try queue.read(setting) == .on)
    let repaired = try #require(try totalChanges(queue))
    try #require(repaired > start, "The counter must see the repair's write")

    try SearchIndex.ensureSecureDelete(queue)
    #expect(try queue.read(setting) == .on)
    #expect(try totalChanges(queue) == repaired)
  }

  @Test("A supported SQLite that can't write the option reports the error")
  func failedRepairThrows() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("index.sqlite").path
    let writable = try DatabaseQueue(path: path)
    try makeBareIndex(writable)
    try writable.write(turnOff)
    try writable.close()

    var configuration = Configuration()
    configuration.readonly = true
    let queue = try DatabaseQueue(path: path, configuration: configuration)
    #expect(throws: DatabaseError.self) { try SearchIndex.ensureSecureDelete(queue) }
    #expect(try queue.read(setting) == .off)
  }

  @Test("A SQLite without the option is left as it is, without an error")
  func unsupportedVersionIsSkipped() throws {
    #expect(!SearchIndex.supportsSecureDelete(sqliteVersion: 3_041_002))
    #expect(SearchIndex.supportsSecureDelete(sqliteVersion: 3_042_000))
    #expect(SearchIndex.supportsSecureDelete())

    let queue = try DatabaseQueue()
    try makeBareIndex(queue)
    try SearchIndex.ensureSecureDelete(queue, sqliteVersion: 3_041_002)
    #expect(try queue.read(setting) == .unset)
  }
}
