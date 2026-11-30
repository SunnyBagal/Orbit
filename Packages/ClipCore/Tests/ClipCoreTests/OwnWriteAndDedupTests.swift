import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Own writes and dedup")
struct OwnWriteAndDedupTests {
  let clock = Clock()

  /// Simulates what the app puts on the pasteboard for `plan`, without lazy conversions.
  func pasteboardEntries(_ plan: WritePlan) -> [(String, Provider)] {
    plan.items.flatMap { item in
      item.map { type, value -> (String, Provider) in
        switch value {
        case .data(let data): (type, .bytes(data))
        // Lazy images: must never be read back by capture.
        case .lazyImageConversion: (type, .lazy(delay: 1.0, Data()))
        }
      }
    }
  }

  @Test("F018/F021-F023 every write path carries the item-id marker and source", arguments: [WriteMode.normal, .plainText, .copyOnly])
  func writePlansCarryMarker(mode: WriteMode) throws {
    let store = try freshStore()
    let id = try #require(try store.copy([
      (T.plainText, .text("styled")), (T.rtf, .bytes(Synthetic.rtf("styled"))),
    ], app: "com.apple.TextEdit", clock: clock).0.itemID)
    let plan = try store.writePlan(for: id, mode: mode)
    let all = plan.items.reduce(into: [String: WritePlan.Value]()) { $0.merge($1) { a, _ in a } }
    #expect(all[T.orbitItemID] == .data(Data(id.rawValue.utf8)))
    #expect(all[T.source] == .data(Data("com.apple.TextEdit".utf8)))
  }

  @Test("F018 own write by marker: checked first, nothing read, item only moves to the top")
  func ownWriteByMarker() throws {
    let store = try freshStore()
    let older = try #require(try store.copy([(T.plainText, .text("older")), (T.rtf, .bytes(Synthetic.rtf("older")))], clock: clock).0.itemID)
    _ = try store.copyText("newer", clock: clock)
    let before = try store.representations(older)
    // A plain-text paste of `older` writes a reduced set.
    let plan = try store.writePlan(for: older, mode: .plainText)
    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, pasteboardEntries(plan))
    let outcome = try store.ingest(snapshot, context: CaptureContext(now: now))
    #expect(outcome == .ownWriteTouched(older))
    #expect(snapshot.reads.isEmpty, "the type list alone identifies an own write")
    #expect(try store.representations(older) == before, "an own write never replaces contents")
    #expect(try store.allItems(.text).first?.id == older)
    #expect(try store.allItems(.text).count == 2)
  }

  @Test("F018 own write never reads Orbit's own lazy image conversions")
  func ownWriteImageNotReadBack() throws {
    let store = try freshStore()
    let id = try #require(try store.copy([(T.png, .bytes(Synthetic.image(width: 20, height: 20, format: .png, seed: 1)))], clock: clock).0.itemID)
    let plan = try store.writePlan(for: id, mode: .normal)
    let types = Set(plan.items.flatMap(\.keys))
    #expect(types.contains(T.tiff), "TIFF is offered on demand for paste targets that want it")
    let (count, _) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, pasteboardEntries(plan))
    #expect(try store.ingest(snapshot, context: CaptureContext()) == .ownWriteTouched(id))
    #expect(!snapshot.readTypes.contains(T.tiff))
  }

  @Test("F019 marker stripped by another app: the recorded changeCount still identifies the own write")
  func ownWriteByChangeCount() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("stripped", clock: clock).itemID)
    let (count, _) = clock.tick()
    try store.recordOwnWrite(itemID: id, changeCount: count)
    let snapshot = RecordingSnapshot(changeCount: count, [(T.plainText, .text("stripped"))])
    #expect(try store.ingest(snapshot, context: CaptureContext()) == .ownWriteTouched(id))
    #expect(snapshot.reads.isEmpty)
  }

  @Test("F020 own write for an item deleted meanwhile is ignored")
  func ownWriteUnknownItem() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("gone soon", clock: clock).itemID)
    let plan = try store.writePlan(for: id, mode: .normal)
    try store.delete(id)
    let (count, _) = clock.tick()
    let outcome = try store.ingest(RecordingSnapshot(changeCount: count, pasteboardEntries(plan)), context: CaptureContext())
    #expect(outcome == .skipped(.ownWriteUnknownItem))
    #expect(try store.allItems(.text).isEmpty)
  }

  @Test("F022 plain-text plan: plain text (+ file URLs) only; RTF/HTML-only converted; image-only pastes normally")
  func plainTextPlan() throws {
    let store = try freshStore()
    let rich = try #require(try store.copy([(T.plainText, .text("rich")), (T.rtf, .bytes(Synthetic.rtf("rich"))), (T.html, .bytes(Synthetic.html("rich")))], clock: clock).0.itemID)
    let richTypes = Set(try store.writePlan(for: rich, mode: .plainText).items.flatMap(\.keys))
    #expect(richTypes.isDisjoint(with: [T.rtf, T.html]))
    #expect(richTypes.contains(T.plainText))

    let rtfOnly = try #require(try store.copy([(T.rtf, .bytes(Synthetic.rtf("only rtf")))], clock: clock).0.itemID)
    let converted = try store.writePlan(for: rtfOnly, mode: .plainText)
    let text = converted.items.compactMap { $0[T.plainText] }.first
    #expect(text == .data(Data("only rtf".utf8)))

    let image = try #require(try store.copy([(T.png, .bytes(Synthetic.image(width: 8, height: 8, format: .png, seed: 1)))], clock: clock).0.itemID)
    let imagePlan = Set(try store.writePlan(for: image, mode: .plainText).items.flatMap(\.keys))
    #expect(imagePlan.contains(T.png))
  }

  @Test("F021 multiple file URLs are written as separate pasteboard items")
  func fileURLsSeparateItems() throws {
    let store = try freshStore()
    let snapshot = RecordingSnapshot(changeCount: 1, items: [
      RecordingItem([(T.fileURL, .bytes(Synthetic.fileURL("/tmp/a.txt")))]),
      RecordingItem([(T.fileURL, .bytes(Synthetic.fileURL("/tmp/b.txt")))]),
    ])
    let id = try #require(try store.ingest(snapshot, context: CaptureContext()).itemID)
    let plan = try store.writePlan(for: id, mode: .normal)
    #expect(plan.items.filter { $0[T.fileURL] != nil }.count == 2)
  }

  @Test("F024 dedup ignores volatile types")
  func dedupIgnoresVolatile() throws {
    let store = try freshStore()
    let first = try store.copy([(T.plainText, .text("same")), ("org.chromium.internal.source-rfh-token", .bytes(Synthetic.bytes(count: 16, seed: 1)))], clock: clock).0
    let second = try store.copy([(T.plainText, .text("same")), ("org.chromium.internal.source-rfh-token", .bytes(Synthetic.bytes(count: 16, seed: 2)))], clock: clock).0
    #expect(second == .merged(try #require(first.itemID)))
    #expect(try store.allItems(.text).count == 1)
  }

  @Test("F025 re-copy with richer data replaces the stored set, keeps firstCopiedAt and pin, counts, moves to top")
  func dedupNewestSetWins() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("same text", clock: clock).itemID)
    try store.pin(id)
    let firstCopied = try store.summary(id).firstCopiedAt
    _ = try store.copyText("something else", clock: clock)
    let outcome = try store.copy([
      (T.plainText, .text("same text")), ("com.notion.private", .bytes(Synthetic.bytes(count: 500, seed: 1))),
    ], clock: clock).0
    // Allow-listed hash matches (plain text only) → merged into the existing item.
    #expect(outcome == .merged(id))
    let summary = try store.summary(id)
    #expect(summary.isPinned)
    #expect(summary.firstCopiedAt == firstCopied)
    #expect(summary.numberOfCopies == 2)
    #expect(try store.representations(id).contains { $0.type == "com.notion.private" })
  }

  @Test("F025 re-copy of an unpinned item moves it to the top of its panel")
  func recopyMovesToTop() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("a", clock: clock).itemID)
    _ = try store.copyText("b", clock: clock)
    _ = try store.copyText("a", clock: clock)
    #expect(try store.allItems(.text).map(\.id).first == a)
  }
}
