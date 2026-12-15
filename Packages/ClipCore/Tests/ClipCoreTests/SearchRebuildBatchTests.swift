@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Single user deletes batch their search index rewrite (owner decision 2026-12-15): one
/// rewrite about 2 s after the last single delete, a persisted pending flag for quit and crash,
/// immediate rewrites for Delete Last Hour and the clears, none for retention or capture.
/// A manual scheduler stands in for the clock; nothing sleeps. Generated 3-byte terms only.
@Suite("Batched search index rewrite after single deletes", .serialized)
struct SearchRebuildBatchTests {
  private enum FixtureError: Error { case unexpectedIngest }
  private static let removed = [term(97), term(98), term(99)]
  private static let kept = term(109)
  private static let absent = term(122)
  private static let start = 1_800_000_000.0

  private static func term(_ byte: UInt8) -> String {
    String(decoding: [UInt8](repeating: byte, count: 3), as: UTF8.self)
  }

  private struct Fixture {
    let directory: URL
    let ids: [ItemID]
    let keptID: ItemID
  }

  /// Three removable entries and one kept entry, each detectable in the index segments.
  private func makeStore() throws -> (Fixture, ClipStore) {
    let directory = try makeTemporaryStoreDirectory()
    let store = try ClipStore(directory: directory)
    var ids: [ItemID] = []
    for (offset, text) in (Self.removed + [Self.kept]).enumerated() {
      ids.append(try ingest(store, text, change: offset + 1))
    }
    let fixture = Fixture(directory: directory, ids: Array(ids.prefix(3)), keptID: ids[3])
    try #require(try segments(store, Self.removed) == [1, 1, 1] && segments(store, [Self.kept, Self.absent]) == [1, 0],
                 "The detector must see every inserted term and not the control")
    return (fixture, store)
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

  private func hits(_ store: ClipStore, _ term: String) throws -> Int {
    let page = try store.search(term, in: .text)
    return page.pins.count + page.unpinned.items.count
  }

  private func watch(_ store: ClipStore, vetoing: Bool = false) throws -> RewriteCounter {
    let counter = RewriteCounter(vetoing: vetoing)
    try store.db.writeWithoutTransaction { $0.add(transactionObserver: counter, extent: .observerLifetime) }
    return counter
  }

  private func makeRebuilder(_ store: ClipStore, _ queue: DispatchQueue, _ clock: ManualScheduler,
                         errors: Recorder? = nil) -> SearchIndexRebuilder {
    let rebuilder = SearchIndexRebuilder(store: store, queue: queue, schedule: clock.schedule,
                                         onError: { errors?.append($0) })
    store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }
    return rebuilder
  }

  @Test("A burst of three single deletes gives one rewrite, and the flag is gone once it settles")
  func burstGivesOneRewrite() throws {
    let (fixture, store) = try makeStore()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let counter = try watch(store)
    let queue = DispatchQueue(label: "t56b.writers"), clock = ManualScheduler()
    let rebuilder = makeRebuilder(store, queue, clock)

    for id in fixture.ids { try store.delete(id) }
    #expect(clock.delays == [2, 2, 2])
    #expect(try store.isSearchRebuildPending() && rebuilder.isPending)
    #expect(counter.rewrites == 0)
    // Control: before the batch, the deleted terms are still in the segments.
    #expect(try segments(store, Self.removed) == [1, 1, 1])
    #expect(try Self.removed.map { try hits(store, $0) } == [0, 0, 0])

    clock.fireAll()  // the two earlier waits were restarted, so only the last one runs
    queue.sync {}
    print("T56b burst deletes=3 rewrites=\(counter.rewrites) removed_segments=\(try segments(store, Self.removed))")
    #expect(counter.rewrites == 1)
    #expect(try !store.isSearchRebuildPending() && !rebuilder.isPending)
    #expect(try segments(store, Self.removed) == [0, 0, 0])
    #expect(try segments(store, [Self.kept]) == [1] && hits(store, Self.kept) == 1)
  }

  @Test("A quit or crash before the batch leaves the flag; the next launch rewrites")
  func crashBeforeSettleRewritesAtLaunch() throws {
    let directory: URL
    weak var closed: ClipStore?
    do {
      let (fixture, store) = try makeStore()
      directory = fixture.directory
      closed = store
      let clock = ManualScheduler()
      let rebuilder = makeRebuilder(store, DispatchQueue(label: "t56b.first"), clock)
      try store.delete(fixture.ids[0])
      #expect(rebuilder.isPending)
      // Never fired: the process ends here.
    }
    defer { try? FileManager.default.removeItem(at: directory) }
    try #require(closed == nil, "The store must close before reopening")

    let store = try ClipStore(directory: directory)
    let counter = try watch(store)
    #expect(try store.isSearchRebuildPending())
    #expect(try segments(store, [Self.removed[0]]) == [1])
    let queue = DispatchQueue(label: "t56b.launch")
    let rebuilder = makeRebuilder(store, queue, ManualScheduler())
    rebuilder.launch()
    queue.sync {}
    print("T56b launch rewrites=\(counter.rewrites) pending=\(try store.isSearchRebuildPending())")
    #expect(counter.rewrites == 1)
    #expect(try !store.isSearchRebuildPending())
    #expect(try segments(store, [Self.removed[0], Self.kept]) == [0, 1])

    // A second launch finds nothing to do.
    rebuilder.launch()
    queue.sync {}
    #expect(counter.rewrites == 1)
  }

  @Test("The quit drain runs a pending batch once")
  func quitDrainRunsPendingRewrite() async throws {
    let (fixture, store) = try makeStore()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let counter = try watch(store)
    let queue = DispatchQueue(label: "t56b.quit"), clock = ManualScheduler()
    let rebuilder = makeRebuilder(store, queue, clock)
    try store.delete(fixture.ids[1])

    await rebuilder.drainForQuit()
    #expect(counter.rewrites == 1)
    #expect(try !store.isSearchRebuildPending() && !rebuilder.isPending)
    #expect(try segments(store, [Self.removed[1]]) == [0])

    clock.fireAll()  // the cancelled wait does nothing
    queue.sync {}
    await rebuilder.drainForQuit()  // nothing pending: returns at once
    #expect(counter.rewrites == 1)
  }

  @Test("A clear while a batch is pending rewrites once and clears the flag")
  func clearWhilePendingGivesNoDoubleRewrite() throws {
    let (fixture, store) = try makeStore()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    try store.pin(fixture.keptID)
    let counter = try watch(store)
    let queue = DispatchQueue(label: "t56b.clear"), clock = ManualScheduler()
    _ = makeRebuilder(store, queue, clock)
    try store.delete(fixture.ids[0])
    #expect(try store.isSearchRebuildPending())

    try store.clearHistory()
    #expect(counter.rewrites == 1)
    #expect(try !store.isSearchRebuildPending())
    clock.fireAll()
    queue.sync {}
    print("T56b clear_while_pending rewrites=\(counter.rewrites)")
    #expect(counter.rewrites == 1)
    #expect(try segments(store, Self.removed) == [0, 0, 0])
    #expect(try segments(store, [Self.kept]) == [1] && hits(store, Self.kept) == 1)
  }

  @Test("A failed batched rewrite keeps the flag for the next launch and reports only the type")
  func failedBatchKeepsTheFlag() throws {
    let directory: URL
    let errors = Recorder()
    weak var closed: ClipStore?
    do {
      let (fixture, store) = try makeStore()
      directory = fixture.directory
      closed = store
      let counter = try watch(store, vetoing: true)
      let queue = DispatchQueue(label: "t56b.fail"), clock = ManualScheduler()
      let rebuilder = makeRebuilder(store, queue, clock, errors: errors)
      try store.delete(fixture.ids[2])
      clock.fireAll()
      queue.sync {}
      #expect(counter.vetoed == 1)
      #expect(errors.all == ["Vetoed"])
      #expect(try store.isSearchRebuildPending())
      #expect(!rebuilder.isPending)
      #expect(try segments(store, [Self.removed[2]]) == [1])
      #expect(try hits(store, Self.removed[2]) == 0)
    }
    defer { try? FileManager.default.removeItem(at: directory) }
    try #require(closed == nil, "The store must close before reopening")

    let store = try ClipStore(directory: directory)
    let queue = DispatchQueue(label: "t56b.retry")
    let retry = makeRebuilder(store, queue, ManualScheduler())
    retry.launch()
    queue.sync {}
    #expect(try !store.isSearchRebuildPending())
    #expect(try segments(store, [Self.removed[2], Self.kept]) == [0, 1])
  }

  @Test("Retention and capture never set the flag or rewrite")
  func retentionAndCaptureSetNoFlag() throws {
    let (fixture, store) = try makeStore()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let counter = try watch(store)
    let clock = ManualScheduler()
    _ = makeRebuilder(store, DispatchQueue(label: "t56b.retention"), clock)

    // A re-copy replaces its index rows.
    _ = try store.ingest(RecordingSnapshot(changeCount: 10, [(PasteboardTypes.plainText, .text(Self.removed[1]))]),
                         context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: Self.start + 10)))
    try store.update { $0.historyLimit = 2 }
    let report = try store.evict(now: Date(timeIntervalSince1970: Self.start + 20))
    #expect(report.evictedItems.count == 2)
    #expect(try !store.isSearchRebuildPending())
    #expect(clock.delays.isEmpty)
    #expect(counter.rewrites == 0)
  }
}

/// Counts commits that change the search index but not `item` (the rewrites), and can roll
/// them back to make a rewrite fail.
private final class RewriteCounter: TransactionObserver, @unchecked Sendable {
  struct Vetoed: Error {}
  private let lock = NSLock()
  private let vetoing: Bool
  private var _rewrites = 0
  private var _vetoed = 0
  private var touchedItem = false
  private var touchedIndex = false
  init(vetoing: Bool) { self.vetoing = vetoing }
  var rewrites: Int { lock.withLock { _rewrites } }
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
      if vetoing { _vetoed += 1 } else { _rewrites += 1 }
      return vetoing
    }
    if veto { throw Vetoed() }
  }
  func databaseDidCommit(_ db: Database) { reset() }
  func databaseDidRollback(_ db: Database) { reset() }
  private func reset() { lock.withLock { touchedItem = false; touchedIndex = false } }
}

private final class ManualScheduler: @unchecked Sendable {
  private let lock = NSLock()
  private var works: [(delay: TimeInterval, work: @Sendable () -> Void)] = []
  private var fired: [TimeInterval] = []
  var schedule: SearchIndexRebuilder.Schedule {
    { [self] delay, work in lock.withLock { works.append((delay, work)) } }
  }
  /// Every delay ever scheduled, fired or not.
  var delays: [TimeInterval] { lock.withLock { fired + works.map(\.delay) } }
  func fireAll() {
    let due = lock.withLock {
      let due = works
      fired += due.map(\.delay)
      works = []
      return due
    }
    for entry in due { entry.work() }
  }
}

private final class Recorder: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String] = []
  func append(_ value: String) { lock.withLock { values.append(value) } }
  var all: [String] { lock.withLock { values } }
}
