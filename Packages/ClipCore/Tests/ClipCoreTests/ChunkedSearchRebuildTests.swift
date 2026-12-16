@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Tests for T95 chunked incremental FTS5 merge, yielding `SearchIndexRebuilder`,
/// and chunked `Delete Last Hour` with target-ID snapshotting.
@Suite("Chunked FTS5 merge and yielding deletion paths", .serialized)
struct ChunkedSearchRebuildTests {
  private enum FixtureError: Error { case unexpectedIngest }
  private static let baseTime = 1_800_000_000.0

  private static let sentinelTerms = ["ggg", "hhh", "iii", "jjj", "kkk", "lll", "mmm", "nnn"]
  private static let keptSentinel = "yyy"

  private func ingest(_ store: ClipStore, _ text: String, change: Int, at timestamp: TimeInterval) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(text))])
    let result = try store.ingest(
      snapshot,
      context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: timestamp))
    )
    guard case .stored(let id) = result else { throw FixtureError.unexpectedIngest }
    return id
  }

  /// Creates enough distinct trigram-indexed documents so FTS5 spans multiple pages
  /// and `merge(-1)` requires multiple steps to converge.
  /// The first `sentinelTerms.count` items carry distinct first-character 3-byte sentinels
  /// (so FTS5 prefix compression cannot split them) and the last item carries `keptSentinel`.
  private func populateMultiPageStore(_ store: ClipStore, count: Int = 80, at timestamp: TimeInterval = baseTime) throws -> (ids: [ItemID], removedTerms: [String], keptTerm: String) {
    var ids: [ItemID] = []
    for i in 0..<count {
      let filler = (0..<24).map { String(format: "%04X_%02X_%02X", i, $0, (i * 31 + $0) & 0xFF) }.joined(separator: " ")
      let text: String
      if i < Self.sentinelTerms.count {
        // Standalone 3-char sentinel so it emits a single uncompressed trigram in item_fts_data.
        text = Self.sentinelTerms[i]
      } else if i == count - 1 {
        text = Self.keptSentinel
      } else {
        text = filler
      }
      let id = try ingest(store, text, change: i + 1, at: timestamp + Double(i))
      ids.append(id)
    }
    return (ids, Self.sentinelTerms, Self.keptSentinel)
  }

  private func segments(_ store: ClipStore, _ terms: [String]) throws -> [Int] {
    try store.db.read { db in
      try terms.map {
        try Int.fetchOne(
          db,
          sql: "SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0",
          arguments: [$0]
        ) ?? -1
      }
    }
  }

  private func itemCount(_ store: ClipStore) throws -> Int {
    try store.db.read { db in
      try Int.fetchOne(db, sql: "SELECT count(*) FROM item") ?? -1
    }
  }

  private func hits(_ store: ClipStore, _ term: String) throws -> Int {
    let page = try store.search(term, in: .text)
    return page.pins.count + page.unpinned.items.count
  }

  /// Fires a callback once on the first commit touching a table matching `tablePrefix`.
  private final class FirstCommitHook: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private let tablePrefix: String
    private var touched = false
    private var fired = false
    private let onFirstCommit: @Sendable () -> Void

    init(tablePrefix: String, onFirstCommit: @escaping @Sendable () -> Void) {
      self.tablePrefix = tablePrefix
      self.onFirstCommit = onFirstCommit
    }

    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }

    func databaseDidChange(with event: DatabaseEvent) {
      guard event.tableName.hasPrefix(tablePrefix) else { return }
      lock.withLock { touched = true }
    }

    func databaseDidCommit(_ db: Database) {
      let shouldFire = lock.withLock { () -> Bool in
        guard touched, !fired else { return false }
        fired = true
        return true
      }
      if shouldFire { onFirstCommit() }
    }

    func databaseDidRollback(_ db: Database) {
      lock.withLock { touched = false }
    }
  }

  private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [@Sendable () -> Void] = []

    func schedule(_ delay: TimeInterval, _ work: @escaping @Sendable () -> Void) {
      lock.withLock { entries.append(work) }
    }

    func fireAll() {
      let pending = lock.withLock { () -> [@Sendable () -> Void] in
        let run = entries
        entries.removeAll()
        return run
      }
      for work in pending { work() }
    }
  }

  @Test("Chunked FTS5 merge takes multiple steps, keeps pending flag until complete, and removes deleted markers")
  func chunkedMergeAdvancesIncrementallyAndRemovesDeletedMarkers() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let removedTerms: [String]
    let keptTerm: String
    do {
      let store = try ClipStore(directory: directory)
      let (ids, removed, kept) = try populateMultiPageStore(store, count: 80)
      removedTerms = removed
      keptTerm = kept

      try #require(try segments(store, removedTerms).allSatisfy { $0 > 0 })
      for id in ids.prefix(removedTerms.count) { try store.delete(id) }
      #expect(try store.isSearchRebuildPending())

      var moreWorkSteps = 0
      while true {
        let step = try store.stepSearchIndexRebuild(pages: 1)
        if step == .moreWork {
          moreWorkSteps += 1
          #expect(try store.isSearchRebuildPending(), "Pending flag must stay true while merge chunks remain")
        } else {
          break
        }
      }

      #expect(moreWorkSteps >= 1, "Multi-page store at pages=1 should require at least one incremental step")
      #expect(try !store.isSearchRebuildPending())
      #expect(try segments(store, removedTerms) == Array(repeating: 0, count: removedTerms.count))
      #expect(try removedTerms.map { try hits(store, $0) } == Array(repeating: 0, count: removedTerms.count))
      #expect(try segments(store, [keptTerm])[0] >= 1)
      #expect(try hits(store, keptTerm) == 1)
    }

    // Reopen and verify removal persists across restart.
    let reopened = try ClipStore(directory: directory)
    #expect(try !reopened.isSearchRebuildPending())
    #expect(try segments(reopened, removedTerms) == Array(repeating: 0, count: removedTerms.count))
    #expect(try hits(reopened, keptTerm) == 1)
  }

  @Test("Interrupted chunked merge keeps pending flag across reopen and finishes cleanly")
  func interruptedChunkedMergeResumesAfterReopen() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let removedTerms: [String]
    let keptTerm: String
    do {
      let store = try ClipStore(directory: directory)
      let (ids, removed, kept) = try populateMultiPageStore(store, count: 80)
      removedTerms = Array(removed.prefix(6))
      keptTerm = kept

      for id in ids.prefix(6) { try store.delete(id) }
      let first = try store.stepSearchIndexRebuild(pages: 1)
      #expect(first == .moreWork)
      #expect(try store.isSearchRebuildPending())
      // Simulate process exit mid-merge.
    }

    let reopened = try ClipStore(directory: directory)
    #expect(try reopened.isSearchRebuildPending())
    let ran = try reopened.rebuildSearchIndexIfPending()
    #expect(ran)
    #expect(try !reopened.isSearchRebuildPending())
    #expect(try segments(reopened, removedTerms) == Array(repeating: 0, count: removedTerms.count))
    #expect(try hits(reopened, keptTerm) == 1)
  }

  @Test("SearchIndexRebuilder yields workQueue between merge chunks and drainForQuit finishes remaining work")
  func rebuilderYieldsBetweenChunksAndDrainsForQuit() async throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let store = try ClipStore(directory: directory)
    let (ids, removedTerms, keptTerm) = try populateMultiPageStore(store, count: 80)

    let queue = DispatchQueue(label: "t95.rebuilder.yield", qos: .utility)
    let clock = ManualClock()
    let rebuilder = SearchIndexRebuilder(store: store, queue: queue, pagesPerStep: 1, schedule: clock.schedule)
    store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }

    for id in ids.prefix(removedTerms.count) { try store.delete(id) }
    #expect(rebuilder.isPending)

    final class InterleaveState: @unchecked Sendable {
      private let lock = NSLock()
      private var interleavedBeforeComplete = false
      private var continuationBox: CheckedContinuation<Void, Never>?
      private var alreadyDone = false

      func finish(stillPending: Bool) {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
          interleavedBeforeComplete = stillPending
          alreadyDone = true
          let c = continuationBox
          continuationBox = nil
          return c
        }
        cont?.resume()
      }

      func wait() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
          let done = lock.withLock { () -> Bool in
            if alreadyDone { return true }
            continuationBox = cont
            return false
          }
          if done { cont.resume() }
        }
        return lock.withLock { interleavedBeforeComplete }
      }
    }
    let state = InterleaveState()

    let hook = FirstCommitHook(tablePrefix: "item_fts") {
      // Chunk 1 just committed inside `queue`; enqueue concurrent work onto the same serial queue.
      // Because `runStep` enqueues chunk 2 asynchronously after returning, this work runs between chunks.
      queue.async {
        let stillPending = (try? store.isSearchRebuildPending()) ?? false
        state.finish(stillPending: stillPending)
      }
    }
    try await store.db.writeWithoutTransaction { $0.add(transactionObserver: hook, extent: .databaseLifetime) }

    clock.fireAll()
    let observedInterleave = await state.wait()
    await rebuilder.drainForQuit()
    #expect(observedInterleave, "Concurrent queue work should run while FTS5 merge still has chunks pending")
    #expect(!rebuilder.isPending)
    #expect(try !store.isSearchRebuildPending())
    #expect(try segments(store, removedTerms) == Array(repeating: 0, count: removedTerms.count))
    #expect(try hits(store, keptTerm) == 1)
  }

  @Test("Chunked Delete Last Hour yields between batches and preserves a concurrent copy even on a frozen clock")
  func chunkedDeleteLastHourYieldsAndPreservesFrozenClockCopy() async throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let store = try ClipStore(directory: directory)
    let endTimestamp = Self.baseTime + 3_600
    let endDate = Date(timeIntervalSince1970: endTimestamp)

    // 1 older item (outside the last hour), 1 pinned item inside the last hour, and 25 unpinned items inside.
    let olderToken = "qaa"
    _ = try ingest(store, olderToken, change: 1, at: endTimestamp - 7_200)

    let pinnedToken = "qbb"
    let pinnedID = try ingest(store, pinnedToken, change: 2, at: endTimestamp - 100)
    try store.pin(pinnedID)

    var deletedTokens: [String] = []
    for i in 0..<25 {
      let token = i < Self.sentinelTerms.count ? Self.sentinelTerms[i] : nil
      if let token { deletedTokens.append(token) }
      let body = token ?? String(format: "%04X_%04X", i, i + 100)
      _ = try ingest(store, body, change: 10 + i, at: endTimestamp - Double(25 - i))
    }
    try #require(try segments(store, deletedTokens).allSatisfy { $0 > 0 })

    let queue = DispatchQueue(label: "t95.dlh.yield", qos: .utility)
    final class DLHState: @unchecked Sendable {
      private let lock = NSLock()
      private weak var dispatcher: ClearHistoryDispatcher?
      private var refreshBusy: [Bool] = []
      private var completedBusy: [Bool] = []
      private var ranMidDelete = false

      func setDispatcher(_ d: ClearHistoryDispatcher) { lock.withLock { dispatcher = d } }
      func recordRefresh() { lock.withLock { refreshBusy.append(dispatcher?.isClearing ?? true) } }
      func recordCompleted() { lock.withLock { completedBusy.append(dispatcher?.isClearing ?? true) } }
      func markMidDelete() { lock.withLock { ranMidDelete = true } }
      func snapshot() -> (Bool, [Bool], [Bool]) { lock.withLock { (ranMidDelete, refreshBusy, completedBusy) } }
    }
    let state = DLHState()
    let concurrentToken = "qcc"

    // Use a frozen clock `now = { endDate }` so the concurrent copy gets `lastCopiedAt == endTimestamp`.
    // Because chunk 1 snapshots target IDs, later chunks must NOT delete this post-confirmation copy.
    let dispatcher = ClearHistoryDispatcher(
      store: store,
      workQueue: queue,
      deliver: { $0() },
      confirm: { _ in true },
      onRefresh: { _ in state.recordRefresh() },
      onError: { _, _ in Issue.record("Unexpected Delete Last Hour error") },
      onCompleted: { _ in state.recordCompleted() },
      now: { endDate },
      deleteBatchSize: 5,
      mergePagesPerStep: 1
    )
    state.setDispatcher(dispatcher)

    let hook = FirstCommitHook(tablePrefix: "item") {
      // Batch 1 of 5 rows just committed; enqueue a concurrent capture on the same serial workQueue.
      queue.async {
        let remainingNow = (try? store.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM item") }) ?? -1
        if remainingNow > 2 {
          state.markMidDelete()
        }
        let snap = RecordingSnapshot(changeCount: 999, [(PasteboardTypes.plainText, .text(concurrentToken))])
        _ = try? store.ingest(snap, context: CaptureContext(frontmostAppBundleID: nil, now: endDate))
      }
    }
    try await store.db.writeWithoutTransaction { $0.add(transactionObserver: hook, extent: .databaseLifetime) }

    let result = dispatcher.run(.deleteLastHour)
    #expect(result == .started(.deleteLastHour))
    await dispatcher.drain()

    let (ranMidDelete, refreshes, completions) = state.snapshot()
    #expect(ranMidDelete, "Concurrent capture should run between Delete Last Hour batches")
    #expect(refreshes == [false])
    #expect(completions == [false])
    #expect(!dispatcher.isClearing)
    #expect(try !store.isSearchRebuildPending())

    // All 25 original unpinned items are gone and scrubbed from FTS5 segments.
    #expect(try segments(store, deletedTokens) == Array(repeating: 0, count: deletedTokens.count))
    // Older item, pinned item, AND the concurrent frozen-clock copy all survive.
    #expect(try hits(store, olderToken) == 1)
    #expect(try hits(store, pinnedToken) == 1)
    #expect(try hits(store, concurrentToken) == 1)
    #expect(try itemCount(store) == 3)
  }

  @Test("Retention eviction still never sets the rebuild flag or runs chunked FTS5 merge")
  func retentionEvictionNeverTriggersChunkedMerge() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    var settings = Settings()
    settings.historyLimit = 1
    let store = try ClipStore(directory: directory, settings: settings)
    let evictedToken = "xaa"
    let keptToken = "xbb"
    _ = try ingest(store, evictedToken, change: 1, at: Self.baseTime)
    _ = try ingest(store, keptToken, change: 2, at: Self.baseTime + 10)

    let report = try store.evict(now: Date(timeIntervalSince1970: Self.baseTime + 20))
    #expect(report.evictedItems.count == 1)
    #expect(try !store.isSearchRebuildPending())
    #expect(try store.stepSearchIndexRebuild(pages: 1) == .idle)
    // Owner rule: retention never rewrites FTS5 segments.
    #expect(try segments(store, [evictedToken]) == [1])
    #expect(try hits(store, evictedToken) == 0)
    #expect(try hits(store, keptToken) == 1)
  }

  private func pendingDeleteTableCount(_ store: ClipStore) throws -> Int {
    try store.db.read { db in
      try Int.fetchOne(
        db,
        sql: "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete_hour'"
      ) ?? -1
    }
  }

  @Test("Crash after Delete Last Hour batch 1 resumes on relaunch and clears every remaining item and marker")
  func crashMidDeleteLastHourResumesOnLaunch() async throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let endTimestamp = Self.baseTime + 3_600
    let endDate = Date(timeIntervalSince1970: endTimestamp)
    let olderToken = "qaa"
    let pinnedToken = "qbb"
    var deletedTokens: [String] = []

    weak var closedStore: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      closedStore = store
      _ = try ingest(store, olderToken, change: 1, at: endTimestamp - 7_200)
      let pinnedID = try ingest(store, pinnedToken, change: 2, at: endTimestamp - 100)
      try store.pin(pinnedID)
      for i in 0..<25 {
        let token = i < Self.sentinelTerms.count ? Self.sentinelTerms[i] : nil
        if let token { deletedTokens.append(token) }
        let body = token ?? String(format: "%04X_%04X", i, i + 200)
        _ = try ingest(store, body, change: 10 + i, at: endTimestamp - Double(25 - i))
      }
      try #require(try segments(store, deletedTokens).allSatisfy { $0 > 0 })

      // Commit ONLY batch 1 (5 of 25 items), then drop the store to simulate a crash/kill.
      var batch = store.makeClearBatch(preservingPins: true, hourEnding: endDate)
      let more = try store.stepClear(&batch, deleteBatchSize: 5, mergePagesPerStep: 1)
      #expect(more)
      #expect(try store.hasPendingDeleteLastHour())
      #expect(try pendingDeleteTableCount(store) == 1)
      #expect(try itemCount(store) == 22)  // 20 remaining in hour + older + pinned
    }
    try #require(closedStore == nil, "Store must close to simulate process death")

    // Reopen and run launch recovery via SearchIndexRebuilder.
    let reopened = try ClipStore(directory: directory)
    #expect(try reopened.hasPendingDeleteLastHour())
    #expect(try itemCount(reopened) == 22)

    let queue = DispatchQueue(label: "t95b.crash.resume", qos: .utility)
    let rebuilder = SearchIndexRebuilder(store: reopened, queue: queue, pagesPerStep: 1)
    rebuilder.launch()
    #expect(rebuilder.isPending)

    // Wait for launch's yielding chunks to finish naturally without calling drainForQuit.
    let deadline = ContinuousClock.now + .seconds(10)
    while rebuilder.isPending && ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(10))
    }
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      queue.async { c.resume() }
    }

    #expect(!rebuilder.isPending)
    #expect(try !reopened.hasPendingDeleteLastHour())
    #expect(try !reopened.isSearchRebuildPending())
    #expect(try pendingDeleteTableCount(reopened) == 0)
    #expect(try itemCount(reopened) == 2)
    #expect(try hits(reopened, olderToken) == 1)
    #expect(try hits(reopened, pinnedToken) == 1)
    #expect(try segments(reopened, deletedTokens) == Array(repeating: 0, count: deletedTokens.count))
  }

  @Test("Quit drain finishes a persisted Delete Last Hour remainder even before launch completes")
  func crashMidDeleteLastHourDrainsInQuit() async throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let endTimestamp = Self.baseTime + 3_600
    let endDate = Date(timeIntervalSince1970: endTimestamp)
    weak var closedStore: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      closedStore = store
      _ = try ingest(store, "qaa", change: 1, at: endTimestamp - 7_200)
      let pinnedID = try ingest(store, "qbb", change: 2, at: endTimestamp - 100)
      try store.pin(pinnedID)
      for i in 0..<20 {
        _ = try ingest(store, String(format: "%04X_%04X", i, i + 300), change: 10 + i, at: endTimestamp - Double(20 - i))
      }
      var batch = store.makeClearBatch(preservingPins: true, hourEnding: endDate)
      let more = try store.stepClear(&batch, deleteBatchSize: 5, mergePagesPerStep: 1)
      #expect(more)
      #expect(try store.hasPendingDeleteLastHour())
    }
    try #require(closedStore == nil)

    let reopened = try ClipStore(directory: directory)
    let queue = DispatchQueue(label: "t95b.crash.quit", qos: .utility)
    let rebuilder = SearchIndexRebuilder(store: reopened, queue: queue, pagesPerStep: 1)
    // Quit immediately without waiting for launch() to finish.
    await rebuilder.drainForQuit()

    #expect(!rebuilder.isPending)
    #expect(try !reopened.hasPendingDeleteLastHour())
    #expect(try !reopened.isSearchRebuildPending())
    #expect(try pendingDeleteTableCount(reopened) == 0)
    #expect(try itemCount(reopened) == 2)
  }

  @Test("Normal multi-batch Delete Last Hour leaves no persisted marker or helper table behind")
  func normalMultiBatchDeleteLastHourLeavesNoMarker() async throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }

    let store = try ClipStore(directory: directory)
    let endTimestamp = Self.baseTime + 3_600
    let endDate = Date(timeIntervalSince1970: endTimestamp)
    for i in 0..<18 {
      _ = try ingest(store, String(format: "%04X_%04X", i, i + 400), change: i + 1, at: endTimestamp - Double(18 - i))
    }

    let queue = DispatchQueue(label: "t95b.normal.dlh", qos: .utility)
    let dispatcher = ClearHistoryDispatcher(
      store: store,
      workQueue: queue,
      deliver: { $0() },
      confirm: { _ in true },
      now: { endDate },
      deleteBatchSize: 5,
      mergePagesPerStep: 1
    )
    #expect(dispatcher.run(.deleteLastHour) == .started(.deleteLastHour))
    await dispatcher.drain()

    #expect(try itemCount(store) == 0)
    #expect(try !store.hasPendingDeleteLastHour())
    #expect(try !store.isSearchRebuildPending())
    #expect(try pendingDeleteTableCount(store) == 0)
  }
}
