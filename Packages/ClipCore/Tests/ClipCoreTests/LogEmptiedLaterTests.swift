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
