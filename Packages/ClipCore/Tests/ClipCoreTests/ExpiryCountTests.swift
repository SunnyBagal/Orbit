import ClipCoreTestSupport
import Foundation
import Testing

@testable import ClipCore

@Suite("The number that Settings shows before Expire is turned on")
struct ExpiryCountTests {
  @Test("It is what the age limit then removes: no pins, no clips on their way out")
  func matchesTheLimit() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("expiry-count"))
    let now = Date(timeIntervalSince1970: 1_800_000_000), day = 86_400.0
    var ids: [ItemID] = []
    for n in 0..<10 {
      let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic \(n)"))])
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(now: now - Double(n) * day)) else {
        Issue.record("not stored")
        return
      }
      ids.append(id)
    }
    try store.pin(ids[9])
    #expect(try store.countUnpinned(olderThan: 4.5 * day, now: now) == 4)
    #expect(try store.countUnpinned(olderThan: 30 * day, now: now) == 0)
    _ = try store.stageDelete([ids[8]])
    #expect(try store.countUnpinned(olderThan: 4.5 * day, now: now) == 3)

    try store.update { $0.ageLimit = 4.5 * day }
    _ = try store.evict(now: now)
    #expect(try store.countUnpinned(olderThan: 4.5 * day, now: now) == 0)
    #expect(try store.missingClips(Set(ids[5...7].map(\.rawValue))).count == 3)
    #expect(try store.missingClips(Set((ids[0...4] + [ids[9]]).map(\.rawValue))).isEmpty)
  }
}
