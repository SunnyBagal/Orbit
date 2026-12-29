@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// The log still holds the text of a deleted clip until it is emptied, and another connection that reads
/// keeps it from that. All texts are made up, and the waits run on a clock that the tests move.
@Suite("Privacy: a log that could not be emptied is emptied later")
struct LogEmptiedLaterTests {
  private let folder: URL, store: ClipStore, clock = Clock()
  private let time = MovedTime(), queue = DispatchQueue(label: "test.log-emptied-later")
  private let rebuilder: SearchIndexRebuilder, emptier: LogEmptier

  init() throws {
    folder = try makeTemporaryStoreDirectory()
    store = try ClipStore(directory: folder)
    rebuilder = SearchIndexRebuilder(store: store, queue: queue, schedule: time.schedule)
    store.setSingleDeleteHandler { [weak rebuilder] in rebuilder?.singleDeleteCommitted() }
    emptier = LogEmptier(store: store, queue: queue, schedule: time.schedule)
  }

  private func add(_ text: String) throws -> ItemID { try #require(try store.copyText(text, clock: clock).itemID) }

  /// The files of the history that hold the text.
  private func files(with text: String) throws -> [String] {
    let files = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
    return try files.compactMap { $0 as? URL }
      .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
      .filter { try Data(contentsOf: $0).range(of: Data(text.utf8)) != nil }.map(\.lastPathComponent)
  }

  /// Moves the clock second by second, and lets the queue finish what came due.
  private func pass(_ seconds: Int) {
    for _ in 0..<seconds {
      time.move(by: 1)
      queue.sync {}
    }
  }

  @Test("once the reader is gone, with no other copy and no restart")
  func readerLetsGo() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = "synthetic marker \(UUID())"
    let id = try add(marker)
    let reader = try Reader(folder)
    try store.delete(id)
    pass(30)
    #expect(try !store.isSearchRebuildPending(), "control: the search rewrite is done")
    #expect(try files(with: marker).contains("orbit.sqlite-wal"), "control: the reader kept the log")

    try reader.letGo()
    pass(600)
    #expect(try files(with: marker) == [])
    #expect(time.waits.isEmpty)
  }

  @Test("a removal that empties the log starts no wait")
  func nothingLeft() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = "synthetic marker \(UUID())"
    try store.delete(try add(marker))
    #expect(time.waits == [2], "only the search rewrite waits")
    pass(3)
    #expect(try files(with: marker) == [])
    try store.enforceLimits(now: clock.now)
    #expect(time.waits.isEmpty)
    #expect(time.started == [2])
  }

  @Test("after failed tries the waits grow to ten minutes, and start short again once the log is empty")
  func growingWaits() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = "synthetic marker \(UUID())"
    let id = try add(marker)
    let reader = try Reader(folder)
    #expect(try store.deleteAndRewrite(id))
    pass(5 + 10)
    #expect(time.started == [5, 10, 20], "two tries failed")
    #expect(try files(with: marker).contains("orbit.sqlite-wal"))
    #expect(!store.reserve.isLent)
    pass(3_600 - 15)
    #expect(time.started == [5, 10, 20, 40, 80, 160, 320, 600, 600, 600, 600, 600])
    #expect(time.waits == [600], "one wait at a time")

    try reader.letGo()
    pass(600)
    #expect(try files(with: marker) == [])
    #expect(time.waits.isEmpty)

    let second = try Reader(folder), next = try add("synthetic next")
    let before = time.started.count
    #expect(try store.deleteAndRewrite(next))
    #expect(Array(time.started[before...]) == [5])
    try second.letGo()
  }

  @Test("several removals share one wait")
  func shared() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let ids = try (0..<4).map { try add("synthetic \($0)") }
    let reader = try Reader(folder)
    for id in ids { #expect(try store.deleteAndRewrite(id)) }
    #expect(time.waits == [5])
    // A saved copy tries by itself, and joins too.
    _ = try add("synthetic other")
    #expect(time.waits == [5])
    try reader.letGo()
  }

  @Test("a quit while it waits ends it, and nothing starts after")
  func quit() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = "synthetic marker \(UUID())"
    let id = try add(marker), other = try add("synthetic other")
    let reader = try Reader(folder)
    #expect(try store.deleteAndRewrite(id))
    #expect(time.waits == [5])
    emptier.stop()
    #expect(try store.deleteAndRewrite(other))
    try reader.letGo()
    pass(3_600)
    #expect(time.started == [5])
    #expect(try files(with: marker).contains("orbit.sqlite-wal"), "no try ran after the stop")
  }

  @Test("a pass over the limits that fails after clips went starts the wait")
  func failedLimits() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let marker = "synthetic marker \(UUID())"
    _ = try add(marker)
    for n in 0...ClipStore.limitsBatchSize { _ = try add("synthetic \(n)") }
    try store.update(settings: { $0.historyLimit = 1 })
    let disk = RemovalInPartsTests.Disk()
    store.db.add(transactionObserver: disk, extent: .databaseLifetime)
    disk.fill { $0 == 2 }
    var limits = ClipStore.LimitsPass()
    #expect(try store.stepLimits(&limits, now: clock.now))
    #expect(throws: (any Error).self) { try store.stepLimits(&limits, now: clock.now) }
    #expect(time.waits == [5])
    pass(5)
    #expect(try files(with: marker) == [])
  }
}

extension ClipStore {
  /// Without the wait that the search rewrite has in the app. Answers whether the log was kept.
  fileprivate func deleteAndRewrite(_ id: ItemID) throws -> Bool {
    setSingleDeleteHandler(nil)
    try delete(id)
    try rebuildSearchIndexIfPending()
    return !checkpointAfterRemoval(required: false)
  }
}

/// A second connection in the middle of a read.
private final class Reader {
  private let queue: DatabaseQueue

  init(_ folder: URL) throws {
    var config = Configuration()
    config.readonly = true
    config.allowsUnsafeTransactions = true
    queue = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: config)
    try queue.inDatabase { db in
      try db.execute(sql: "BEGIN")
      _ = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item")
    }
  }
  func letGo() throws { try queue.inDatabase { try $0.execute(sql: "COMMIT") } }
}

private final class MovedTime: @unchecked Sendable {
  private let lock = NSLock()
  private var now: TimeInterval = 0
  private var waiting: [(delay: TimeInterval, due: TimeInterval, work: @Sendable () -> Void)] = []
  private var _started: [TimeInterval] = []

  /// The waits that run now, and all that were ever started.
  var waits: [TimeInterval] { lock.withLock { waiting.map(\.delay) } }
  var started: [TimeInterval] { lock.withLock { _started } }
  var schedule: SearchIndexRebuilder.Schedule {
    { [self] delay, work in
      lock.withLock {
        _started.append(delay)
        waiting.append((delay, now + delay, work))
      }
    }
  }
  func move(by seconds: TimeInterval) {
    let due = lock.withLock {
      now += seconds
      defer { waiting.removeAll { $0.due <= now } }
      return waiting.filter { $0.due <= now }
    }
    for entry in due { entry.work() }
  }
}
