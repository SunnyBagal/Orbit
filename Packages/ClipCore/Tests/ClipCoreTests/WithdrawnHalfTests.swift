import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// Three looks at one copy: its first half equalled an older clip, the whole was another clip, and then the mark
/// as secret came. The clip of the first half is as it was too, and its ID means that clip again.
@Suite("A copy is marked as secret after its first half and its whole were two clips")
struct WithdrawnHalfTests {
  private static let rich = (PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich")))
  private static let mark = (PasteboardTypes.concealed, Provider.text(""))
  private static func own(_ seed: UInt64) -> (String, Provider) { ("com.example.own", .bytes(Synthetic.bytes(count: 600, seed: seed))) }

  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("withdrawn-half")) }

  /// `n` is the copy, so a later look has the same one.
  @discardableResult
  private func look(_ n: Int, _ more: [(String, Provider)] = [], completing: ItemID? = nil, halfWasOlder: Bool = true) throws -> IngestOutcome? {
    let context = CaptureContext(frontmostAppBundleID: "com.example.\(n)", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + more)
    return try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context),
                            completing: completing, halfWasOlder: completing != nil && halfWasOlder)
  }

  @Test("The clip of the first half stands for itself again, also while the other can't give the copy back", arguments: [false, true])
  func standsForItself(refused: Bool) throws {
    let plain = try #require(try look(1)?.itemID), whole = try #require(try look(2, [Self.rich])?.itemID)
    let before = try [store.summary(plain), store.summary(whole)]
    #expect(try look(3) == .merged(plain))
    #expect(try look(3, [Self.rich], completing: plain) == .merged(whole))
    #expect(store.current(plain) == whole, "control: it means the whole copy")
    if refused {
      try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE UPDATE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    }
    #expect(try look(3, [Self.rich, Self.mark], completing: whole) == .skipped(.concealed))
    if refused {
      #expect(store.isHidden(whole) && !store.isHidden(plain) && store.current(plain) == plain)
      try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") }
      store.finishRemovals()
    }
    #expect(try [store.summary(plain), store.summary(whole)] == before)
    #expect(store.current(plain) == plain)
    #expect(try store.writePlan(for: plain, mode: .normal).itemID == plain)
  }

  @Test("A first half that was no clip of its own is gone with the copy")
  func noClipOfItsOwn() throws {
    let whole = try #require(try look(1, [Self.rich])?.itemID), half = try #require(try look(2)?.itemID)
    #expect(try look(2, [Self.rich], completing: half, halfWasOlder: false) == .merged(whole))
    #expect(store.current(half) == whole, "control: it means the whole copy")
    #expect(try look(2, [Self.rich, Self.mark], completing: whole) == .skipped(.concealed))
    #expect(throws: ClipCoreError.self) { try store.writePlan(for: half, mode: .normal) }
    #expect(try store.writePlan(for: whole, mode: .normal).itemID == whole)
  }

  @Test("The clip of the first half has its own private formats back, not the copy's", arguments: [false, true])
  func privateFormats(wholeWasOlder: Bool) throws {
    let plain = try #require(try look(1, [Self.own(1)])?.itemID)
    if wholeWasOlder { try look(2, [Self.rich]) }
    let before = try store.summary(plain), plan = try store.writePlan(for: plain, mode: .normal, remember: false)
    #expect(try look(3, [Self.own(2)]) == .merged(plain))
    let whole = try #require(try look(3, [Self.own(2), Self.rich], completing: plain)?.itemID)
    try #require(whole != plain)
    #expect(try look(3, [Self.own(2), Self.rich, Self.mark], completing: whole, halfWasOlder: wholeWasOlder) == .skipped(.concealed))
    if !wholeWasOlder { store.removeSecret(whole) } // As the app does with a clip that the copy made.
    #expect(try store.summary(plain) == before)
    #expect(try store.writePlan(for: plain, mode: .normal, remember: false) == plan)
  }

  @Test("Control: without a mark the clip of the first half still means the whole copy")
  func notMarked() throws {
    let plain = try #require(try look(1)?.itemID), whole = try #require(try look(2, [Self.rich])?.itemID)
    try look(3)
    try look(3, [Self.rich], completing: plain)
    #expect(try look(3, [Self.rich], completing: whole) == .merged(whole))
    #expect(store.current(plain) == whole)
  }
}
