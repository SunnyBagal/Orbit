import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// A lowered limit is applied without waiting for the next copy, in steps that let a copy through.
@Suite("Limits applied at once")
struct LimitsAtOnceTests {
  private static let start = 1_800_000_000.0
  private static let now = Date(timeIntervalSince1970: start + 100_000)

  /// Clips one second apart, oldest first, in one write. "synthetic clip 0" is the oldest.
  private func store(_ count: Int, limit: Int = 100_000) throws -> ClipStore {
    var settings = Settings()
    settings.historyLimit = limit
    let store = try freshStore(settings)
    try store.db.write { db in
      for index in 0..<count {
        let id = UUID().uuidString, text = "synthetic clip \(index)", at = Self.start + Double(index)
        try db.execute(sql: """
          INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, contentHash) VALUES (?, 'text', ?, ?, ?, ?)
          """, arguments: [id, text, at, at, "hash \(index)"])
        try db.execute(sql: "INSERT INTO representation (itemId, ord, type, data) VALUES (?, 0, ?, ?)",
                       arguments: [id, PasteboardTypes.plainText, Data("\(text) \(String(repeating: "x", count: 300))".utf8)])
        try SearchIndex.write(db, itemID: id, text: text)
      }
    }
    return store
  }
  private func titles(_ store: ClipStore) throws -> Set<String> {
    try store.db.read { try String.fetchSet($0, sql: "SELECT title FROM item") }
  }
  private func waitUntil(_ condition: () throws -> Bool) async throws {
    for _ in 0..<1_500 where try !condition() { try await Task.sleep(for: .milliseconds(20)) }
  }
  private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) { lock.withLock { values.append(value) } }
    var all: [String] { lock.withLock { values } }
  }
  private static func deliver(_ work: @escaping @Sendable () -> Void) { DispatchQueue.global().async(execute: work) }

  @Test("A lower limit, and a shorter Expire, remove the oldest unpinned clips without a copy")
  func loweredLimitsApply() async throws {
    let store = try store(10)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let oldest = try #require(try store.allItems(.text).last)
    try store.pin(oldest.id)
    let coordinator = CaptureRetentionCoordinator(store: store, now: { Self.now }, settleDelay: 0.05, deliver: Self.deliver)
    coordinator.scheduleLaunchRetention()
    await coordinator.drain()
    #expect(try titles(store).count == 10)

    try store.update { $0.historyLimit = 6 }
    try await waitUntil { try titles(store).count == 7 }
    #expect(try titles(store) == Set([0, 4, 5, 6, 7, 8, 9].map { "synthetic clip \($0)" }))

    try store.update { $0.ageLimit = 100_000 - 7.5 }
    try await waitUntil { try titles(store).count == 3 }
    #expect(try titles(store) == Set([0, 8, 9].map { "synthetic clip \($0)" }))
  }

  @Test("A number that is corrected at once costs no clips")
  func correctedLimit() async throws {
    let store = try store(10)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let coordinator = CaptureRetentionCoordinator(store: store, now: { Self.now }, settleDelay: 1, deliver: Self.deliver)
    coordinator.scheduleLaunchRetention()
    await coordinator.drain()
    try store.update { $0.historyLimit = 1 }
    try await Task.sleep(for: .milliseconds(200))
    try store.update { $0.historyLimit = 50 }
    try await Task.sleep(for: .milliseconds(1_300))
    await coordinator.drain()
    #expect(try titles(store).count == 10)
  }

  @Test("A copy made during a big cut is saved between two steps, and shown before it can go")
  func copyDuringCut() async throws {
    let batch = ClipStore.limitsBatchSize
    let store = try store(batch * 2 + 50, limit: 0)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let queue = DispatchQueue(label: "test.limits"), seen = Seen()
    let coordinator = CaptureRetentionCoordinator(store: store, now: { Self.now }, workQueue: queue, deliver: Self.deliver)
    coordinator.onChange = {
      let left = (try? store.allItemCount()) ?? -1
      seen.add("copy \((try? store.initialSelection())??.title ?? "none"), \(left) left")
    }
    coordinator.onRetentionCompleted = { seen.add("done \($0.evictedCount)") }
    queue.suspend()
    coordinator.scheduleRetention(at: Self.now)
    // The first step is queued, the copy stands behind it.
    queue.async {
      let polled = PolledCapture(changeCount: 1, context: CaptureContext(now: Self.now))
      coordinator.submitCapture(polled: polled) { RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic new copy"))]) }
    }
    queue.resume()
    await coordinator.drain()
    let first = try #require(seen.all.first)
    #expect(first.hasPrefix("copy synthetic new copy, "), "\(seen.all)")
    #expect(!first.hasSuffix(" 1 left"), "the copy waited for the whole cut")
    #expect(seen.all.dropFirst() == ["done \(batch * 2 + 51)"])
    #expect(try titles(store).isEmpty)
  }

  @Test("A drop saved while a pass is finishing counts too")
  func dropDuringPass() async throws {
    let store = try store(5, limit: 3)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let queue = DispatchQueue(label: "test.limits")
    let coordinator = CaptureRetentionCoordinator(store: store, now: { Self.now }, workQueue: queue, deliver: Self.deliver)
    queue.suspend()
    coordinator.scheduleRetention(at: Self.now)
    // Behind the step that removes clips, ahead of the ones that return the space.
    queue.async {
      let snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic drop"))])
      _ = try? store.ingest(snapshot, context: CaptureContext(now: Self.now))
      coordinator.scheduleRetention(at: Self.now)
    }
    queue.resume()
    await coordinator.drain()
    #expect(try titles(store) == ["synthetic clip 3", "synthetic clip 4", "synthetic drop"])
  }

  @Test("A pass that fails halfway still tells what it removed")
  func failsHalfway() async throws {
    let batch = ClipStore.limitsBatchSize
    let store = try store(batch * 2, limit: 10)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let queue = DispatchQueue(label: "test.limits"), seen = Seen()
    let coordinator = CaptureRetentionCoordinator(store: store, now: { Self.now }, workQueue: queue, deliver: Self.deliver)
    coordinator.onRetentionCompleted = { seen.add("done \($0.evictedCount), failed \($0.failed)") }
    coordinator.onEviction = { seen.add("gone \($0)") }
    coordinator.onRetentionError = { _ in seen.add("error") }
    queue.suspend()
    coordinator.scheduleRetention(at: Self.now)
    // Behind the first step: from here on no clip can be removed.
    queue.async {
      try? store.db.write { try $0.execute(sql: "CREATE TRIGGER no_delete BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'test'); END") }
    }
    queue.resume()
    await coordinator.drain()
    #expect(seen.all == ["done \(batch), failed true", "gone \(batch)", "error"])
    #expect(try titles(store).count == batch)
  }

  @Test("A big cut returns the space once, and a limit that is raised meanwhile ends it")
  func stepsOfABigCut() throws {
    let batch = ClipStore.limitsBatchSize
    let store = try store(batch * 3, limit: 10)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let seen = Seen()
    store.db.writeWithoutTransaction { db in
      db.trace { if case .statement(let s) = $0, s.sql.contains("incremental_vacuum") { seen.add("vacuum") } }
    }
    var pass = ClipStore.LimitsPass()
    #expect(try store.stepLimits(&pass, now: Self.now))
    #expect(pass.evicted.count == batch && seen.all.isEmpty)
    try store.update { $0.historyLimit = batch * 2 - 5 }
    while try store.stepLimits(&pass, now: Self.now) {}
    #expect(pass.evicted.count == batch + 5)
    #expect(try titles(store).count == batch * 2 - 5)
    #expect(seen.all == ["vacuum"])
  }

  @Test("A lower disk budget removes no more than it must, in a few steps")
  func lowerDiskBudget() throws {
    let store = try store(3_000)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try store.enforceLimits(now: Self.now)
    let seen = Seen()
    store.db.writeWithoutTransaction { db in
      _ = try? db.checkpoint(.truncate)
      db.trace { if case .statement(let s) = $0, s.sql.contains("incremental_vacuum") { seen.add("clean-up") } }
    }
    let budget = try store.libraryStorageBytes() * 2 / 3
    try store.update { $0.diskBudgetBytes = budget }
    let removed = try store.enforceLimits(now: Self.now).count
    let left = try store.libraryStorageBytes()
    #expect(left <= budget && left > budget * 9 / 10, "\(left) of \(budget)")
    #expect(try titles(store) == Set((removed..<3_000).map { "synthetic clip \($0)" }))
    #expect(removed > 500 && seen.all.count < removed / 10, "\(seen.all.count) clean-ups for \(removed) clips")
  }

  @Test("A database that can't return pages doesn't keep a pass going")
  func noVacuum() throws {
    let store = try store(1_500, limit: 10)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try store.db.vacuum()
    try store.db.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA journal_mode = DELETE")
      try db.execute(sql: "PRAGMA auto_vacuum = NONE")
      try db.execute(sql: "VACUUM")
      try db.execute(sql: "PRAGMA journal_mode = WAL")
    }
    try #require(store.pragma("auto_vacuum") == "0")
    var pass = ClipStore.LimitsPass(), steps = 0
    while steps < 50, try store.stepLimits(&pass, now: Self.now) { steps += 1 }
    #expect(steps < 50)
    #expect(try titles(store).count == 10)
  }

  @Test("Orbit ends in the middle: what should stay is there, and the next launch empties the files of the rest", arguments: [false, true])
  func endsInTheMiddle(afterLastClip: Bool) async throws {
    let batch = ClipStore.limitsBatchSize, count = batch + 40, limit = 20
    let store = try store(count, limit: limit)
    let crashed = store.directory.deletingLastPathComponent().appendingPathComponent("crashed-\(UUID().uuidString)")
    defer { for folder in [store.directory, crashed] { try? FileManager.default.removeItem(at: folder) } }
    var pass = ClipStore.LimitsPass()
    for _ in 0..<(afterLastClip ? 2 : 1) { #expect(try store.stepLimits(&pass, now: Self.now)) }
    let removed = Data("synthetic clip 1 xxx".utf8)
    // The files as a crash leaves them: the store is still open, so its log is there.
    try FileManager.default.copyItem(at: store.directory, to: crashed)
    #expect(try Data(contentsOf: crashed.appendingPathComponent("orbit.sqlite-wal")).range(of: removed) != nil)

    let reopened = try ClipStore(directory: crashed, settings: store.settings)
    let newest = Set((count - limit..<count).map { "synthetic clip \($0)" })
    #expect(try titles(reopened).isSuperset(of: newest))
    let coordinator = CaptureRetentionCoordinator(store: reopened, now: { Self.now }, deliver: Self.deliver)
    coordinator.scheduleLaunchRetention()
    await coordinator.drain()
    #expect(try titles(reopened) == newest)
    #expect(!anyFile(under: crashed, contains: removed))
  }
}

private extension ClipStore {
  func allItemCount() throws -> Int { try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") ?? 0 } }
}
