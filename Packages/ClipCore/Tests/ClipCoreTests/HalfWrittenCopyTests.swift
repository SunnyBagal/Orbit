import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// A copy that was read half written and then whole, beside older clips that equal the half or the whole.
@Suite("A copy read half written, beside equal clips")
struct HalfWrittenCopyTests {
  private static let rtf = (PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich")))
  private static let unknown = ("com.example.blob", Provider.bytes(Synthetic.bytes(count: 6_000, seed: 3)))
  private static let picture = (PasteboardTypes.png, Provider.bytes(Synthetic.image(width: 24, height: 24, format: .png, seed: 5)))

  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("half-written")) }

  /// `n` is the copy, so a second look has the same one.
  private func copy(_ n: Int, _ more: [(String, Provider)] = [], app: String = "com.example.new", completing: ItemID? = nil) throws -> ItemID {
    let context = CaptureContext(frontmostAppBundleID: app, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + more)
    return try #require(try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context), completing: completing)?.itemID)
  }
  private func clips() throws -> [ItemSummary] { try store.page(.text).items + store.page(.images).items }

  @Test("An older clip that equals the half stays as it was", arguments: [false, true])
  func olderStays(pinned: Bool) throws {
    let old = try copy(1, app: "com.example.old")
    if pinned { try store.pin(old) }
    let before = try store.summary(old)
    let half = try copy(2)
    #expect(half == old)
    let whole = try copy(2, [Self.picture], completing: half)
    #expect(whole != old)
    #expect(try store.summary(old) == before)
    let new = try store.summary(whole)
    #expect(new.panel == .images && new.numberOfCopies == 1 && !new.isPinned && new.sourceApp == "com.example.new")
    #expect(try store.search("synthetic", in: .text).unpinned.items.count + store.search("synthetic", in: .text).pins.count == 1)
  }

  @Test("The half and the whole equal the same clip: one copy more")
  func sameClip() throws {
    let old = try copy(1, [Self.unknown])
    #expect(try copy(2) == old)
    #expect(try copy(2, [Self.unknown], completing: old) == old)
    #expect(try clips().map(\.numberOfCopies) == [2])
  }

  @Test("The half equals one clip and the whole another")
  func twoClips() throws {
    let plain = try copy(1, app: "com.example.old"), rich = try copy(2, [Self.rtf])
    let before = try store.summary(plain)
    #expect(try copy(3) == plain)
    #expect(try copy(3, [Self.rtf], completing: plain) == rich)
    #expect(try store.summary(plain) == before)
    #expect(try store.summary(rich).numberOfCopies == 2)
    #expect(try clips().count == 2)
  }

  @Test("The whole equals an older clip: the half joins it, with its pin", arguments: [false, true])
  func halfJoins(pinned: Bool) throws {
    let old = try copy(1, [Self.rtf]), half = try copy(2)
    #expect(half != old)
    if pinned { try store.pin(half) }
    #expect(try copy(2, [Self.rtf], completing: half) == old)
    let now = try clips()
    #expect(now.map(\.id) == [old] && now[0].numberOfCopies == 2 && now[0].isPinned == pinned)
    #expect(now[0].lastCopiedAt == Date(timeIntervalSince1970: 1_800_000_002))
  }

  @Test("A paste of the half goes to the clip it joined")
  func pasteOfHalf() throws {
    let old = try copy(1, [Self.rtf]), half = try copy(2)
    #expect(store.current(half) == half)
    try #expect(copy(2, [Self.rtf], completing: half) == old)
    #expect(store.current(half) == old && store.current(old) == old)
    #expect(try store.writePlan(for: half, mode: .normal).itemID == old)
    try store.delete(old)
    #expect(throws: ClipCoreError.self) { try store.writePlan(for: half, mode: .normal) }
  }

  @Test("Known limit: a first half takes an older clip's formats that are private to an app")
  func privateFormats() throws {
    let old = try copy(1, [Self.unknown]), before = try store.summary(old), half = try copy(2)
    #expect(half == old)
    _ = try copy(2, [Self.rtf], completing: half)
    let now = try store.summary(old)
    #expect(now.numberOfCopies == before.numberOfCopies && now.lastCopiedAt == before.lastCopiedAt)
    withKnownIssue("They would have to be kept in memory until the last look") { #expect(now == before) }
  }

  @Test("Three looks at one copy change the older clips no more than two")
  func threeLooks() throws {
    let plain = try copy(1), rich = try copy(2, [Self.rtf]), before = try [store.summary(plain), store.summary(rich)]
    let first = try copy(3), second = try copy(3, [Self.rtf], completing: first)
    #expect(first == plain && second == rich)
    let third = try copy(3, [Self.rtf, Self.picture], completing: second)
    #expect(try [store.summary(plain), store.summary(rich)] == before)
    #expect(try store.summary(third).numberOfCopies == 1)
  }

  @Test("Copied again between the looks: only the half is taken back")
  func copiedBetween() throws {
    let old = try copy(1), half = try copy(2)
    #expect(try copy(3, app: "com.example.drop") == old)
    let whole = try copy(2, [Self.rtf], completing: half), now = try store.summary(old)
    #expect(whole != old && now.numberOfCopies == 2 && now.sourceApp == "com.example.drop")
    #expect(now.lastCopiedAt == Date(timeIntervalSince1970: 1_800_000_003))
  }

  @Test("Orbit wrote the older clip between the looks: it keeps that later time")
  func writtenBetween() throws {
    let old = try copy(1), half = try copy(2)
    try store.recordOwnWrite(itemID: old, changeCount: 3)
    #expect(try copy(3) == old)
    _ = try copy(2, [Self.rtf], completing: half)
    let now = try store.summary(old)
    #expect(now.numberOfCopies == 1 && now.lastCopiedAt == Date(timeIntervalSince1970: 1_800_000_003))
  }

  @Test("The older clip was deleted between the looks: nothing comes back")
  func deletedBetween() throws {
    let old = try copy(1)
    #expect(try copy(2) == old)
    try store.delete(old)
    let context = CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_002))
    let snapshot = RecordingSnapshot(changeCount: 2, [(PasteboardTypes.plainText, .text("synthetic text")), Self.rtf])
    #expect(try store.ingest(snapshot, polled: PolledCapture(changeCount: 2, context: context), completing: old) == nil)
    #expect(try clips().isEmpty)
  }
}
