import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// A plain clip equalled the first half of a copy whose whole is a rich clip. While both are in the history the
/// plain one's ID means the rich one. Once the rich one is deleted, the plain one stands for itself again.
@Suite("A clip that equalled the first half of a copy, after the whole one is deleted")
struct LivingHalfTests {
  private static let rich = (PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich")))
  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("living-half")) }

  /// `n` is the copy, so a second look has the same one.
  private func look(_ n: Int, whole: Bool = false, completing: ItemID? = nil, halfWasOlder: Bool = false) throws -> ItemID {
    let context = CaptureContext(frontmostAppBundleID: "com.example.new", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + (whole ? [Self.rich] : []))
    return try #require(try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context),
                                         completing: completing, halfWasOlder: halfWasOlder)?.itemID)
  }
  private func both() throws -> (plain: ItemID, rich: ItemID) {
    let plain = try look(1), rich = try look(2, whole: true)
    try #require(try look(3) == plain)
    try #require(try look(3, whole: true, completing: plain, halfWasOlder: true) == rich)
    try #require(try store.writePlan(for: plain, mode: .normal).itemID == rich)
    return (plain, rich)
  }
  /// `id` pastes and drags as itself, without the rich part.
  private func standsForItself(_ id: ItemID) throws {
    #expect(store.current(id) == id)
    let plan = try store.writePlan(for: id, mode: .normal)
    #expect(plan.itemID == id && plan.items.count == 1)
    #expect(plan.items.first?[PasteboardTypes.plainText] != nil && plan.items.first?[PasteboardTypes.rtf] == nil)
    #expect(try store.dragKind(of: id) == .text([PasteboardTypes.plainText]))
    #expect(!store.isHidden(id))
  }

  @Test("Staged: the plain clip stands for itself, and after Undo for the whole copy again")
  func staged() throws {
    let (plain, rich) = try both(), token = try store.stageDelete([rich], asked: true)
    try standsForItself(plain)
    #expect(try store.undoStagedDelete(token: token) == [rich])
    #expect(store.current(plain) == rich)
    #expect(try store.writePlan(for: plain, mode: .normal).itemID == rich)
  }

  @Test("Deleted for good: the plain clip stands for itself", arguments: [false, true])
  func forGood(wasStaged: Bool) throws {
    let (plain, rich) = try both()
    if wasStaged { #expect(try store.commitStagedDelete(token: store.stageDelete([rich], asked: true))) } else { try store.delete(rich) }
    try standsForItself(plain)
  }

  @Test("The plain clip is deleted as well: nothing is left to paste", arguments: [false, true])
  func bothDeleted(staged: Bool) throws {
    let (plain, rich) = try both()
    if staged { _ = store.beginStagingDelete([rich]) } else { try store.delete(rich) }
    try standsForItself(plain)
    _ = store.beginStagingDelete([plain])
    #expect(store.isHidden(plain))
    #expect(throws: ClipCoreError.self) { try store.writePlan(for: plain, mode: .normal) }
    #expect(throws: ClipCoreError.self) { try store.dragKind(of: plain) }
  }

  @Test("Control: a half that is no clip of its own goes with the whole copy", arguments: [false, true])
  func noClipOfItsOwn(staged: Bool) throws {
    let rich = try look(1, whole: true), half = try look(2)
    try #require(try look(2, whole: true, completing: half) == rich)
    if staged { _ = store.beginStagingDelete([rich]) } else { try store.delete(rich) }
    #expect(store.current(half) == rich)
    #expect(throws: ClipCoreError.self) { try store.writePlan(for: half, mode: .normal) }
    #expect(GoneClips(of: [half]).next(in: store) == (staged ? [] : [half]))
  }
}
