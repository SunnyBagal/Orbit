import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("F042 slow lazy provider on read plain text")
struct SlowPlainTextIngestTests {
  @Test("F042 slow lazy provider on plain text is read and stored in full off the main thread")
  func slowPlainTextStoredOffMain() async throws {
    let store = try freshStore()
    let payload = "synthetic-slow-plain-text-payload"
    let snapshot = RecordingSnapshot(changeCount: 1, [
      (T.plainText, .lazy(delay: 0.3, Data(payload.utf8))),
    ])

    let start = Date()
    let outcome = try await Task.detached {
      try store.ingest(snapshot, context: CaptureContext())
    }.value
    let elapsed = Date().timeIntervalSince(start)

    let id = try #require(outcome.itemID)
    #expect(elapsed >= 0.25, "the 300 ms lazy plain-text provider must actually be read")
    #expect(snapshot.readTypes == [T.plainText])
    #expect(snapshot.reads.allSatisfy { !$0.onMainThread })

    let stored = try store.representations(id)
    #expect(stored.first { $0.type == T.plainText }?.data == Data(payload.utf8))
    #expect(try store.summary(id).title == payload)
  }
}
