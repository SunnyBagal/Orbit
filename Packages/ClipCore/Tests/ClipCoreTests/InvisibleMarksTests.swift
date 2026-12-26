import ClipCore
import Foundation
import Testing

@Suite("A text of nothing but invisible marks counts as empty")
struct InvisibleMarksTests {
  @Test("The HTML beside it is used, everywhere", arguments: [
    #"\rtlmark"#, #"\zwj"#, #"\ltrmark\zwbo\zwnbo\zwnj \emspace"#, #"\u8294?\u173?\u-257?"#, #"{\v secret\bullet}"#,
  ])
  func fallsThrough(body: String) throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copy([
      (T.rtf, .text("{\\rtf1\\ansi " + body + "}")), (T.html, .text("<b>lighthouse</b>")),
    ], clock: clock).0.itemID)
    #expect(TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "x") == "lighthouse")
    #expect(try store.exportableTexts(for: [id])[id] == "lighthouse")
    #expect(try store.search("lighthouse", in: .text).unpinned.items.map(\.id) == [id])
    #expect(try store.writePlan(for: id, mode: .plainText).items[0][T.plainText] == .data(Data("lighthouse".utf8)))
  }

  @Test("HTML of only marks gives the title")
  func html() {
    let clip = [Representation(type: PasteboardTypes.html, data: Data("<b>&zwj;&#8203;</b>".utf8))]
    #expect(TextExtraction.previewText(from: clip, fallbackTitle: "title") == "title")
  }

  @Test("Marks in and beside real words stay")
  func inWords() {
    let clip = [Representation(type: PasteboardTypes.rtf, data: Data(#"{\rtf1\ansi \rtlmark a\zwnj b}"#.utf8)),
                Representation(type: PasteboardTypes.html, data: Data("other".utf8))]
    #expect(Array(TextExtraction.previewText(from: clip, fallbackTitle: "x").utf8) == Array("\u{200F}a\u{200C}b".utf8))
  }
}
