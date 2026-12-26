import ClipCore
import Foundation
import Testing

@Suite("A clip whose plain text is only spaces, beside RTF or HTML")
struct BlankPlainTextTests {
  @Test("Search, preview, saved text and a plain paste use the rich text", arguments: [
    (T.rtf, #"{\rtf1\ansi lighthouse keeper}"#), (T.html, "<b>lighthouse keeper</b>"),
  ])
  func richTextIsUsed(type: String, rich: String) throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copy([(T.plainText, .text(" \n\u{A0}")), (type, .text(rich))], clock: clock).0.itemID)
    #expect(try store.search("lighthouse", in: .text).unpinned.items.map(\.id) == [id])
    #expect(TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "x") == "lighthouse keeper")
    #expect(try store.exportableTexts(for: [id])[id] == "lighthouse keeper")
    #expect(try store.summary(id).title == "Rich text")
    let paste = try store.writePlan(for: id, mode: .plainText).items[0][T.plainText]
    #expect(paste == .data(Data("lighthouse keeper".utf8)))
  }

  @Test("Rich text that is blank too leaves the plain text as it is")
  func bothBlank() throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copy([(T.plainText, .text("  ")), (T.html, .text("<b> </b>"))], clock: clock).0.itemID)
    #expect(TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "x") == "  ")
    #expect(try store.exportableTexts(for: [id])[id] == "  ")
    #expect(try store.writePlan(for: id, mode: .plainText).items[0][T.plainText] == .data(Data("  ".utf8)))
  }

  @Test("RTF that is blank too gives way to the HTML, everywhere")
  func blankRTF() throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copy([
      (T.plainText, .text(" ")), (T.rtf, .text(#"{\rtf1\ansi  }"#)), (T.html, .text("<b>lighthouse</b>")),
    ], clock: clock).0.itemID)
    #expect(TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "x") == "lighthouse")
    #expect(try store.exportableTexts(for: [id])[id] == "lighthouse")
    #expect(try store.search("lighthouse", in: .text).unpinned.items.map(\.id) == [id])
    #expect(try store.writePlan(for: id, mode: .plainText).items[0][T.plainText] == .data(Data("lighthouse".utf8)))
  }
}
