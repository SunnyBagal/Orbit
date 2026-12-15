import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("B07 search fast path and idle memory release")
struct SearchAndIdleMemoryTests {
  @Test("High-frequency FTS search matches pins, preview matches, and tail matches past 1024 chars")
  func highFrequencySearchSemantics() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()

    // Seed > 2,000 matching rows to exercise the high-frequency index-driven FTS branch.
    var newestIDs: [ItemID] = []
    for i in 1...2_100 {
      let id = try #require(try store.copyText("commonalpha item \(i)", clock: clock).itemID)
      newestIDs.append(id)
    }
    // Add one item whose match is past the 1,024-char foldedPreview prefix.
    let longPrefix = String(repeating: "z", count: 1_500)
    let tailID = try #require(try store.copyText("\(longPrefix) commonalpha tail", clock: clock).itemID)
    // Add one pinned item matching past the preview and one pinned item matching in preview.
    let pinPreviewID = try #require(try store.copyText("pinned commonalpha head", clock: clock).itemID)
    try store.pin(pinPreviewID)
    let pinTailID = try #require(try store.copyText("\(longPrefix) commonalpha pin", clock: clock).itemID)
    try store.pin(pinTailID)

    let page1 = try store.search("commonalpha", in: .text, limit: 10)
    #expect(page1.pins.map(\.id) == [pinPreviewID, pinTailID])
    #expect(page1.unpinned.items.count == 10)
    #expect(page1.unpinned.items.first?.id == tailID)
    #expect(page1.unpinned.items.dropFirst().map(\.id) == Array(newestIDs.suffix(9).reversed()))
    #expect(page1.unpinned.next != nil)

    let page2 = try store.search("commonalpha", in: .text, after: page1.unpinned.next, limit: 10)
    #expect(page2.pins.isEmpty)
    #expect(page2.unpinned.items.map(\.id) == Array(newestIDs.dropLast(9).suffix(10).reversed()))

    // Images panel with 0 image matches returns empty cleanly.
    let imgPage = try store.search("commonalpha", in: .images, limit: 10)
    #expect(imgPage.pins.isEmpty)
    #expect(imgPage.unpinned.items.isEmpty)
  }

  @Test("releaseIdleMemory shrinks SQLite page cache without disturbing reads")
  func releaseIdleMemoryKeepsStoreReadable() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let id = try #require(try store.copyText("synthetic idle memory check", clock: Clock()).itemID)
    store.releaseIdleMemory()
    let summary = try store.summary(id)
    #expect(summary.id == id)
  }
}
