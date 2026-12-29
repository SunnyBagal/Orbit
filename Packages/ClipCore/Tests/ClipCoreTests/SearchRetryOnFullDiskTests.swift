@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// A search rewrite that is tried again on a full disk waits for room. It doesn't borrow the reserve: what a
/// loan removes first, and tells of, would go on with a Delete Last Hour that had failed. All texts are made up.
@Suite("A search rewrite tried again on a full disk", .serialized)
struct SearchRetryOnFullDiskTests {
  private let image: FullDiskTests.SmallDisk, folder: URL, store: ClipStore, clock = Clock()
  private let disk: RemovalInPartsTests.Disk, waits = Waits(), queue = DispatchQueue(label: "test.search-retry-full")
  private let rebuilder: SearchIndexRebuilder

  init() throws {
    image = try FullDiskTests.SmallDisk()
    disk = RemovalInPartsTests.Disk(image)
    folder = image.url.appendingPathComponent("Orbit", isDirectory: true)
    store = try ClipStore(directory: folder)
    store.db.add(transactionObserver: disk, extent: .databaseLifetime)
    rebuilder = SearchIndexRebuilder(store: store, queue: queue, schedule: waits.schedule)
    store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }
  }

  private func clips() throws -> Int { try store.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM item") ?? -1 } }

  /// Ends every wait, and lets the queue finish what came due.
  private func passWaits() {
    waits.end()
    for _ in 0..<50 { queue.sync {} }
  }

  @Test("leaves a failed Delete Last Hour alone, also with a secret in memory that is gone already")
  func failedHour() throws {
    for clip in 0..<150 { _ = try store.copyText("synthetic \(clip)", clock: clock) }
    var hour = store.makeClearBatch(preservingPins: true, hourEnding: clock.now.addingTimeInterval(60))
    #expect(try store.stepClear(&hour), "control: more than one batch")

    var open = Configuration()
    open.allowsUnsafeTransactions = true
    let writer = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
    try writer.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") }
    #expect(throws: (any Error).self) { try store.stepClear(&hour) }
    #expect(throws: (any Error).self) { try store.stepSearchIndexRebuild() }
    try writer.inDatabase { try $0.execute(sql: "ROLLBACK") }
    #expect(try clips() == 50 && waits.started == [5], "control: the second batch and the rewrite failed")

    // Copied after the hour was chosen, so they stay. Without them the rewrite has nothing to write.
    for clip in 0..<80 { _ = try store.copyText("synthetic later \(clip) \(UUID())", clock: clock) }

    let gone = ItemID("synthetic-gone")
    store.removals.set(gone, .init(token: store.beginStagingDelete([gone])))
    disk.fill { $0 == 1 }
    let reserve = folder.path + "/" + DiskReserve.fileName
    store.reserve.keep()
    let before = try #require(try? FileManager.default.attributesOfItem(atPath: reserve)[.systemFileNumber] as? Int, "control: the reserve is there")

    passWaits()
    #expect(waits.started == [5, 10], "the retry failed, and told nobody of a delete")
    #expect(try store.isSearchRebuildPending())
    #expect(try FileManager.default.attributesOfItem(atPath: reserve)[.systemFileNumber] as? Int == before, "the reserve was never given up")
    for _ in 0..<3 { passWaits() }
    #expect(try !store.isSearchRebuildPending(), "with room the next one gets there")
    #expect(try clips() == 50 + 80, "the person was told that it failed")
    #expect(try store.hasPendingDeleteLastHour())
  }
}

private final class Waits: @unchecked Sendable {
  private let lock = NSLock()
  private var waiting: [@Sendable () -> Void] = [], _started: [TimeInterval] = []
  var started: [TimeInterval] { lock.withLock { _started } }
  var schedule: SearchIndexRebuilder.Schedule {
    { [self] delay, work in
      lock.withLock {
        _started.append(delay)
        waiting.append(work)
      }
    }
  }
  func end() {
    let due = lock.withLock {
      defer { waiting = [] }
      return waiting
    }
    for work in due { work() }
  }
}
