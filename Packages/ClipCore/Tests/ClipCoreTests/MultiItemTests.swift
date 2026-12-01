import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Multi-item pasteboard copies")
struct MultiItemTests {
  let clock = Clock()

  @Test("F009 multi-item copy with same type preserves both items in storage and normal write plan")
  func sameTypeAcrossTwoItemsSurvives() throws {
    let store = try freshStore()
    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, items: [
      RecordingItem([(T.plainText, .text("four"))]),
      RecordingItem([(T.plainText, .text("seven77"))]),
    ])

    let outcome = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.apple.TextEdit", now: now))
    let id = try #require(outcome.itemID)

    // Still one history item and one row.
    #expect(try store.allItems(.text).count == 1)

    // Both items' representations survive storage in original order.
    let reps = try store.representations(id)
    #expect(reps.count == 2)
    #expect(reps.map(\.type) == [T.plainText, T.plainText])
    #expect(reps.map(\.data) == [Data("four".utf8), Data("seven77".utf8)])

    // Normal write plan emits one pasteboard item per stored pasteboard item in original order.
    let plan = try store.writePlan(for: id, mode: .normal)
    #expect(plan.itemID == id)
    try #require(plan.items.count == 2)
    #expect(plan.items[0][T.plainText] == .data(Data("four".utf8)))
    #expect(plan.items[1][T.plainText] == .data(Data("seven77".utf8)))
    #expect(plan.items[0][T.orbitItemID] == .data(Data(id.rawValue.utf8)))
    #expect(plan.items[0][T.source] == .data(Data("com.apple.TextEdit".utf8)))
  }

  @Test("F009 multi-item copy preserves mixed types per item and original order across write modes")
  func mixedTypesAndSkippedItemOrder() throws {
    let store = try freshStore()
    let rtf0 = Synthetic.rtf("first")
    let html2 = Synthetic.html("third")
    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, items: [
      RecordingItem([(T.plainText, .text("first")), (T.rtf, .bytes(rtf0))]),
      RecordingItem([(T.webArchive, .bytes(Data("ignored".utf8)))]),
      RecordingItem([(T.plainText, .text("third")), (T.html, .bytes(html2))]),
    ])

    let id = try #require(try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.example.editor", now: now)).itemID)
    #expect(try store.allItems(.text).count == 1)
    #expect(try store.representations(id).count == 4)

    for mode in [WriteMode.normal, .copyOnly] {
      let plan = try store.writePlan(for: id, mode: mode)
      try #require(plan.items.count == 2, "\(mode)")
      #expect(plan.items[0][T.plainText] == .data(Data("first".utf8)), "\(mode)")
      #expect(plan.items[0][T.rtf] == .data(rtf0), "\(mode)")
      #expect(plan.items[0][T.html] == nil, "\(mode)")
      #expect(plan.items[1][T.plainText] == .data(Data("third".utf8)), "\(mode)")
      #expect(plan.items[1][T.html] == .data(html2), "\(mode)")
      #expect(plan.items[1][T.rtf] == nil, "\(mode)")
      #expect(plan.items[0][T.orbitItemID] == .data(Data(id.rawValue.utf8)), "\(mode)")
    }

    let plainPlan = try store.writePlan(for: id, mode: .plainText)
    try #require(plainPlan.items.count == 2)
    #expect(plainPlan.items[0][T.plainText] == .data(Data("first".utf8)))
    #expect(plainPlan.items[0][T.rtf] == nil)
    #expect(plainPlan.items[1][T.plainText] == .data(Data("third".utf8)))
    #expect(plainPlan.items[1][T.html] == nil)
    #expect(plainPlan.items[0][T.orbitItemID] == .data(Data(id.rawValue.utf8)))
  }

  @Test("F009 multi-item whitespace check skips only when every plain-text item is whitespace without rich text")
  func multiItemWhitespaceCheck() throws {
    let store = try freshStore()

    let (c1, t1) = clock.tick()
    let allBlank = RecordingSnapshot(changeCount: c1, items: [
      RecordingItem([(T.plainText, .text("  "))]),
      RecordingItem([(T.plainText, .text("\n\t"))]),
    ])
    #expect(try store.ingest(allBlank, context: CaptureContext(now: t1)) == .skipped(.whitespaceOnly))

    let (c2, t2) = clock.tick()
    let leadingBlank = RecordingSnapshot(changeCount: c2, items: [
      RecordingItem([(T.plainText, .text("  \n"))]),
      RecordingItem([(T.plainText, .text("second item"))]),
    ])
    let id = try #require(try store.ingest(leadingBlank, context: CaptureContext(now: t2)).itemID)
    let plan = try store.writePlan(for: id, mode: .normal)
    try #require(plan.items.count == 2)
    #expect(plan.items[0][T.plainText] == .data(Data("  \n".utf8)))
    #expect(plan.items[1][T.plainText] == .data(Data("second item".utf8)))
  }

  @Test("F009 duplicate type within one item is deduplicated while same type across items is kept")
  func duplicateTypeWithinSingleItem() throws {
    let store = try freshStore()
    let (count, now) = clock.tick()
    let snapshot = RecordingSnapshot(changeCount: count, items: [
      RecordingItem([(T.plainText, .text("one")), (T.plainText, .text("one-dup"))]),
      RecordingItem([(T.plainText, .text("two"))]),
    ])
    let id = try #require(try store.ingest(snapshot, context: CaptureContext(now: now)).itemID)
    let reps = try store.representations(id)
    #expect(reps.count == 2)
    #expect(reps.map(\.data) == [Data("one".utf8), Data("two".utf8)])
    let plan = try store.writePlan(for: id, mode: .normal)
    try #require(plan.items.count == 2)
    #expect(plan.items[0][T.plainText] == .data(Data("one".utf8)))
    #expect(plan.items[1][T.plainText] == .data(Data("two".utf8)))
  }
}
