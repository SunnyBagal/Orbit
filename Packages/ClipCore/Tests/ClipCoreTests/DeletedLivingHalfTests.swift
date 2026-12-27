import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// A plain clip equalled the first half of a copy whose whole is a rich clip, and both are in the history. The
/// plain one is deleted: whoever waits to hear which clips are gone hears of it, though the rich one stays.
@Suite("A clip that equalled the first half of a copy is deleted, and the whole one stays")
struct DeletedLivingHalfTests {
  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("deleted-living-half")) }

  /// `n` is the copy, so a second look has the same one.
  private func look(_ n: Int, whole: Bool = false, completing: ItemID? = nil, halfWasOlder: Bool = false) throws -> ItemID {
    let context = CaptureContext(frontmostAppBundleID: "com.example.new", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    let rich = whole ? [(PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich")))] : []
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + rich)
    return try #require(try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context),
                                         completing: completing, halfWasOlder: halfWasOlder)?.itemID)
  }

  @Test("It is named as gone, once", arguments: [false, true])
  func isNamed(staged: Bool) throws {
    let plain = try look(1), rich = try look(2, whole: true)
    try #require(try look(3) == plain)
    try #require(try look(3, whole: true, completing: plain, halfWasOlder: true) == rich)
    let gone = GoneClips(of: [plain])
    #expect(gone.next(in: store).isEmpty)
    if staged {
      let token = try store.stageDelete([plain], asked: true)
      #expect(gone.next(in: store).isEmpty) // Undo can still bring it back
      #expect(try store.commitStagedDelete(token: token))
    } else {
      try store.delete(plain)
    }
    #expect(try store.missingClips([plain.rawValue, rich.rawValue]) == [plain.rawValue])
    #expect(gone.next(in: store) == [plain])
    #expect(gone.next(in: store).isEmpty)
  }

  @Test("Control: a half that is no clip of its own isn't gone while the clip that it joined is there")
  func noClipOfItsOwn() throws {
    let rich = try look(1, whole: true), half = try look(2)
    try #require(try look(2, whole: true, completing: half) == rich)
    let gone = GoneClips(of: [half])
    #expect(gone.next(in: store).isEmpty)
    try store.delete(rich)
    #expect(gone.next(in: store) == [half])
  }
}
