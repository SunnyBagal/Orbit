import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// The clip that the first half of a copy became is deleted before the whole copy is read.
@Suite("A half deleted between two looks")
struct HalfDeletedBetweenLooksTests {
  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("half-deleted")) }

  private func look(_ n: Int, whole: Bool = false, completing: ItemID? = nil, halfWasOlder: Bool = false) throws -> ItemID? {
    let context = CaptureContext(frontmostAppBundleID: "com.example.new", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    let more = whole ? [(PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich")))] : []
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + more)
    return try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context),
                            completing: completing, halfWasOlder: halfWasOlder)?.itemID
  }

  @Test("The half was an older clip: the whole copy is stored as a new one")
  func olderClipDeleted() throws {
    let old = try #require(try look(1))
    #expect(try look(2) == old)
    try store.delete(old)
    let whole = try #require(try look(2, whole: true, completing: old, halfWasOlder: true))
    #expect(whole != old)
    #expect(try store.allItems(.text).map(\.id) == [whole])
    #expect(try store.summary(whole).numberOfCopies == 1)
  }

  @Test("The older clip can still be brought back with Undo: it returns as it was before the half")
  func olderClipDeletedThenUndone() throws {
    let old = try #require(try look(1)), before = try store.summary(old)
    #expect(try look(2) == old)
    let token = try store.stageDelete([old])
    let whole = try #require(try look(2, whole: true, completing: old, halfWasOlder: true))
    #expect(try store.allItems(.text).map(\.id) == [whole])
    _ = try store.undoStagedDelete(token: token)
    #expect(try store.summary(old) == before)
  }

  @Test("The half was a new clip that the person deleted: nothing is stored", arguments: [false, true])
  func newClipDeleted(staged: Bool) throws {
    let half = try #require(try look(1))
    if staged { _ = try store.stageDelete([half]) } else { try store.delete(half) }
    #expect(try look(1, whole: true, completing: half) == nil)
    #expect(try store.allItems(.text).isEmpty)
  }
}
