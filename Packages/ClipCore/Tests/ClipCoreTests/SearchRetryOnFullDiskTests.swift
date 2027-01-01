@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// A search rewrite that is tried again on a full disk waits for room. It doesn't borrow the reserve: what a
/// loan removes first, and tells of, would go on with a Delete Last Hour that had failed. Only emptying the log
/// after it borrows, as that removes no clip. All texts are made up.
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

  @Test("Privacy: a retry for which the log had room empties the log at once, with the reserve, and deletes nothing")
  func emptiesTheLog() throws {
    let id = try #require(try store.copyText("synthetic deleted", clock: clock).itemID)
    try store.delete(id)
    var open = Configuration()
    open.allowsUnsafeTransactions = true
    let writer = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
    try writer.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") }
    passWaits()
    try writer.inDatabase { try $0.execute(sql: "ROLLBACK") }
    #expect(waits.started == [2, 5], "control: the rewrite failed")

    // The log stays as large as these made it, and is written again from its start.
    for clip in 0..<80 { _ = try store.copyText("synthetic later \(clip) \(UUID())", clock: clock) }
    try store.db.writeWithoutTransaction { _ = try $0.checkpoint(.passive) }
    store.reserve.keep()
    let before = try #require(try reserveFile(), "control: the reserve is there")
    try fillCompletely()
    let kept = Waits()
    store.setLogKeptHandler { kept.schedule(0) {} }

    passWaits()
    #expect(try !store.isSearchRebuildPending(), "control: the retry got there")
    #expect(try reserveFile() != before, "control: the log couldn't be emptied without the reserve")
    #expect(try logSize() == 0, "the log can still hold the deleted words")
    #expect(kept.started.isEmpty, "nobody has to wait and try again")
    #expect(try clips() == 80 && waits.started == [2, 5], "nothing was deleted or told")
  }

  @Test("writes nothing while the limits have the reserve's room, and gets there once they are done")
  func waitsForALoan() throws {
    for clip in 0..<200 { _ = try store.copyText("synthetic \(clip) \(UUID())", clock: clock) }
    let id = try #require(try store.copyText("synthetic deleted", clock: clock).itemID)
    try store.delete(id)
    var open = Configuration()
    open.allowsUnsafeTransactions = true
    let writer = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
    try writer.inDatabase { try $0.execute(sql: "BEGIN IMMEDIATE") }
    passWaits()
    try writer.inDatabase { try $0.execute(sql: "ROLLBACK") }
    #expect(try waits.started == [2, 5] && store.isSearchRebuildPending(), "control: the rewrite failed")

    try store.update(settings: { $0.historyLimit = 80 })
    let commits = Waits()
    disk.fill({ $0 == 1 }) { _, _ in commits.schedule(0) {} }
    var pass = ClipStore.LimitsPass()
    #expect(try store.stepLimits(&pass, now: clock.now))
    #expect(try store.stepLimits(&pass, now: clock.now))
    #expect(try store.reserve.isLent && clips() == 150, "control: one batch is gone, and the next one needs the room too")
    let before = commits.started.count

    passWaits()
    #expect(commits.started.count == before, "the retry wrote into the room that was lent for a removal")
    #expect(try store.isSearchRebuildPending())
    #expect(waits.started == [2, 5, 10], "it counts as a try that failed")

    while try store.stepLimits(&pass, now: clock.now) {}
    #expect(try !store.reserve.isLent && clips() == 80, "control: the limits are done")
    passWaits()
    #expect(try !store.isSearchRebuildPending(), "the next one gets there")
    #expect(waits.started == [2, 5, 10], "and nothing is left to try")
  }

  private func reserveFile() throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: folder.path + "/" + DiskReserve.fileName)[.systemFileNumber] as? Int
  }
  private func logSize() throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: folder.path + "/orbit.sqlite-wal")[.size] as? Int
  }

  /// Writes a file until nothing more fits.
  private func fillCompletely() throws {
    let descriptor = Darwin.open(image.url.appendingPathComponent("filler").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    try #require(descriptor >= 0)
    defer { _ = close(descriptor) }
    for size in [1 << 20, 1 << 16, 1 << 12] {
      let block = Data(repeating: 0x41, count: size)
      while block.withUnsafeBytes({ write(descriptor, $0.baseAddress!, size) }) > 0 {}
      _ = fsync(descriptor)
    }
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
