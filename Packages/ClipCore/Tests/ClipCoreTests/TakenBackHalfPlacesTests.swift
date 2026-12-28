import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// The first half of a copy, its whole joined an older clip, and then the copy was marked as secret. What the
/// person does with the half from then on, or did just before, touches that clip only: the older clip stays,
/// and Undo brings nothing of the secret copy back.
@Suite("A secret copy is taken back, and its first half is deleted or brought back")
struct TakenBackHalfPlacesTests {
  private static let rich = (PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich")))
  private static let mark = (PasteboardTypes.concealed, Provider.text(""))
  private static func own(_ seed: UInt64) -> (String, Provider) { ("com.example.own", .bytes(Synthetic.bytes(count: 600, seed: seed))) }

  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("taken-back-half-places")) }

  /// `n` is the copy, so a later look has the same one.
  @discardableResult
  private func look(_ n: Int, _ more: [(String, Provider)] = [], completing: ItemID? = nil, halfWasOlder: Bool = true) throws -> IngestOutcome? {
    let context = CaptureContext(frontmostAppBundleID: "com.example.\(n)", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + more)
    return try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context),
                            completing: completing, halfWasOlder: completing != nil && halfWasOlder)
  }

  private func plan(_ id: ItemID) throws -> WritePlan { try store.writePlan(for: id, mode: .normal, remember: false) }

  @Test("A half that was no clip of its own: deleting it once more leaves the older clip")
  func ghostDeleted() throws {
    let whole = try #require(try look(1, [Self.rich])?.itemID), before = try store.summary(whole)
    let half = try #require(try look(2)?.itemID)
    try #require(try look(2, [Self.rich], completing: half, halfWasOlder: false) == .merged(whole))
    try #require(store.ownClip(half) == whole, "control: it means the older clip")
    #expect(try look(2, [Self.rich, Self.mark], completing: whole) == .skipped(.concealed))
    #expect(store.ownClip(half) == half)
    // A list that was read before can still show it.
    try store.delete(half, asked: store.stagedSoFar)
    #expect(try store.allItems(.text).map(\.id) == [whole])
    #expect(try store.summary(whole) == before)
    #expect(GoneClips(of: [half]).next(in: store) == [half])
  }

  @Test("Deleted between the looks, then the mark: nothing is pasted for it, and the older clip is as it was")
  func deletedBetweenLooks() throws {
    let plain = try #require(try look(1)?.itemID), whole = try #require(try look(2, [Self.own(1), Self.rich])?.itemID)
    let before = try store.summary(whole), content = try plan(whole)
    try #require(try look(3) == .merged(plain))
    try store.delete(plain)
    try #require(try look(3, [Self.own(2), Self.rich], completing: plain) == .merged(whole))
    try #require(try plan(whole) != content, "control: the copy's private format is there")
    #expect(try look(3, [Self.own(2), Self.rich, Self.mark], completing: whole) == .skipped(.concealed))
    #expect(throws: ClipCoreError.self) { try plan(plain) }
    #expect(try store.summary(whole) == before && plan(whole) == content)
    try store.delete(plain, asked: store.stagedSoFar)
    #expect(try store.allItems(.text).map(\.id) == [whole])
  }

  /// When the person deletes the half, with Undo.
  enum Moment: CaseIterable { case betweenLooks, beforeMark }

  @Test("Undo after the mark brings the half back as it was before the copy, without its private format", arguments: Moment.allCases)
  func halfUndone(_ moment: Moment) throws {
    let plain = try #require(try look(1, [Self.own(1)])?.itemID), whole = try #require(try look(2, [Self.rich])?.itemID)
    let before = try [store.summary(plain), store.summary(whole)], content = try [plan(plain), plan(whole)]
    try #require(try look(3, [Self.own(2)]) == .merged(plain))
    var token: Int?
    if moment == .betweenLooks { token = try store.stageDelete([plain], asked: true) }
    try #require(try look(3, [Self.own(2), Self.rich], completing: plain) == .merged(whole))
    if moment == .beforeMark { token = try store.stageDelete([plain], asked: true) }
    #expect(try look(3, [Self.own(2), Self.rich, Self.mark], completing: whole) == .skipped(.concealed))
    #expect(throws: ClipCoreError.self) { try plan(plain) } // it still waits for its delete
    #expect(try store.undoStagedDelete(token: #require(token)) == [plain])
    #expect(try [store.summary(plain), store.summary(whole)] == before)
    #expect(try [plan(plain), plan(whole)] == content)
  }

  @Test("Undo after the mark brings the older clip back without the copy")
  func wholeUndone() throws {
    let plain = try #require(try look(1)?.itemID), whole = try #require(try look(2, [Self.own(1), Self.rich])?.itemID)
    let before = try [store.summary(plain), store.summary(whole)], content = try [plan(plain), plan(whole)]
    try #require(try look(3) == .merged(plain))
    try #require(try look(3, [Self.own(2), Self.rich], completing: plain) == .merged(whole))
    let token = try store.stageDelete([whole], asked: true)
    #expect(try look(3, [Self.own(2), Self.rich, Self.mark], completing: whole) == .skipped(.concealed))
    #expect(try plan(plain) == content[0])
    #expect(try store.undoStagedDelete(token: token) == [whole])
    #expect(try [store.summary(plain), store.summary(whole)] == before)
    #expect(try [plan(plain), plan(whole)] == content)
  }

  @Test("The next launch removes a noted copy, and leaves the clip that equalled its first half")
  func notedForTheNextLaunch() throws {
    let folder = try makeTemporaryStoreDirectory("taken-back-half-noted")
    var plain: ItemID?
    do {
      let store = try ClipStore(directory: folder)
      func look(_ n: Int, _ more: [(String, Provider)] = [], completing: ItemID? = nil) throws -> ItemID {
        let context = CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
        let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + more)
        return try #require(try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context),
                                             completing: completing, halfWasOlder: completing != nil)?.itemID)
      }
      plain = try look(1)
      try #require(try look(2) == plain)
      let whole = try look(2, [Self.rich], completing: plain)
      try #require(whole != plain)
      store.noteMark(on: whole)
    }
    let left = try ClipStore(directory: folder).allItems(.text)
    #expect(left.map(\.id) == [plain])
    #expect(left.map(\.numberOfCopies) == [1])
  }
}
