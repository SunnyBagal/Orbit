import ClipCore
import Foundation
import Testing

/// The words are those of "Special Characters" in the RTF specification 1.9.1, pages 142 to 144.
/// macOS's own reader (`textutil`) gives the same characters, but for these: it leaves out \qmspace,
/// \zwbo, \zwnbo, \ltrmark, \rtlmark and \column, and writes \_ as U+2011 and \~ as U+00A0. A plain
/// hyphen and a plain space can be searched for, and \~ has been a plain space here all along.
@Suite("Characters that RTF writes as a word")
struct RTFCharacterWordTests {
  private func read(_ body: String) -> String { TextExtraction.rtf(Data(("{\\rtf1\\ansi\\pard " + body + "}").utf8)) }

  @Test("Quotation marks, dashes and the bullet are read", arguments: [
    (#"don\rquote t"#, "don’t"), (#"\lquote a\rquote  b"#, "‘a’ b"), (#"{\ldblquote}a{\rdblquote}"#, "“a”"),
    (#"a\emdash b\endash c"#, "a—b–c"), (#"\bullet\tab a"#, "•\ta"),
  ])
  func signs(body: String, text: String) { #expect(read(body) == text) }

  @Test("Wide and narrow spaces keep words apart", arguments: [
    (#"a\emspace b"#, "a\u{2003}b"), (#"a\enspace b"#, "a\u{2002}b"), (#"a\qmspace b"#, "a\u{2005}b"),
    (#"a{\emspace  }b"#, "a\u{2003} b"),
  ])
  func spaces(body: String, text: String) { #expect(read(body) == text) }

  @Test("Joiners and direction marks are read", arguments: [
    (#"a\zwj b"#, "a\u{200D}b"), (#"a\zwnj b"#, "a\u{200C}b"), (#"a\zwbo b"#, "a\u{200B}b"),
    (#"a\zwnbo b"#, "a\u{2060}b"), (#"a\ltrmark b"#, "a\u{200E}b"), (#"a\rtlmark b"#, "a\u{200F}b"),
  ])
  func marks(body: String, text: String) { #expect(read(body) == text) }

  @Test("As the stand-in of a \\u code, such a word isn't read as well")
  func standIns() {
    #expect(read(#"don\u8217\rquote t"#) == "don’t")
    #expect(read(#"a\uc2\u8212\endash\endash b"#) == "a—b")
    #expect(read(#"a\u8209\_b"#) == "a‑b")
  }

  @Test("In a font table or another hidden group, such a word stays hidden")
  func hidden() {
    #expect(read(#"{\fonttbl{\f0 A\emdash B;}}{\*\note a\rquote b}x"#) == "x")
  }

  @Test("A hyphen that doesn't break is a hyphen; one that only allows a break isn't there")
  func hyphens() {
    #expect(read(#"well\_known co\-operate"#) == "well-known cooperate")
  }

  @Test("A backslash at the end of a line is a line break, as in TextEdit's files", arguments: ["\n", "\r", "\r\n"])
  func escapedLineEnd(end: String) {
    #expect(read("a\\" + end + "b\\" + end + "\\" + end + "c" + end + "d") == "a\nb\n\ncd")
  }

  @Test("A column break keeps words apart")
  func columns() { #expect(read(#"a\column b"#) == "a\nb") }

  @Test("A limited reading is still a prefix of the full one")
  func limits() {
    let data = Data(("{\\rtf1 " + String(repeating: "don\\rquote t \\emdash\\_\\\n", count: 100) + "}").utf8)
    let full = TextExtraction.rtf(data)
    for limit in 0..<60 {
      let part = TextExtraction.rtf(data, limit: limit)
      #expect(full.hasPrefix(part) && part.utf8.count > limit && part.utf8.count < limit + 4)
    }
  }

  @Test("Search, preview, saved text and a plain paste have them")
  func everywhere() throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copy([(T.rtf, .text(#"{\rtf1\ansi lighthouse don\rquote t}"#))], clock: clock).0.itemID)
    #expect(try store.search("don’t", in: .text).unpinned.items.map(\.id) == [id])
    #expect(TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "x") == "lighthouse don’t")
    #expect(try store.exportableTexts(for: [id])[id] == "lighthouse don’t")
    #expect(try store.writePlan(for: id, mode: .plainText).items[0][T.plainText] == .data(Data("lighthouse don’t".utf8)))
  }
}
