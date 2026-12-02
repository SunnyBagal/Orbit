import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Dedup core (SPEC capture pipeline 4, 5 and 7; DD-5, DD-8). The frozen tests for
/// F012, F024 and F025 cover the headline cases; these cover the edges: canonical order,
/// hash framing, own writes before dedup, re-copy after delete, caps, the deny-list,
/// write plans with unknown types, and pin storage.
@Suite("Dedup core: hash, newest set wins, caps")
struct DedupCoreTests {
  let clock = Clock()

  // MARK: Hash

  @Test("type order within a pasteboard item doesn't change the hash")
  func typeOrderIsCanonical() throws {
    let store = try freshStore()
    let rtf = Synthetic.rtf("same")
    let first = try #require(try store.copy([(T.plainText, .text("same")), (T.rtf, .bytes(rtf))], clock: clock).0.itemID)
    let second = try store.copy([(T.rtf, .bytes(rtf)), (T.plainText, .text("same"))], clock: clock).0
    #expect(second == .merged(first))
    #expect(try store.allItems(.text).count == 1)
  }

  @Test("hash framing: two sets that concatenate to the same bytes stay separate items")
  func framingPreventsConcatenationCollisions() throws {
    let store = try freshStore()
    // Set A: RTF "c", plain text "ab". Set B: RTF only, whose bytes are A's RTF bytes,
    // then A's plain-text type name and bytes. In canonical order (RTF sorts first) an
    // unframed hash input is identical for both.
    let a: [(String, Data)] = [(T.rtf, Data("c".utf8)), (T.plainText, Data("ab".utf8))]
    let b: [(String, Data)] = [(T.rtf, Data(("c" + T.plainText + "ab").utf8))]
    func unframed(_ set: [(String, Data)]) -> Data {
      set.sorted { $0.0 < $1.0 }.reduce(into: Data()) { $0 += Data($1.0.utf8) + $1.1 }
    }
    #expect(unframed(a) == unframed(b), "the pair collides without framing")

    let first = try #require(try store.copy(a.map { ($0.0, .bytes($0.1)) }, clock: clock).0.itemID)
    let second = try store.copy(b.map { ($0.0, .bytes($0.1)) }, clock: clock).0
    #expect(second.itemID != nil)
    #expect(second != .merged(first), "different sets must never merge")
    #expect(try store.allItems(.text).count == 2)
  }

  @Test("multi-item copies: the pasteboard item order is part of the hash")
  func pasteboardItemOrderMatters() throws {
    let store = try freshStore()
    let one = RecordingItem([(T.plainText, .text("one"))])
    let two = RecordingItem([(T.plainText, .text("two"))])
    let (count, now) = clock.tick()
    let first = try store.ingest(RecordingSnapshot(changeCount: count, items: [one, two]), context: CaptureContext(now: now))
    let firstID = try #require(first.itemID)
    let (again, later) = clock.tick()
    let same = try store.ingest(
      RecordingSnapshot(changeCount: again, items: [RecordingItem([(T.plainText, .text("one"))]), RecordingItem([(T.plainText, .text("two"))])]),
      context: CaptureContext(now: later))
    #expect(same == .merged(firstID))
    let (swapped, latest) = clock.tick()
    let reversed = try store.ingest(
      RecordingSnapshot(changeCount: swapped, items: [RecordingItem([(T.plainText, .text("two"))]), RecordingItem([(T.plainText, .text("one"))])]),
      context: CaptureContext(now: latest))
    #expect(reversed.itemID != nil && reversed != .merged(firstID))
  }

  // MARK: Newest set wins

  @Test("unknown types never take part in the hash, but the newest set replaces the stored one")
  func unknownTypesReplacedNotHashed() throws {
    let store = try freshStore()
    let id = try #require(try store.copy([(T.plainText, .text("same")), ("com.example.old", .bytes(Data("old".utf8)))], clock: clock).0.itemID)
    let outcome = try store.copy([(T.plainText, .text("same")), ("com.example.new", .bytes(Data("new".utf8)))], clock: clock).0
    #expect(outcome == .merged(id))
    let types = try store.representations(id).map(\.type)
    #expect(types.contains("com.example.new"))
    #expect(!types.contains("com.example.old"), "the stored set is replaced, not merged")
    let summary = try store.summary(id)
    #expect(summary.numberOfCopies == 2)
  }

  @Test("an own write returns before dedup: a plain-text paste never overwrites the richer copy")
  func ownWriteBeforeDedup() throws {
    let store = try freshStore()
    let rich = try #require(try store.copy([(T.plainText, .text("rich")), (T.rtf, .bytes(Synthetic.rtf("rich")))], clock: clock).0.itemID)
    let before = try store.representations(rich)
    // The own write comes the way the app makes it: from the write plan.
    let plan = try store.writePlan(for: rich, mode: .plainText)
    let (count, now) = clock.tick()
    let outcome = try store.ingest(RecordingSnapshot(changeCount: count, entries(plan)), context: CaptureContext(now: now))
    #expect(outcome == .ownWriteTouched(rich))
    #expect(try store.representations(rich) == before)
    #expect(try store.summary(rich).numberOfCopies == 1, "an own write isn't a re-copy")
    #expect(try store.allItems(.text).count == 1)
  }

  @Test("re-copy after delete: a new item is stored, not swallowed by dedup or own-write state")
  func recopyAfterDelete() throws {
    let store = try freshStore()
    let first = try #require(try store.copyText("again", clock: clock).itemID)
    _ = try store.writePlan(for: first, mode: .normal)
    try store.delete(first)
    let second = try store.copyText("again", clock: clock)
    let id = try #require(second.itemID)
    #expect(second == .stored(id))
    #expect(id != first)
    #expect(try store.summary(id).numberOfCopies == 1)
    #expect(try store.allItems(.text).count == 1)
  }

  @Test("a pasteboard change while an unknown type is read stops the capture before the dedup lookup")
  func changeDuringUnknownReadNeverMerges() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("same", clock: clock).itemID)
    let (count, now) = clock.tick()
    let snapshot = MovesOnAfterRead(changeCount: count, readsBeforeChange: 2, [
      (T.plainText, Data("same".utf8)), ("com.example.private", Data("late".utf8)),
    ])
    let outcome = try store.ingest(snapshot, context: CaptureContext(now: now))
    #expect(outcome == .skipped(.changedDuringCapture))
    #expect(snapshot.readTypes == [T.plainText, "com.example.private"], "the change came with the unknown type's read")
    #expect(try store.summary(id).numberOfCopies == 1, "no merge into the stored item")
    #expect(try !store.representations(id).contains { $0.type == "com.example.private" })
  }

  // MARK: Caps and the deny-list

  @Test("deny-listed types are never read or stored; the drop is reported without a size")
  func denyListNeverRead() throws {
    let store = try freshStore()
    let (outcome, snapshot) = try store.copy([
      (T.plainText, .text("page")),
      (T.webArchive, .bytes(Synthetic.bytes(count: 64, seed: 1))),
      (T.legacyWebArchive, .bytes(Synthetic.bytes(count: 64, seed: 2))),
      ("dyn.ah62d4rv4gu8y", .bytes(Synthetic.bytes(count: 64, seed: 3))),
      ("com.microsoft.ole.source.example", .bytes(Synthetic.bytes(count: 64, seed: 4))),
    ], clock: clock)
    let id = try #require(outcome.itemID)
    #expect(snapshot.readTypes == [T.plainText])
    #expect(try store.representations(id).map(\.type) == [T.plainText])
    let dropped = try store.lastDroppedRepresentations()
    #expect(dropped.filter { $0.reason == .denyListed }.count == 4)
    #expect(dropped.allSatisfy { $0.byteCount == nil })
  }

  @Test("PNG and file URLs are stored as an image and a reference, outside the unknown-type caps")
  func imagesAndFileURLsAreNotUnknown() throws {
    let store = try freshStore()
    let png = Synthetic.image(width: 96, height: 64, format: .png, seed: 1)
    let tiff = Synthetic.image(width: 96, height: 64, format: .tiff, seed: 1)
    let fileURL = Synthetic.fileURL("/tmp/orbit-synthetic/image-reference")
    let (outcome, snapshot) = try store.copy([
      (T.tiff, .lazy(delay: 0, tiff)),
      (T.png, .bytes(png)),
      (T.fileURL, .bytes(fileURL)),
    ], clock: clock)
    let id = try #require(outcome.itemID)
    #expect(outcome == .stored(id))
    #expect(snapshot.readTypes == [T.png, T.fileURL])
    #expect(try store.summary(id).panel == .images)
    let representations = try store.representations(id)
    #expect(representations.count == 2)
    #expect(representations.contains(Representation(type: T.png, data: png)))
    #expect(representations.contains(Representation(type: T.fileURL, data: fileURL)))
    #expect(try store.lastDroppedRepresentations().isEmpty)

    let plan = try store.writePlan(for: id, mode: .normal)
    #expect(plan.items.count == 2)
    #expect(plan.items.first?[T.png] == .data(png))
    #expect(plan.items.last == [T.fileURL: .data(fileURL)])
  }

  @Test("markers are never stored as representations")
  func markersNotStored() throws {
    let store = try freshStore()
    let (outcome, _) = try store.copy([
      (T.plainText, .text("from an app")), (T.source, .text("com.example.app")),
    ], clock: clock)
    let id = try #require(outcome.itemID)
    #expect(try store.representations(id).map(\.type) == [T.plainText])
    #expect(try store.summary(id).sourceApp == "com.example.app")
  }

  @Test("drops are reported for the most recent ingest only")
  func dropsResetPerIngest() throws {
    let store = try freshStore()
    _ = try store.copy([(T.plainText, .text("big")), ("com.example.big", .bytes(Synthetic.bytes(count: 1_100_000, seed: 1)))], clock: clock)
    let dropped = try store.lastDroppedRepresentations()
    #expect(dropped.count == 1)
    #expect(dropped.first?.type == "com.example.big")
    #expect(dropped.first?.byteCount == 1_100_000)
    #expect(dropped.first?.reason == .overTypeCap)
    _ = try store.copyText("small", clock: clock)
    #expect(try store.lastDroppedRepresentations().isEmpty)
  }

  @Test("an unknown type exactly at the 1 MB cap is kept")
  func unknownAtCapKept() throws {
    let store = try freshStore()
    let exact = Synthetic.bytes(count: 1_000_000, seed: 7)
    let id = try #require(try store.copy([(T.plainText, .text("edge")), ("com.example.exact", .bytes(exact))], clock: clock).0.itemID)
    #expect(try store.representations(id).first { $0.type == "com.example.exact" }?.data == exact)
  }

  // MARK: Write plans and pins

  @Test("write plans carry stored unknown types; the plain-text plan leaves them out")
  func writePlansWithUnknownTypes() throws {
    let store = try freshStore()
    let custom = Data("custom".utf8)
    let id = try #require(try store.copy([(T.plainText, .text("x")), ("com.example.custom", .bytes(custom))], clock: clock).0.itemID)
    let normal = try store.writePlan(for: id, mode: .normal)
    #expect(normal.items.first?["com.example.custom"] == .data(custom))
    let plain = try store.writePlan(for: id, mode: .plainText)
    #expect(plain.items.allSatisfy { $0["com.example.custom"] == nil })
  }

  @Test("pin and unpin store the pin; a merge keeps it")
  func pinStorage() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("keep me", clock: clock).itemID)
    try store.pin(id)
    #expect(try store.summary(id).isPinned)
    #expect(try store.copyText("keep me", clock: clock) == .merged(id))
    #expect(try store.summary(id).isPinned)
    try store.unpin(id)
    #expect(try !store.summary(id).isPinned)
    #expect(throws: ClipCoreError.unknownItem(ItemID("missing"))) { try store.pin(ItemID("missing")) }
  }

  /// The pasteboard as the app would write `plan`.
  private func entries(_ plan: WritePlan) -> [(String, Provider)] {
    plan.items.flatMap { item in
      item.map { type, value -> (String, Provider) in
        switch value {
        case .data(let data): (type, .bytes(data))
        case .lazyImageConversion: (type, .lazy(delay: 1.0, Data()))
        }
      }
    }
  }
}

/// One pasteboard item whose changeCount moves on once `readsBeforeChange` reads are done.
private final class MovesOnAfterRead: PasteboardSnapshot, PasteboardItemSnapshot, @unchecked Sendable {
  let changeCount: Int
  let types: [String]
  private let values: [String: Data]
  private let readsBeforeChange: Int
  private let lock = NSLock()
  private var _readTypes: [String] = []
  var readTypes: [String] { lock.withLock { _readTypes } }
  var currentChangeCount: Int { changeCount + (readTypes.count >= readsBeforeChange ? 1 : 0) }
  var items: [any PasteboardItemSnapshot] { [self] }

  init(changeCount: Int, readsBeforeChange: Int, _ entries: [(String, Data)]) {
    self.changeCount = changeCount
    self.readsBeforeChange = readsBeforeChange
    types = entries.map(\.0)
    values = Dictionary(uniqueKeysWithValues: entries)
  }

  func data(forType type: String) -> Data? {
    lock.withLock { _readTypes.append(type) }
    return values[type]
  }
}
