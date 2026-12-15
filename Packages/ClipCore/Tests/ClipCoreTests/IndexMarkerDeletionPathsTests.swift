@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Deleted search terms leave the index segments after every user-initiated deletion,
/// including Delete Last Hour and a store upgraded from the historical v4 schema, and only
/// after those: retention leaves the index as it is. Generated three-byte terms only.
/// A zero marker count is a narrow detector result, never proof of secure erasure.
@Suite("Index markers after user deletions", .serialized)
struct IndexMarkerDeletionPathsTests {
  private enum FixtureError: Error { case unexpectedIngest, missingAggregate }
  private struct Counts: Equatable {
    let removedHits: Int
    let keptHits: Int
    let removedSegments: Int
    let keptSegments: Int
    let absentSegments: Int
    let items: Int
  }

  private static let removedTerm = term(97)
  private static let keptTerm = term(109)
  private static let absentTerm = term(122)
  private static let start = 1_800_000_000.0

  private static func term(_ byte: UInt8) -> String {
    String(decoding: [UInt8](repeating: byte, count: 3), as: UTF8.self)
  }

  private func ingest(_ store: ClipStore, _ text: String, change: Int, at time: Double) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(text))])
    let result = try store.ingest(snapshot, context: CaptureContext(
      frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: time)))
    guard case .stored(let id) = result else { throw FixtureError.unexpectedIngest }
    return id
  }

  private func hits(_ store: ClipStore, _ query: String) throws -> Int {
    let page = try store.search(query, in: .text)
    return page.pins.count + page.unpinned.items.count
  }

  private func counts(_ store: ClipStore) throws -> Counts {
    let removedHits = try hits(store, Self.removedTerm)
    let keptHits = try hits(store, Self.keptTerm)
    return try store.db.read { db in
      func scalar(_ sql: String, _ args: StatementArguments = []) throws -> Int {
        guard let n = try Int.fetchOne(db, sql: sql, arguments: args) else { throw FixtureError.missingAggregate }
        return n
      }
      func marker(_ term: String) throws -> Int {
        try scalar("SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0", [term])
      }
      return Counts(removedHits: removedHits, keptHits: keptHits,
                    removedSegments: try marker(Self.removedTerm), keptSegments: try marker(Self.keptTerm),
                    absentSegments: try marker(Self.absentTerm), items: try scalar("SELECT count(*) FROM item"))
    }
  }

  private func indexOptionOn(_ store: ClipStore) throws -> Bool {
    try store.db.read { db in
      try Int.fetchOne(db, sql: "SELECT v FROM item_fts_config WHERE k = 'secure-delete'") == 1
    }
  }

  /// Both terms searchable and detectable, the never-inserted control absent.
  private func requireBefore(_ c: Counts) throws {
    try #require(c.items == 2 && c.removedHits == 1 && c.keptHits == 1)
    try #require(c.removedSegments > 0 && c.keptSegments > 0 && c.absentSegments == 0,
                 "The detector must see both inserted terms and not the control")
  }

  /// The removed term is gone from search and segments; the kept control is intact.
  private func expectRemoved(_ c: Counts, stage: String) {
    print("T56 stage=\(stage) items=\(c.items) removed_hits=\(c.removedHits) kept_hits=\(c.keptHits) removed_segments=\(c.removedSegments) kept_segments=\(c.keptSegments) absent_segments=\(c.absentSegments)")
    #expect(c.items == 1 && c.removedHits == 0 && c.keptHits == 1)
    #expect(c.keptSegments > 0 && c.absentSegments == 0)
    #expect(c.removedSegments == 0, "The deleted term should leave the index segments")
  }

  /// Runs `body` on a store, closes it, reopens it and returns the reopened counts.
  private func reopenCounts(_ directory: URL) throws -> Counts {
    let store = try ClipStore(directory: directory)
    #expect(try indexOptionOn(store))
    return try counts(store)
  }

  @Test("Delete Last Hour removes the hour's markers and keeps an older entry")
  func deleteLastHour() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    weak var first: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      first = store
      _ = try ingest(store, Self.keptTerm, change: 1, at: Self.start)
      _ = try ingest(store, Self.removedTerm, change: 2, at: Self.start + 7_200)
      try requireBefore(try counts(store))
      try store.deleteLastHour(endingAt: Date(timeIntervalSince1970: Self.start + 7_210))
      expectRemoved(try counts(store), stage: "delete_last_hour_committed")
    }
    try #require(first == nil, "The store must close before reopening")
    expectRemoved(try reopenCounts(directory), stage: "delete_last_hour_reopened")
  }

  @Test("Clear All leaves no marker of either entry")
  func clearAll() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    weak var first: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      first = store
      let kept = try ingest(store, Self.keptTerm, change: 1, at: Self.start)
      _ = try ingest(store, Self.removedTerm, change: 2, at: Self.start + 1)
      try store.pin(kept)
      try requireBefore(try counts(store))
      try store.clearAll()
      let after = try counts(store)
      #expect(after.items == 0 && after.removedHits == 0 && after.keptHits == 0)
      #expect(after.removedSegments == 0 && after.keptSegments == 0 && after.absentSegments == 0)
    }
    try #require(first == nil, "The store must close before reopening")
    let final = try reopenCounts(directory)
    print("T56 stage=clear_all_reopened items=\(final.items) removed_segments=\(final.removedSegments) kept_segments=\(final.keptSegments)")
    #expect(final.items == 0 && final.removedSegments == 0 && final.keptSegments == 0)
  }

  // MARK: Upgraded historical store

  /// A store as the v4 schema left it: no search tables, two unpinned text items.
  private func makeV4Store(_ directory: URL) throws {
    let queue = try DatabaseQueue(path: directory.appendingPathComponent("orbit.sqlite").path)
    try queue.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
      try db.execute(sql: """
        CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
        CREATE TABLE item (
          id TEXT PRIMARY KEY NOT NULL, panel TEXT NOT NULL, title TEXT NOT NULL,
          firstCopiedAt DOUBLE NOT NULL, lastCopiedAt DOUBLE NOT NULL,
          numberOfCopies INTEGER NOT NULL DEFAULT 1, sourceApp TEXT, pinOrder INTEGER);
        CREATE INDEX item_page ON item(panel, lastCopiedAt DESC, id DESC);
        CREATE TABLE representation (
          itemId TEXT NOT NULL REFERENCES item(id) ON DELETE CASCADE, ord INTEGER NOT NULL,
          pasteboardItem INTEGER NOT NULL DEFAULT 0, type TEXT NOT NULL, data BLOB NOT NULL,
          PRIMARY KEY (itemId, ord));
        CREATE TABLE panel_stats (
          panel TEXT PRIMARY KEY NOT NULL, itemCount INTEGER NOT NULL, version INTEGER NOT NULL
        ) WITHOUT ROWID;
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
        ALTER TABLE item ADD COLUMN contentHash TEXT;
        CREATE INDEX item_content_hash ON item(contentHash);
        ALTER TABLE representation ADD COLUMN blobHash TEXT;
        CREATE INDEX representation_blob_hash ON representation(blobHash) WHERE blobHash IS NOT NULL;
        INSERT INTO grdb_migrations VALUES
          ('v1-items'), ('v2-panel-stats'), ('v3-content-hash'), ('v4-representation-blobs');
        """)
      for (offset, text) in [Self.keptTerm, Self.removedTerm].enumerated() {
        let id = "t56-v4-\(offset)"
        let data = Data(text.utf8)
        let hash = ContentHash.of([(item: 0, type: PasteboardTypes.plainText, data: data)])
        let time = Self.start + Double(offset)
        try db.execute(sql: """
          INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, contentHash)
          VALUES (?, 'text', ?, ?, ?, ?)
          """, arguments: [id, text, time, time, hash])
        try db.execute(sql: "INSERT INTO representation (itemId, ord, type, data) VALUES (?, 0, ?, ?)",
                       arguments: [id, PasteboardTypes.plainText, data])
      }
    }
    try queue.close()
  }

  @Test("A store upgraded from v4 drops a deleted entry's markers")
  func upgradedHistoricalStore() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try makeV4Store(directory)
    weak var first: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      first = store
      let migrations = try store.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM grdb_migrations") }
      try #require(migrations == 6, "The fixture must upgrade from v4")
      #expect(try indexOptionOn(store))
      try requireBefore(try counts(store))
      try store.delete(ItemID("t56-v4-1"))
      // A single delete's rewrite is batched (owner decision 2026-12-15, item 3): settle it.
      try #require(try store.rebuildSearchIndexIfPending())
      expectRemoved(try counts(store), stage: "upgraded_delete_settled")
    }
    try #require(first == nil, "The store must close before reopening")
    expectRemoved(try reopenCounts(directory), stage: "upgraded_delete_reopened")
  }

  // MARK: Failure and scope

  /// Makes every index rewrite fail: a commit that changes the index without changing
  /// `item` is rolled back. Deletes, clears and ingests change `item`, so they still commit.
  @discardableResult
  private func failRewrites(in store: ClipStore) throws -> RewriteVeto {
    let veto = RewriteVeto()
    try store.db.writeWithoutTransaction { $0.add(transactionObserver: veto, extent: .observerLifetime) }
    return veto
  }

  @Test("A failed index rewrite reports an error after Delete Last Hour has committed")
  func failedRewriteKeepsTheDeletion() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    _ = try ingest(store, Self.keptTerm, change: 1, at: Self.start)
    _ = try ingest(store, Self.removedTerm, change: 2, at: Self.start + 7_200)
    try requireBefore(try counts(store))
    let veto = try failRewrites(in: store)
    let end = Date(timeIntervalSince1970: Self.start + 7_210)

    #expect(throws: RewriteVeto.Vetoed.self) { try store.deleteLastHour(endingAt: end) }
    let failed = try counts(store)
    print("T56 stage=failed_rewrite items=\(failed.items) removed_hits=\(failed.removedHits) removed_segments=\(failed.removedSegments)")
    #expect(failed.items == 1 && failed.removedHits == 0 && failed.keptHits == 1)
    // Control: without the rewrite the term is still in the segments.
    #expect(failed.removedSegments > 0)

    // The next user deletion, once the rewrite works again, removes it.
    veto.enabled = false
    _ = try ingest(store, Self.absentTerm + "x", change: 3, at: Self.start + 7_205)
    try store.deleteLastHour(endingAt: end)
    let repaired = try counts(store)
    #expect(repaired.removedSegments == 0 && repaired.keptSegments > 0 && repaired.keptHits == 1)
  }

  @Test("Confirmed Delete Last Hour refreshes before reporting a failed index rewrite")
  func dispatcherRefreshesBeforeRewriteError() async throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    _ = try ingest(store, Self.keptTerm, change: 1, at: Self.start)
    let removed = try ingest(store, Self.removedTerm, change: 2, at: Self.start + 7_200)
    let veto = try failRewrites(in: store)
    _ = removed

    let events = Events()
    let dispatcher = ClearHistoryDispatcher(
      store: store, workQueue: DispatchQueue(label: "t56.clear"), deliver: { $0() },
      confirm: { _ in true },
      onRefresh: { _ in events.append("refresh") },
      onError: { _, _ in events.append("error") },
      onCompleted: { outcome in
        if case .failed(_, _, let offMain) = outcome { events.append(offMain ? "failed-off-main" : "failed-main") }
      },
      now: { Date(timeIntervalSince1970: Self.start + 7_210) })
    #expect(dispatcher.run(.deleteLastHour) == .started(.deleteLastHour))
    await dispatcher.drain()
    #expect(events.all == ["refresh", "error", "failed-off-main"])
    let after = try counts(store)
    #expect(after.items == 1 && after.removedHits == 0 && after.keptHits == 1)
    #expect(veto.vetoed == 1)
  }

  @Test("Retention eviction does not rewrite the index")
  func retentionLeavesTheIndex() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    _ = try ingest(store, Self.removedTerm, change: 1, at: Self.start)
    _ = try ingest(store, Self.keptTerm, change: 2, at: Self.start + 1)
    try requireBefore(try counts(store))
    try store.update { $0.historyLimit = 1 }
    let report = try store.evict(now: Date(timeIntervalSince1970: Self.start + 2))
    #expect(report.evictedItems.count == 1)
    let after = try counts(store)
    print("T56 stage=retention items=\(after.items) removed_hits=\(after.removedHits) removed_segments=\(after.removedSegments)")
    #expect(after.items == 1 && after.removedHits == 0 && after.keptHits == 1)
    // Only user deletions pay for the rewrite (T45, T52): the evicted term's marker stays.
    #expect(after.removedSegments > 0)
  }

  @Test("A user deletion that removes nothing does not rewrite the index")
  func emptyDeletionSkipsRewrite() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    let only = try ingest(store, Self.keptTerm, change: 1, at: Self.start)
    let veto = try failRewrites(in: store)
    try store.deleteLastHour(endingAt: Date(timeIntervalSince1970: Self.start + 86_400))
    try store.delete(ItemID("t56-never-stored"))
    try store.pin(only)
    try store.clearHistory()
    #expect(try counts(store).keptHits == 1)
    #expect(veto.vetoed == 0)
  }
}

private final class Events: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String] = []
  func append(_ value: String) { lock.withLock { values.append(value) } }
  var all: [String] { lock.withLock { values } }
}

/// Rolls back a transaction that changed the search index but not `item`: the rewrite.
private final class RewriteVeto: TransactionObserver, @unchecked Sendable {
  struct Vetoed: Error {}
  private let lock = NSLock()
  private var _enabled = true
  private var _vetoed = 0
  private var touchedItem = false
  private var touchedIndex = false
  var enabled: Bool {
    get { lock.withLock { _enabled } }
    set { lock.withLock { _enabled = newValue } }
  }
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
      let veto = _enabled && touchedIndex && !touchedItem
      if veto { _vetoed += 1 }
      return veto
    }
    if veto { throw Vetoed() }
  }
  func databaseDidCommit(_ db: Database) { reset() }
  func databaseDidRollback(_ db: Database) { reset() }
  private func reset() { lock.withLock { touchedItem = false; touchedIndex = false } }
}
