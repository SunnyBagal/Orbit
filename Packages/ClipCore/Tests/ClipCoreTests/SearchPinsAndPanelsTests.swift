import ClipCore
import ClipCoreTestSupport
import Foundation
import ImageIO
import Testing

@Suite("Search, pins, panels and thumbnails")
struct SearchPinsAndPanelsTests {
  let clock = Clock()

  @Test("F034 3+ character search is case- and diacritic-insensitive substring")
  func ftsFolding() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("Crème Brûlée recipe", clock: clock).itemID)
    _ = try store.copyText("unrelated", clock: clock)
    for query in ["creme", "BRULEE", "rûl", "recipe"] {
      #expect(try store.search(query, in: .text).unpinned.items.map(\.id) == [id], "\(query)")
    }
  }

  @Test("F034 only the first ~64 KB of text is searchable")
  func ftsScope() throws {
    let store = try freshStore()
    _ = try store.copyText(String(repeating: "x", count: 70_000) + " deepneedle", clock: clock)
    #expect(try store.search("deepneedle", in: .text).unpinned.items.isEmpty)
  }

  @Test("F035 1–2 character queries match the folded preview and agree with FTS on folding")
  func shortQueries() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("é and more", clock: clock).itemID)
    #expect(try store.search("e", in: .text).unpinned.items.map(\.id).contains(id))
    #expect(try store.search("É", in: .text).unpinned.items.map(\.id).contains(id))
  }

  @Test("F036 results newest first; matching pins in their own section; file names and image metadata searchable; app names not")
  func searchOrderingAndScope() throws {
    let store = try freshStore()
    let older = try #require(try store.copyText("report alpha", clock: clock).itemID)
    let pinned = try #require(try store.copyText("report pinned", clock: clock).itemID)
    try store.pin(pinned)
    let newer = try #require(try store.copyText("report beta", clock: clock).itemID)
    let result = try store.search("report", in: .text)
    #expect(result.pins.map(\.id) == [pinned])
    #expect(result.unpinned.items.map(\.id) == [newer, older])

    let file = try #require(try store.copy([(T.fileURL, .bytes(Synthetic.fileURL("/tmp/quarterly-plan.key")))], clock: clock).0.itemID)
    #expect(try store.search("quarterly", in: .text).unpinned.items.map(\.id) == [file])

    let image = try #require(try store.copy([(T.png, .bytes(Synthetic.image(width: 1920, height: 1080, format: .png, seed: 1)))], clock: clock).0.itemID)
    #expect(try store.search("1920", in: .images).unpinned.items.map(\.id) == [image])
    #expect(try store.summary(image).title.contains("1920×1080"))

    _ = try store.copyText("zzz", clock: clock, app: "com.example.appnamezz")
    #expect(try store.search("appnamezz", in: .text).unpinned.items.isEmpty)
  }

  @Test("F037 paging: keyset pages cover everything exactly once, newest first")
  func paging() throws {
    let store = try freshStore()
    for i in 0..<230 { _ = try store.copyText("row \(i)", clock: clock) }
    let first = try store.page(.text, limit: 50)
    #expect(first.items.count == 50)
    #expect(first.items.first?.title.contains("row 229") == true)
    let all = try store.allItems(.text)
    #expect(all.count == 230)
    #expect(Set(all.map(\.id)).count == 230)
    #expect(zip(all, all.dropFirst()).allSatisfy { $0.lastCopiedAt >= $1.lastCopiedAt })
  }

  @Test("F037 100,000 rows: first page and a search stay fast", .timeLimit(.minutes(5)))
  func pagingAtScale() throws {
    let store = try freshStore()
    for i in 0..<100_000 { _ = try store.copyText("bulk row \(i) synthetic", clock: clock) }
    var start = Date()
    _ = try store.page(.text, limit: 50)
    #expect(Date().timeIntervalSince(start) < 0.05)
    start = Date()
    _ = try store.search("row 99", in: .text, limit: 50)
    #expect(Date().timeIntervalSince(start) < 0.05)
  }

  @Test("F038 pin, unpin and reorder; pins listed separately per panel")
  func pins() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("a", clock: clock).itemID)
    let b = try #require(try store.copyText("b", clock: clock).itemID)
    try store.pin(a)
    try store.pin(b)
    #expect(try store.pins(.text).map(\.id) == [a, b], "ordered by pin time")
    try store.movePin(b, by: -1)
    #expect(try store.pins(.text).map(\.id) == [b, a])
    try store.unpin(b)
    #expect(try store.pins(.text).map(\.id) == [a])
    #expect(try store.page(.text).items.contains { $0.id == b })
  }

  @Test("F039 quick slots: nine newest unpinned across both panels; initial selection is never a pin")
  func quickSlotsAndInitialSelection() throws {
    let store = try freshStore()
    var unpinned: [ItemID] = []
    for i in 0..<6 { unpinned.append(try #require(try store.copyText("t\(i)", clock: clock).itemID)) }
    for i in 0..<6 {
      unpinned.append(try #require(try store.copy([(T.png, .bytes(Synthetic.image(width: 8, height: 8, format: .png, seed: UInt64(i))))], clock: clock).0.itemID))
    }
    let newestPin = try #require(try store.copyText("pinned newest", clock: clock).itemID)
    try store.pin(newestPin)
    let slots = try store.quickSlots().map(\.id)
    #expect(slots == Array(unpinned.reversed().prefix(9)))
    #expect(try store.initialSelection()?.id == unpinned.last)
  }

  @Test("F040 routing: any image type → images panel; everything else → text panel")
  func routing() throws {
    let store = try freshStore()
    let image = try #require(try store.copy([(T.plainText, .text("caption")), (T.png, .bytes(Synthetic.image(width: 8, height: 8, format: .png, seed: 1)))], clock: clock).0.itemID)
    let file = try #require(try store.copy([(T.fileURL, .bytes(Synthetic.fileURL("/tmp/x")))], clock: clock).0.itemID)
    let unknown = try #require(try store.copy([("com.example.private", .bytes(Data(count: 10)))], clock: clock).0.itemID)
    #expect(try store.summary(image).panel == .images)
    #expect(try store.summary(file).panel == .text)
    #expect(try store.summary(unknown).panel == .text)
  }

  @Test("F041 thumbnail: made once in the background, longest side 256 px, saved on disk")
  func thumbnails() async throws {
    let store = try freshStore()
    let id = try #require(try store.copy([(T.png, .bytes(Synthetic.image(width: 5120, height: 2880, format: .png, seed: 1)))], clock: clock).0.itemID)
    try await store.drainBackgroundWork()
    let url = try #require(try store.thumbnailURL(id))
    let info = try #require(Synthetic.imageInfo(try Data(contentsOf: url)))
    #expect(max(info.width, info.height) == 256)
    #expect(url.path.hasPrefix(store.directory.path))
  }

  @Test("F041 GIF thumbnail comes from frame 0")
  func gifThumbnail() async throws {
    let store = try freshStore()
    let id = try #require(try store.copy([(T.gif, .bytes(Synthetic.image(width: 300, height: 300, format: .gif, seed: 1, frames: 3)))], clock: clock).0.itemID)
    try await store.drainBackgroundWork()
    let url = try #require(try store.thumbnailURL(id))
    #expect(Synthetic.imageInfo(try Data(contentsOf: url))?.frames == 1)
  }
}
