@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// A clear (Delete Last Hour, Clear History, Clear All) sets the persisted "rebuild pending"
/// flag in its own delete transaction, before its index rewrite, so a rewrite that fails is
/// retried at the next launch (Alpha decision 6, 2026-12-15). Generated 3-byte terms only.
@Suite("A clear whose index rewrite fails is retried at the next launch", .serialized)
struct ClearRebuildRetryTests {
  private enum FixtureError: Error { case unexpectedIngest }
  private static let removed = term(97)
  private static let pinned = term(109)
  private static let start = 1_800_000_000.0

  enum Command: String, CaseIterable, Sendable { case deleteLastHour, clearHistory, clearAll }

  private static func term(_ byte: UInt8) -> String {
    String(decoding: [UInt8](repeating: byte, count: 3), as: UTF8.self)
  }

  /// One unpinned entry to remove and one pinned entry (gone only with Clear All).
  private func makeStore() throws -> (URL, ClipStore) {
    let directory = try makeTemporaryStoreDirectory()
    let store = try ClipStore(directory: directory)
    _ = try ingest(store, Self.removed, change: 1)
    let pin = try ingest(store, Self.pinned, change: 2)
    try store.pin(pin)
    try #require(try segments(store, [Self.removed, Self.pinned]) == [1, 1])
    return (directory, store)
  }

  private func ingest(_ store: ClipStore, _ text: String, change: Int) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(text))])
    let result = try store.ingest(snapshot, context: CaptureContext(
      frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: Self.start + Double(change))))
    guard case .stored(let id) = result else { throw FixtureError.unexpectedIngest }
    return id
  }

  /// Index blocks holding each term (T24's detector).
  private func segments(_ store: ClipStore, _ terms: [String]) throws -> [Int] {
    try store.db.read { db in
      try terms.map {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0",
                         arguments: [$0]) ?? -1
      }
    }
  }

  private func run(_ command: Command, on store: ClipStore) throws {
    switch command {
    case .deleteLastHour: try store.deleteLastHour(endingAt: Date(timeIntervalSince1970: Self.start + 60))
    case .clearHistory: try store.clearHistory()
    case .clearAll: try store.clearAll()
    }
  }

  @Test("A failed rewrite after a clear leaves the flag set, and the next launch removes the terms",
        arguments: Command.allCases)
  func failedClearRewriteIsRetried(_ command: Command) throws {
    let directory: URL
    weak var closed: ClipStore?
    do {
      let (folder, store) = try makeStore()
      directory = folder
      closed = store
      let veto = RewriteVeto()
      try store.db.writeWithoutTransaction { $0.add(transactionObserver: veto, extent: .observerLifetime) }
      #expect(throws: (any Error).self) { try run(command, on: store) }
      #expect(veto.vetoed == 1, "exactly the index rewrite failed")
      #expect(try store.isSearchRebuildPending(), "the flag committed with the deletion")
      #expect(try segments(store, [Self.removed]) == [1], "the rewrite did not run")
    }
    defer { try? FileManager.default.removeItem(at: directory) }
    try #require(closed == nil, "The store must close before reopening")

    let store = try ClipStore(directory: directory)
    let queue = DispatchQueue(label: "t60.retry")
    let retry = SearchIndexRebuilder(store: store, queue: queue, schedule: { _, _ in })
    retry.launch()
    queue.sync {}
    #expect(try !store.isSearchRebuildPending())
    let pinStays = command != .clearAll
    #expect(try segments(store, [Self.removed, Self.pinned]) == [0, pinStays ? 1 : 0])
  }

  @Test("A clear whose rewrite succeeds leaves no flag behind", arguments: Command.allCases)
  func successfulClearClearsTheFlag(_ command: Command) throws {
    let (directory, store) = try makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    try run(command, on: store)
    #expect(try !store.isSearchRebuildPending())
    #expect(try segments(store, [Self.removed]) == [0])
  }

  @Test("A clear that removes nothing sets no flag")
  func emptyClearSetsNoFlag() throws {
    let (directory, store) = try makeStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    try store.clearHistory()
    let veto = RewriteVeto()
    try store.db.writeWithoutTransaction { $0.add(transactionObserver: veto, extent: .observerLifetime) }
    try store.clearHistory()  // only the pin is left, and it stays
    #expect(veto.vetoed == 0)
    #expect(try !store.isSearchRebuildPending())
  }
}

/// Rolls back every commit that changes the search index but not `item` (the rewrites).
private final class RewriteVeto: TransactionObserver, @unchecked Sendable {
  struct Vetoed: Error {}
  private let lock = NSLock()
  private var _vetoed = 0
  private var touchedItem = false
  private var touchedIndex = false
  var vetoed: Int { lock.withLock { _vetoed } }

  func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
  func databaseDidChange(with event: DatabaseEvent) {
    lock.withLock {
      if event.tableName == "item" { touchedItem = true }
      else if event.tableName.hasPrefix("item_fts") { touchedIndex = true }
    }
  }
  func databaseWillCommit() throws {
    let veto = lock.withLock {
      guard touchedIndex && !touchedItem else { return false }
      _vetoed += 1
      return true
    }
    if veto { throw Vetoed() }
  }
  func databaseDidCommit(_ db: Database) { reset() }
  func databaseDidRollback(_ db: Database) { reset() }
  private func reset() { lock.withLock { touchedItem = false; touchedIndex = false } }
}
