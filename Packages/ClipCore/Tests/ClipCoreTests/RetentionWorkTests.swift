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
}
