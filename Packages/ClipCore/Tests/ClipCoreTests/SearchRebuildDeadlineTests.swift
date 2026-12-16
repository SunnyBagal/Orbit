@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// T100b: under steady capture the chunked merge never converges, so deleted terms must still
/// leave the index segments within the store's rebuild deadline.
@Suite("Search rebuild deadline under steady capture", .serialized)
struct SearchRebuildDeadlineTests {
  private static let baseTime = 1_800_000_000.0
  private static let sentinels = ["kkk", "lll", "mmm", "nnn"]

  private func ingest(_ store: ClipStore, _ text: String, change: Int, at timestamp: TimeInterval) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(text))])
    let result = try store.ingest(
      snapshot, context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: timestamp)))
    guard case .stored(let id) = result else { throw CocoaError(.fileReadUnknown) }
    return id
  }

  private func populate(_ store: ClipStore, count: Int, lastHour: Bool) throws -> [ItemID] {
    var ids: [ItemID] = []
    for i in 0..<count {
      let filler = (0..<24).map { String(format: "%04X_%02X_%02X", i, $0, (i * 31 + $0) & 0xFF) }.joined(separator: " ")
      let text = i < Self.sentinels.count ? Self.sentinels[i] : filler
      // Sentinel rows sit in the last hour; the rest are old.
      let at = i < Self.sentinels.count && lastHour ? Date().timeIntervalSince1970 - 600 : Self.baseTime + Double(i)
      ids.append(try ingest(store, text, change: i + 1, at: at))
    }
    return ids
  }

  private func remaining(_ store: ClipStore) throws -> Int {
    try store.db.read { db in
      try Self.sentinels.reduce(0) {
        $0 + (try Int.fetchOne(
          db,
          sql: "SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0",
          arguments: [$1]) ?? -1)
      }
    }
  }

  private func perTerm(_ store: ClipStore) throws -> [Int] {
    try store.db.read { db in
      try Self.sentinels.map {
        try Int.fetchOne(db, sql: "SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0", arguments: [$0]) ?? -1
      }
    }
  }

  private final class Capturer: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private(set) var captures = 0
    init(store: ClipStore, interval: TimeInterval) {
      let thread = Thread { [self] in
        var n = 0
        while !self.isStopped {
          n += 1
          let snapshot = RecordingSnapshot(
            changeCount: 1_000_000 + n, [(PasteboardTypes.plainText, .text("steady capture \(n) \(UUID().uuidString)"))])
          _ = try? store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: nil, now: Date()))
          self.lock.withLock { self.captures = n }
          Thread.sleep(forTimeInterval: interval)
        }
      }
      thread.start()
    }
    var isStopped: Bool { lock.withLock { stopped } }
    func stop() { lock.withLock { stopped = true } }
  }

  /// Drives rebuild steps like the rebuilder does and returns seconds until the flag clears.
  private func secondsToSettle(_ store: ClipStore, limit: TimeInterval) throws -> TimeInterval {
    let start = Date()
    while Date().timeIntervalSince(start) < limit {
      if try store.stepSearchIndexRebuild(pages: 1) != .moreWork { break }
      Thread.sleep(forTimeInterval: 0.01)
    }
    return Date().timeIntervalSince(start)
  }

  @Test("a single delete's terms leave the segments within the deadline despite steady capture")
  func singleDeleteConverges() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-t100b-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    store.setSearchRebuildDeadline(1.5)
    let ids = try populate(store, count: 400, lastHour: false)
    #expect(try remaining(store) > 0)
    let capturer = Capturer(store: store, interval: 0.02)
    defer { capturer.stop() }
    for id in ids.prefix(Self.sentinels.count) { try store.delete(id) }
    let elapsed = try secondsToSettle(store, limit: 20)
    capturer.stop()
    #expect(try store.isSearchRebuildPending() == false)
    #expect(try remaining(store) == 0, "elapsed \(elapsed) captures \(capturer.captures) \((try? perTerm(store)) as Any)")
    #expect(elapsed < 6, "settled in \(elapsed) s with \(capturer.captures) captures")
  }

  @Test("Delete Last Hour's terms leave the segments within the deadline despite steady capture")
  func deleteLastHourConverges() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-t100b-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    store.setSearchRebuildDeadline(1.5)
    _ = try populate(store, count: 400, lastHour: true)
    #expect(try remaining(store) > 0)
    let capturer = Capturer(store: store, interval: 0.02)
    defer { capturer.stop() }
    try store.deleteLastHour(endingAt: Date())
    let elapsed = try secondsToSettle(store, limit: 20)
    capturer.stop()
    #expect(try store.isSearchRebuildPending() == false)
    #expect(try remaining(store) == 0)
    #expect(elapsed < 6, "settled in \(elapsed) s with \(capturer.captures) captures")
  }

  @Test("with the deadline disabled the same load does not settle (control)")
  func controlWithoutDeadlineDoesNotSettle() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-t100b-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    store.setSearchRebuildDeadline(.infinity)
    let ids = try populate(store, count: 400, lastHour: false)
    let capturer = Capturer(store: store, interval: 0.02)
    defer { capturer.stop() }
    for id in ids.prefix(Self.sentinels.count) { try store.delete(id) }
    let elapsed = try secondsToSettle(store, limit: 6)
    capturer.stop()
    #expect(elapsed >= 6, "converged in \(elapsed) s without the deadline; the load is too light to show the problem")
  }
}
