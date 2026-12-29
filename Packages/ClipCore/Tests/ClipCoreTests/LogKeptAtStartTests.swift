@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// A store can open with a log that it can't empty before anyone listens for that. The first pass over the
/// limits, which every launch runs, tries again and so starts the wait. All texts are made up.
@Suite("Privacy: a log that was kept while the store opened is emptied later")
struct LogKeptAtStartTests {
  @Test("the launch's pass over the limits starts the wait, and the text goes once the reader is gone")
  func keptWhileOpening() throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = "synthetic marker \(UUID())", reader: DatabaseQueue
    weak var closed: ClipStore?
    do {
      let store = try ClipStore(directory: folder)
      closed = store
      let id = try #require(try store.copyText(marker, clock: Clock()).itemID)
      var open = Configuration()
      open.allowsUnsafeTransactions = true
      reader = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: open)
      try reader.inDatabase { db in
        try db.execute(sql: "BEGIN")
        _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item")
      }
      try store.delete(id)
      try store.rebuildSearchIndexIfPending()
    }
    try #require(closed == nil, "the store must close before it opens again")

    let store = try ClipStore(directory: folder)
    let waits = Waits(), queue = DispatchQueue(label: "test.log-kept-at-start")
    let emptier = LogEmptier(store: store, queue: queue, schedule: waits.schedule)
    defer { emptier.stop() }
    #expect(waits.all.isEmpty, "nobody was told while the store opened")
    #expect(try log(in: folder).range(of: Data(marker.utf8)) != nil, "control: the reader kept the log")

    let coordinator = CaptureRetentionCoordinator(store: store, workQueue: queue, deliver: { $0() })
    coordinator.scheduleLaunchRetention()
    for _ in 0..<20 { queue.sync {} }
    #expect(waits.all == [5])

    try reader.inDatabase { try $0.execute(sql: "COMMIT") }
    waits.end()
    queue.sync {}
    #expect(try log(in: folder).isEmpty)
    #expect(waits.all == [5], "the log is empty, so nothing waits any more")
  }

  private func log(in folder: URL) throws -> Data { try Data(contentsOf: folder.appendingPathComponent("orbit.sqlite-wal")) }
}

private final class Waits: @unchecked Sendable {
  private let lock = NSLock()
  private var works: [@Sendable () -> Void] = []
  private var delays: [TimeInterval] = []
  var all: [TimeInterval] { lock.withLock { delays } }
  var schedule: SearchIndexRebuilder.Schedule {
    { [self] delay, work in lock.withLock { delays.append(delay); works.append(work) } }
  }
  func end() {
    let due = lock.withLock { defer { works = [] }; return works }
    due.forEach { $0() }
  }
}
