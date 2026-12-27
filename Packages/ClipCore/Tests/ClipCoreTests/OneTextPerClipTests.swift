import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Search, preview, saved text and a plain paste give the text of every copied item.
@Suite("A copy of several items has one text, everywhere")
struct OneTextPerClipTests {
  private static let rtf = Provider.text(#"{\rtf1\ansi lighthouse}"#), html = Provider.text("<b>lighthouse</b>")
  private static let blank = Provider.text(" \n"), harbour = Provider.text("harbour")

  private func save(_ items: [[(String, Provider)]], in store: ClipStore) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: 1, items: items.map { RecordingItem($0) })
    return try #require(try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_000))).itemID)
  }

  private func pasted(_ plan: WritePlan) -> [String] {
    plan.items.compactMap { item in
      guard case .data(let data)? = item[T.plainText] else { return nil }
      return String(decoding: data, as: UTF8.self)
    }
  }

  private func check(_ items: [[(String, Provider)]], is texts: [String], words: [String]? = nil) throws {
    let store = try freshStore()
    let id = try save(items, in: store), whole = texts.joined(separator: "\n")
    for word in words ?? texts {
      #expect(try store.search(word, in: .text).unpinned.items.map(\.id) == [id], "search for \(word)")
    }
    #expect(TextExtraction.previewText(from: try store.previewSource(id).textRepresentations, fallbackTitle: "title") == whole)
    #expect(TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "title") == whole)
    #expect(try store.exportableText(for: id) == whole)
    #expect(try store.exportableTexts(for: [id])[id] == whole)
    let plan = try store.writePlan(for: id, mode: .plainText)
    #expect(pasted(plan) == texts)
    #expect(plan.items.allSatisfy { $0[T.rtf] == nil && $0[T.html] == nil })
  }

  @Test("Blank plain text beside rich text, then plain text", arguments: [T.rtf, T.html])
  func blankThenPlain(type: String) throws {
    try check([[(T.plainText, Self.blank), (type, type == T.rtf ? Self.rtf : Self.html)], [(T.plainText, Self.harbour)]],
              is: ["lighthouse", "harbour"])
  }

  @Test("Plain text, then only rich text")
  func plainThenRich() throws {
    try check([[(T.plainText, Self.harbour)], [(T.rtf, Self.rtf)]], is: ["harbour", "lighthouse"])
  }

  @Test("RTF, then HTML")
  func richThenRich() throws {
    try check([[(T.rtf, Self.rtf)], [(T.html, .text("<i>harbour</i>"))]], is: ["lighthouse", "harbour"])
  }

  @Test("Two plain texts")
  func plainThenPlain() throws {
    try check([[(T.plainText, .text("lighthouse"))], [(T.plainText, Self.harbour)]], is: ["lighthouse", "harbour"])
  }

  @Test("An item's own plain text goes before its rich text")
  func plainBesideRich() throws {
    try check([[(T.plainText, Self.harbour), (T.rtf, Self.rtf)], [(T.plainText, .text("keeper"))]], is: ["harbour", "keeper"])
  }

  @Test("Rich text too long to be stored in the database")
  func longRichText() throws {
    let long = String(repeating: "lighthouse ", count: 5_000) + "keeper"  // 55,006 bytes: under a preview's limit
    try check([[(T.plainText, Self.blank), (T.rtf, .text("{\\rtf1\\ansi \(long)}"))], [(T.plainText, Self.harbour)]],
              is: [long, "harbour"], words: ["lighthouse", "keeper", "harbour"])
  }

  @Test("A preview is cut at its limit over all items")
  func previewLimit() {
    let formats = [
      Representation(type: T.html, data: Data("<b>ééé</b>".utf8), pasteboardItem: 0),
      Representation(type: T.plainText, data: Data("ééé".utf8), pasteboardItem: 1),
    ]
    #expect(TextExtraction.previewText(from: formats, fallbackTitle: "title", limit: 10) == "ééé\né\n…")
    #expect(TextExtraction.previewText(from: formats, fallbackTitle: "title", limit: 13) == "ééé\nééé")
    #expect(TextExtraction.previewText(from: formats, fallbackTitle: "title", limit: 6) == "ééé\n…")
  }

  @Test("A file's link is pasted beside the text of the item after it")
  func fileThenRich() throws {
    let store = try freshStore(), link = Synthetic.fileURL("/synthetic/harbour.txt")
    let id = try save([[(T.fileURL, .bytes(link))], [(T.html, Self.html)]], in: store)
    #expect(try store.exportableText(for: id) == "lighthouse")
    let plan = try store.writePlan(for: id, mode: .plainText)
    #expect(pasted(plan) == ["lighthouse"])
    #expect(plan.items.compactMap { $0[T.fileURL] } == [.data(link)])
  }

  /// SPEC: a clip with neither plain nor readable rich text is pasted as it is.
  @Test("A picture whose HTML holds no text is pasted as a picture")
  func pictureWithoutText() throws {
    let store = try freshStore(), png = Synthetic.image(width: 8, height: 8, format: .png, seed: 1)
    let id = try save([[(T.png, .bytes(png)), (T.html, .text("<img src=\"x.png\">"))]], in: store)
    #expect(try store.writePlan(for: id, mode: .plainText).items.contains { $0[T.png] != nil })
  }
}
