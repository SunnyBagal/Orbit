import ClipCore
import Foundation
import Testing

@Suite("Preview text extraction stops at its limit (preview cost)")
struct TextExtractionLimitTests {
  private let words = "synthetic words for a long preview body that wraps across the card "

  private var longRTF: Data {
    Data(("{\\rtf1\\ansi{\\fonttbl\\f0 Helvetica;}\\f0 "
      + String(repeating: "\\b synthetic\\b0  caf\\'e9 \\u8364? words\\par ", count: 20_000) + "}").utf8)
  }

  private var longHTML: Data {
    Data(("<html><head><style>.c{color:red}</style></head><body>"
      + String(repeating: "<div><span>\(words)&amp; caf&#233;</span></div>", count: 20_000)
      + "</body></html>").utf8)
  }

  @Test("A limited RTF extraction is a prefix of the full one, just past the limit")
  func rtfPrefix() {
    let full = TextExtraction.rtf(longRTF)
    let limited = TextExtraction.rtf(longRTF, limit: 4_096)
    #expect(full.hasPrefix(limited))
    #expect(limited.utf8.count > 4_096 && limited.utf8.count < 4_096 + 16)
    #expect(TextExtraction.rtf(longRTF, limit: nil) == full)
  }

  @Test("A limited HTML extraction is a prefix of the full one, just past the limit")
  func htmlPrefix() {
    let full = TextExtraction.html(longHTML)
    let limited = TextExtraction.html(longHTML, limit: 4_096)
    #expect(full.hasPrefix(limited))
    #expect(limited.utf8.count > 4_096 && limited.utf8.count < 4_096 + 16)
    #expect(TextExtraction.html(longHTML, limit: nil) == full)
  }

  @Test("Preview text is unchanged by stopping early")
  func previewTextUnchanged() {
    for (type, data) in [(PasteboardTypes.rtf, longRTF), (PasteboardTypes.html, longHTML)] {
      let reps = [Representation(type: type, data: data)]
      let preview = TextExtraction.previewText(from: reps, fallbackTitle: "t", limit: 8_192)
      let full = type == PasteboardTypes.rtf ? TextExtraction.rtf(data) : TextExtraction.html(data)
      let expected = String(decoding: Data(full.utf8).prefix(8_192), as: UTF8.self)
      #expect(preview.hasSuffix("\n…"))
      #expect(full.hasPrefix(String(preview.dropLast(2))))
      #expect(preview.utf8.count <= 8_192 + "\n…".utf8.count)
      #expect(expected.hasPrefix(String(preview.dropLast(2))))
    }
  }

  @Test("Short documents extract the same with or without a limit")
  func shortDocuments() {
    let rtf = Data("{\\rtf1\\ansi Hello\\par World}".utf8)
    let html = Data("<p>Hello</p><p>World</p>".utf8)
    #expect(TextExtraction.rtf(rtf, limit: 4_096) == TextExtraction.rtf(rtf))
    #expect(TextExtraction.html(html, limit: 4_096) == TextExtraction.html(html))
  }
}
