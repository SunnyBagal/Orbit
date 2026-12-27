import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

struct RecopyFormerHalfTests {
  @Test("Copying a plain clip again ends the earlier temporary redirect to a rich clip")
  func plainAgain() throws {
    let store = try freshStore(), clock = Clock()
    let text = "synthetic"
    let plain = try #require(try store.copyText(text, clock: clock).itemID)
    let both: [(String, Provider)] = [(T.plainText, .text(text)), (T.rtf, .bytes(Synthetic.rtf(text)))]
    let rich = try #require(try store.copy(both, clock: clock).0.itemID)
    try #require(try store.copyText(text, clock: clock).itemID == plain)
    let poll = PolledCapture(changeCount: clock.changeCount, context: CaptureContext(now: clock.now))
    let snapshot = RecordingSnapshot(changeCount: clock.changeCount, both)
    _ = try store.ingest(snapshot, polled: poll, completing: plain, halfWasOlder: true)
    try #require(store.current(plain) == rich)

    try #require(try store.copyText(text, clock: clock).itemID == plain)
    let plan = try store.writePlan(for: plain, mode: .normal)
    #expect(plan.itemID == plain)
    #expect(plan.items.first?[T.rtf] == nil)
  }
}
