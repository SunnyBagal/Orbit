import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

struct ClockReversalRetentionTests {
  @Test("A second backward clock jump still counts after the first future clip goes")
  func twoJumps() throws {
    var settings = Settings()
    settings.historyLimit = 2
    let store = try freshStore(settings)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func save(_ n: Int, offset: TimeInterval) throws -> ItemID {
      let snapshot = RecordingSnapshot(changeCount: n, [(T.plainText, .text("synthetic \(n)"))])
      return try #require(try store.ingest(snapshot, context: CaptureContext(now: now + offset)).itemID)
    }
    _ = try save(1, offset: 100)
    let second = try save(2, offset: 50)
    let third = try save(3, offset: 0)
    _ = try store.evict(now: now)
    try #require(try store.page(.text).items.count == 2)
    _ = try save(4, offset: 101)
    let removed = try store.evict(now: now + 101).evictedItems
    #expect(removed == [second])
    #expect(!removed.contains(third))
  }
}
