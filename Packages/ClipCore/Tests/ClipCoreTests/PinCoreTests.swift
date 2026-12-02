import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Pins core (SPEC Pins and Selection; F038, F039), beyond the frozen tests: reorder
/// bounds, per-panel lists, idempotent pinning, re-pinning, dedup keeping the pin's
/// place, and quick slots / initial selection when pins or few items exist.
@Suite("Pins core: lists, reorder, quick slots, initial selection")
struct PinCoreTests {
  let clock = Clock()

  @Test("movePin clamps at both ends of the list")
  func reorderClamps() throws {
    let store = try freshStore()
    let ids = try (0..<3).map { try #require(try store.copyText("p\($0)", clock: clock).itemID) }
    for id in ids { try store.pin(id) }
    try store.movePin(ids[2], by: -10)
    #expect(try store.pins(.text).map(\.id) == [ids[2], ids[0], ids[1]])
    try store.movePin(ids[2], by: 10)
    #expect(try store.pins(.text).map(\.id) == [ids[0], ids[1], ids[2]])
    try store.movePin(ids[1], by: 0)
    #expect(try store.pins(.text).map(\.id) == [ids[0], ids[1], ids[2]])
  }

  @Test("pins are listed per panel; reordering one panel leaves the other alone")
  func perPanel() throws {
    let store = try freshStore()
    let t1 = try #require(try store.copyText("text one", clock: clock).itemID)
    let image = try #require(try store.copy([(T.png, .bytes(Synthetic.image(width: 8, height: 8, format: .png, seed: 3)))], clock: clock).0.itemID)
    let t2 = try #require(try store.copyText("text two", clock: clock).itemID)
    try store.pin(t1)
    try store.pin(image)
    try store.pin(t2)
    #expect(try store.pins(.text).map(\.id) == [t1, t2])
    #expect(try store.pins(.images).map(\.id) == [image])
    try store.movePin(t2, by: -1)
    #expect(try store.pins(.text).map(\.id) == [t2, t1])
    #expect(try store.pins(.images).map(\.id) == [image])
  }

  @Test("pinning an already pinned item keeps its place; re-pinning after unpin goes last")
  func pinIdempotentAndRepin() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("a", clock: clock).itemID)
    let b = try #require(try store.copyText("b", clock: clock).itemID)
    try store.pin(a)
    try store.pin(b)
    try store.pin(a)
    #expect(try store.pins(.text).map(\.id) == [a, b])
    try store.unpin(a)
    try store.pin(a)
    #expect(try store.pins(.text).map(\.id) == [b, a])
  }

  @Test("a dedup re-copy keeps the pin and its place in the list")
  func dedupKeepsPinPlace() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("first pin", clock: clock).itemID)
    let b = try #require(try store.copyText("second pin", clock: clock).itemID)
    try store.pin(a)
    try store.pin(b)
    #expect(try store.copyText("first pin", clock: clock) == .merged(a))
    #expect(try store.pins(.text).map(\.id) == [a, b])
    #expect(try store.quickSlots().allSatisfy { $0.id != a && $0.id != b })
  }

  @Test("moving an unpinned item changes nothing; unknown items throw")
  func reorderEdgeCases() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("a", clock: clock).itemID)
    let loose = try #require(try store.copyText("loose", clock: clock).itemID)
    try store.pin(a)
    try store.movePin(loose, by: -1)
    #expect(try store.pins(.text).map(\.id) == [a])
    #expect(try !store.summary(loose).isPinned)
    #expect(throws: ClipCoreError.unknownItem(ItemID("missing"))) { try store.movePin(ItemID("missing"), by: 1) }
    #expect(throws: ClipCoreError.unknownItem(ItemID("missing"))) { try store.unpin(ItemID("missing")) }
  }

  @Test("quick slots skip pins and may be fewer than nine; no initial selection without an unpinned item")
  func fewItemsAndOnlyPins() throws {
    let store = try freshStore()
    #expect(try store.quickSlots().isEmpty)
    #expect(try store.initialSelection() == nil)
    let pinned = try #require(try store.copyText("only a pin", clock: clock).itemID)
    try store.pin(pinned)
    #expect(try store.quickSlots().isEmpty)
    #expect(try store.initialSelection() == nil)
    let older = try #require(try store.copyText("older", clock: clock).itemID)
    let newer = try #require(try store.copyText("newer", clock: clock).itemID)
    #expect(try store.quickSlots().map(\.id) == [newer, older])
    #expect(try store.initialSelection()?.id == newer)
  }

  @Test("a re-copy moves an item to the front of the quick slots; unpinning puts it back by recency")
  func quickSlotsFollowRecency() throws {
    let store = try freshStore()
    let ids = try (0..<10).map { try #require(try store.copyText("item \($0)", clock: clock).itemID) }
    #expect(try store.quickSlots().map(\.id) == Array(ids.reversed().prefix(9)))
    #expect(try store.copyText("item 0", clock: clock) == .merged(ids[0]))
    #expect(try store.quickSlots().first?.id == ids[0])
    try store.pin(ids[0])
    #expect(try store.quickSlots().first?.id == ids[9])
    try store.unpin(ids[0])
    #expect(try store.quickSlots().first?.id == ids[0])
    #expect(try store.initialSelection()?.id == ids[0])
  }
}
