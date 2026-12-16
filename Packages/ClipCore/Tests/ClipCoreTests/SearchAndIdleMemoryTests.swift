@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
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

  @Test("Cross-panel FTS skew keeps rare text search on FTS path when image panel has >2,000 matches")
  func crossPanelFTSSkewUsesFTSPathForText() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }

    // Seed 2,100 matching image rows, 2,500 non-matching text rows, and 3 matching text rows.
    let expectedTextIDs = [ItemID("text-match-3"), ItemID("text-match-2"), ItemID("text-match-1")]
    try store.db.write { db in
      for i in 1...2_100 {
        let id = "img-match-\(i)"
        let title = "crosspaneltoken image \(i)"
        let ts = 1_700_000_000.0 + Double(i)
        try db.execute(
          sql: """
            INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies)
            VALUES (?, 'images', ?, ?, ?, 1)
            """,
          arguments: [id, title, ts, ts]
        )
        try SearchIndex.write(db, itemID: id, text: title)
      }
      for i in 1...2_500 {
        let id = "text-filler-\(i)"
        let title = "unrelated filler row \(i)"
        let ts = 1_700_010_000.0 + Double(i)
        try db.execute(
          sql: """
            INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies)
            VALUES (?, 'text', ?, ?, ?, 1)
            """,
          arguments: [id, title, ts, ts]
        )
        try SearchIndex.write(db, itemID: id, text: title)
      }
      for (offset, id) in [ItemID("text-match-1"), ItemID("text-match-2"), ItemID("text-match-3")].enumerated() {
        let title = "rare crosspaneltoken text \(offset + 1)"
        let ts = 1_700_020_000.0 + Double(offset)
        try db.execute(
          sql: """
            INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies)
            VALUES (?, 'text', ?, ?, ?, 1)
            """,
          arguments: [id.rawValue, title, ts, ts]
        )
        try SearchIndex.write(db, itemID: id.rawValue, text: title)
      }
    }

    let textPlan = try store.db.read { db in
      try ClipStore.chooseFTSPlan(db, panel: .text, phrase: "\"crosspaneltoken\"")
    }
    let imagePlan = try store.db.read { db in
      try ClipStore.chooseFTSPlan(db, panel: .images, phrase: "\"crosspaneltoken\"")
    }
    #expect(textPlan == .fts)
    #expect(imagePlan == .itemPage)

    let textPage = try store.search("crosspaneltoken", in: .text, limit: 10)
    #expect(textPage.pins.isEmpty)
    #expect(textPage.unpinned.items.map(\.id) == expectedTextIDs)
    #expect(textPage.unpinned.next == nil)

    let imagePage = try store.search("crosspaneltoken", in: .images, limit: 10)
    #expect(imagePage.unpinned.items.count == 10)
    #expect(imagePage.unpinned.next != nil)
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
