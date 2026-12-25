import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// The person deletes a clip that is still on show under its own ID, but has just joined an older one.
@Suite("Delete of a half that has just joined an older clip")
struct DeletedJoinedHalfTests {
  private static let rich = (PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich")))
  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("joined-half")) }

  /// `n` is the copy, so a second look has the same one.
  private func look(_ n: Int, whole: Bool = false, completing: ItemID? = nil, halfWasOlder: Bool = false) throws -> ItemID {
    let context = CaptureContext(frontmostAppBundleID: "com.example.new", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + (whole ? [Self.rich] : []))
    return try #require(try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context),
                                         completing: completing, halfWasOlder: halfWasOlder)?.itemID)
  }
  private func joined() throws -> (half: ItemID, clip: ItemID) {
    let clip = try look(1, whole: true), half = try look(2)
    #expect(half != clip)
    #expect(try look(2, whole: true, completing: half) == clip && store.current(half) == clip)
    return (half, clip)
  }
  private func shown() throws -> [ItemID] { try store.allItems(.text).map(\.id) }

  @Test("In the Library: the clip is hidden, Undo brings it back, and without Undo it goes")
  func staged() throws {
    let (half, clip) = try joined(), before = try store.summary(clip)
    let first = try store.stageDelete([half], asked: true)
    #expect(try shown().isEmpty)
    #expect(try store.undoStagedDelete(token: first) == [clip])
    #expect(try store.summary(clip) == before)
    let second = try store.stageDelete([half], asked: true)
    #expect(try store.commitStagedDelete(token: second))
    #expect(try store.missingClips([clip.rawValue]) == [clip.rawValue])
  }

  @Test("In the panel: the clip goes", arguments: [false, true])
  func direct(several: Bool) throws {
    let (half, clip) = try joined()
    if several { try store.delete([half], asked: store.stagedSoFar) } else { try store.delete(half, asked: store.stagedSoFar) }
    #expect(try store.missingClips([clip.rawValue]) == [clip.rawValue])
  }

  @Test("Control: a half that was an older clip is still one of its own, so only that one goes")
  func olderClip() throws {
    let plain = try look(1), rich = try look(2, whole: true)
    #expect(try look(3) == plain)
    #expect(try look(3, whole: true, completing: plain, halfWasOlder: true) == rich)
    #expect(store.current(plain) == rich, "a paste of the half that was on show means the whole copy")
    try store.delete(plain, asked: store.stagedSoFar)
    #expect(try shown() == [rich])
  }
}
