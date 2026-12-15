@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

@Suite("Queued batch generation", .serialized)
struct SearchRebuildQueuedGenerationTests {
  @Test("A newer queued delete invalidates an already fired timer")
  func queuedTimerWaitsForNewerDelete() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    var ids: [ItemID] = []
    for change in 1...2 {
      let result = try store.ingest(RecordingSnapshot(changeCount: change,
        [(PasteboardTypes.plainText, .text(String(repeating: change == 1 ? "a" : "b", count: 3)))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000)))
      guard case .stored(let id) = result else { Issue.record("synthetic seed failed"); return }
      ids.append(id)
    }
    let clock = QueuedGenerationClock(), observer = QueuedGenerationRewrites()
    try store.db.writeWithoutTransaction { $0.add(transactionObserver: observer, extent: .observerLifetime) }
    let queue = DispatchQueue(label: "orbit.test.queued-generation")
    let rebuilder = SearchIndexRebuilder(store: store, queue: queue, schedule: clock.schedule)
    store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }
    try store.delete(ids[0])
    let hold = DispatchSemaphore(value: 0), reached = DispatchSemaphore(value: 0)
    queue.async { reached.signal(); _ = hold.wait(timeout: .now() + 5) }
    defer { hold.signal() }
    try #require(reached.wait(timeout: .now() + 5) == .success)
    let second = ids[1]
    queue.async { do { try store.delete(second) } catch { Issue.record("queued delete failed") } }
    clock.fire() // Timer A queues behind delete B while B has not committed yet.
    hold.signal()
    queue.sync {}
    #expect(observer.count == 0, "stale queued timer must not rewrite")
    #expect(rebuilder.isPending)
    #expect(try store.isSearchRebuildPending())
    clock.fire() // Only B's own quiet interval may rewrite.
    queue.sync {}
    #expect(observer.count == 1)
    #expect(!rebuilder.isPending)
    #expect(try !store.isSearchRebuildPending())
  }
}

private final class QueuedGenerationClock: @unchecked Sendable {
  private let lock = NSLock()
  private var work: [@Sendable () -> Void] = []
  var schedule: SearchIndexRebuilder.Schedule { { [self] _, action in lock.withLock { work.append(action) } } }
  func fire() {
    let due = lock.withLock { let due = work; work = []; return due }
    due.forEach { $0() }
  }
}

private final class QueuedGenerationRewrites: TransactionObserver, @unchecked Sendable {
  private let lock = NSLock()
  private var item = false, index = false, rewrites = 0
  var count: Int { lock.withLock { rewrites } }
  func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
  func databaseDidChange(with event: DatabaseEvent) {
    if event.tableName == "item" { item = true }
    if event.tableName.hasPrefix("item_fts") { index = true }
  }
  func databaseWillCommit() throws { if index && !item { lock.withLock { rewrites += 1 } } }
  func databaseDidCommit(_ db: Database) { item = false; index = false }
  func databaseDidRollback(_ db: Database) { item = false; index = false }
}
