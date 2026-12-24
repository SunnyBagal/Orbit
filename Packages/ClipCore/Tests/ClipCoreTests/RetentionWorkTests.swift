import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The pass after every capture must not cost more as the history fills up with images.
/// Counted in database lookups, not time, so a busy Mac can't fail it.
@Suite("Retention work")
struct RetentionWorkTests {
  private final class Lookups: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
  }

  private func countBlobLookups(in store: ClipStore) throws -> Lookups {
    let lookups = Lookups()
    try store.db.writeWithoutTransaction { db in
      db.trace { event in
        if case .statement(let statement) = event, statement.sql.contains("representation WHERE blobHash") { lookups.add() }
      }
    }
    return lookups
  }

  @Test("The pass after a capture looks no stored file up in the database")
  func retentionPassDoesNotCheckEveryBlob() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    for index in 0..<40 {
      _ = try store.copy([
        (T.plainText, .text("synthetic retention item \(index)")),
        ("com.example.blob", .bytes(Synthetic.bytes(count: 8_192, seed: UInt64(index) + 1))),
      ], clock: clock)
    }
    #expect(try store.diskUsage().blobFileCount == 40)

    let lookups = try countBlobLookups(in: store)
    let coordinator = CaptureRetentionCoordinator(store: store)
    coordinator.scheduleRetention(at: clock.now)
    await coordinator.drain()

    #expect(lookups.value == 0, "\(lookups.value) lookups for 40 stored files")
    #expect(try store.allItems(.text).count == 40)
  }

  @Test("The pass still evicts down to the byte budget, thumbnails and database included")
  func retentionPassMeetsTheByteBudget() async throws {
    var settings = Settings()
    settings.diskBudgetBytes = 2_000_000
    let store = try freshStore(settings)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    for index in 0..<30 {
      _ = try store.copy([
        (T.plainText, .text("synthetic budget item \(index)")),
        ("com.example.blob", .bytes(Synthetic.bytes(count: 150_000, seed: UInt64(index) + 1))),
      ], clock: clock)
    }
    #expect(try store.diskUsage().totalBytes > settings.diskBudgetBytes)

    let coordinator = CaptureRetentionCoordinator(store: store)
    coordinator.scheduleRetention(at: clock.now)
    await coordinator.drain()

    let usage = try store.diskUsage()
    #expect(usage.totalBytes <= settings.diskBudgetBytes)
    #expect(usage.orphanBlobCount == 0)
    #expect(try !store.allItems(.text).isEmpty)
  }

  @Test("Files that something else removed cost no history")
  func outsideRemovalKeepsHistory() async throws {
    var settings = Settings()
    settings.diskBudgetBytes = 2_000_000
    let store = try freshStore(settings)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    for index in 0..<12 {
      _ = try store.copy([
        (T.plainText, .text("synthetic outside item \(index)")),
        ("com.example.blob", .bytes(Synthetic.bytes(count: 100_000, seed: UInt64(index) + 1))),
      ], clock: clock)
    }
    _ = try store.enforceLimits(now: clock.now)
    let folder = store.directory.appendingPathComponent("blobs")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    #expect(files.count == 12)
    for file in files { try FileManager.default.removeItem(at: file) }
    _ = try store.copy([
      (T.plainText, .text("synthetic outside last")), ("com.example.blob", .bytes(Synthetic.bytes(count: 900_000, seed: 99))),
    ], clock: clock)
    #expect(try store.enforceLimits(now: clock.now).isEmpty)
    #expect(try store.allItems(.text).count == 13)
  }

  @Test("Each limit holds after a copy of each kind, a deletion, an undo and a restart")
  func limitsHoldThroughout() async throws {
    var settings = Settings()
    settings.historyLimit = 6
    var store = try freshStore(settings)
    let directory = store.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Clock()
    func pass() async {
      let coordinator = CaptureRetentionCoordinator(store: store)
      coordinator.scheduleRetention(at: clock.now)
      await coordinator.drain()
    }
    func expectLimit(_ unpinned: Int, _ step: String) throws {
      let items = try store.allItems(.text) + store.allItems(.images)
      let pins = try store.libraryStats().pinnedItems
      #expect(items.count - pins == unpinned, "\(step)")
      #expect(try store.blobs.totalBytes() == store.diskUsage().blobBytes, "\(step): size")
    }
    let kept = try #require(try store.copyText("synthetic pinned", clock: clock).itemID)
    try store.pin(kept)
    func copyEachKind(_ round: Int) throws {
      _ = try store.copyText("synthetic text \(round)", clock: clock)
      _ = try store.copy([(T.fileURL, .bytes(Synthetic.fileURL("/tmp/orbit-synthetic/\(round).pdf")))], clock: clock)
      _ = try store.copy([(T.png, .bytes(Synthetic.image(width: 300 + round, height: 200, format: .png, seed: UInt64(round))))], clock: clock)
      _ = try store.copy([(T.plainText, .text("synthetic rich \(round)")), ("com.example.blob", .bytes(Synthetic.bytes(count: 9_000, seed: UInt64(round))))], clock: clock)
    }
    for round in 1...3 { try copyEachKind(round); await pass(); try expectLimit(min(6, round * 4), "round \(round)") }
    let newest = try #require(try store.allItems(.text).first { $0.id != kept }).id
    let token = try store.stageDelete([newest])
    await pass()
    _ = try store.undoStagedDelete(token: token)
    await pass()
    try expectLimit(6, "undo")
    try store.delete(newest)
    await pass()
    try expectLimit(5, "deletion")
    store = try ClipStore(directory: directory, settings: settings)
    await pass()
    try expectLimit(5, "restart")
    try copyEachKind(9)
    await pass()
    try expectLimit(6, "copies after the restart")
    settings.ageLimit = 60
    store = try ClipStore(directory: directory, settings: settings)
    _ = clock.tick(seconds: 3_600)
    _ = try store.copyText("synthetic fresh", clock: clock)
    await pass()
    try expectLimit(1, "age")
    #expect(try store.allItems(.text).contains { $0.id == kept })
  }
}
