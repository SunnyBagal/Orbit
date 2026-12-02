import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// SPEC capture pipeline 2 and grill-log Q5: an own write is recognised from the type
/// list alone. The item-id marker's data is never read; Orbit remembers which item it
/// last wrote. A marker with no remembered item, or a remembered item that no longer
/// exists, is ignored, never stored as a new copy.
@Suite("Own write: the item-id marker is never read")
struct OwnWriteMarkerNotReadTests {
  let clock = Clock()

  /// The pasteboard as the app would write `plan`, with the marker's data replaced.
  private func entries(_ plan: WritePlan, marker: Provider? = nil) -> [(String, Provider)] {
    plan.items.flatMap { item in
      item.map { type, value -> (String, Provider) in
        if type == T.orbitItemID, let marker { return (type, marker) }
        switch value {
        case .data(let data): return (type, .bytes(data))
        case .lazyImageConversion: return (type, .lazy(delay: 1.0, Data()))
        }
      }
    }
  }

  @Test("marker present with unreadable data: the remembered item moves to the top, nothing read, nothing stored")
  func unreadableMarkerIsStillAnOwnWrite() throws {
    let store = try freshStore()
    let older = try #require(try store.copyText("older", clock: clock).itemID)
    _ = try store.copyText("newer", clock: clock)
    let plan = try store.writePlan(for: older, mode: .normal)

    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, entries(plan, marker: .unavailable))
    let outcome = try store.ingest(snapshot, context: CaptureContext(now: now))

    #expect(outcome == .ownWriteTouched(older))
    #expect(snapshot.reads.isEmpty, "the type list alone identifies an own write")
    #expect(try store.allItems(.text).count == 2, "an own write is never stored as a new copy")
    #expect(try store.allItems(.text).first?.id == older)
  }

  @Test("marker present but no item remembered (e.g. after a relaunch): ignored, nothing read, nothing stored")
  func markerWithNothingRememberedIsIgnored() throws {
    // The write happened in an earlier run: a different store instance planned it.
    let directory = try makeTemporaryStoreDirectory()
    let id: ItemID
    let plan: WritePlan
    do {
      let earlier = try ClipStore(directory: directory)
      id = try #require(try earlier.copyText("from last run", clock: clock).itemID)
      plan = try earlier.writePlan(for: id, mode: .normal)
    }
    let relaunched = try ClipStore(directory: directory)

    for marker in [Provider.bytes(Data(id.rawValue.utf8)), .unavailable] {
      let (count, now) = clock.tick()
      let snapshot = RecordingSnapshot(changeCount: count, entries(plan, marker: marker))
      let outcome = try relaunched.ingest(snapshot, context: CaptureContext(now: now))
      #expect(outcome == .skipped(.ownWriteUnknownItem))
      #expect(snapshot.reads.isEmpty)
      #expect(try relaunched.allItems(.text).count == 1, "nothing new is stored")
    }
  }

  @Test("marker present and the remembered item was deleted: ignored, nothing read, nothing stored")
  func markerForDeletedItemIsIgnored() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("gone soon", clock: clock).itemID)
    let plan = try store.writePlan(for: id, mode: .normal)
    try store.delete(id)

    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, entries(plan, marker: .unavailable))
    #expect(try store.ingest(snapshot, context: CaptureContext(now: now)) == .skipped(.ownWriteUnknownItem))
    #expect(snapshot.reads.isEmpty)
    #expect(try store.allItems(.text).isEmpty)
  }

  @Test("marker stripped: the recorded changeCount still identifies the own write")
  func strippedMarkerUsesRecordedChangeCount() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("a", clock: clock).itemID)
    let b = try #require(try store.copyText("b", clock: clock).itemID)
    _ = try store.writePlan(for: a, mode: .normal)
    let (count, now) = clock.tick()
    try store.recordOwnWrite(itemID: b, changeCount: count)

    let snapshot = RecordingSnapshot(changeCount: count, [(T.plainText, .text("b"))])
    #expect(try store.ingest(snapshot, context: CaptureContext(now: now)) == .ownWriteTouched(b))
    #expect(snapshot.reads.isEmpty)
    #expect(try store.allItems(.text).count == 2)
  }

  @Test("an ordinary copy without the marker is still captured")
  func ordinaryCopyStillCaptured() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("a", clock: clock).itemID)
    _ = try store.writePlan(for: a, mode: .normal)
    #expect(try store.copyText("something else", clock: clock).itemID != nil)
    #expect(try store.allItems(.text).count == 2)
  }
}
