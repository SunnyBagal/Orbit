import ClipCore
import Foundation
import Testing

@Suite("TextExtraction HTML scaling and rich-text preview")
struct TextExtractionTests {
  @Test("HTML extraction runs in linear time on many unmatched '<' characters")
  func unmatchedOpenAnglesStayLinear() {
    let payload = "<p>Intro</p>" + String(repeating: "<", count: 50_000) + "tail"
    let start = DispatchTime.now().uptimeNanoseconds
    let extracted = TextExtraction.html(Data(payload.utf8))
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000

    #expect(extracted == "Intro\n" + String(repeating: "<", count: 50_000) + "tail")
    #expect(elapsedMs < 1_000, "Expected linear-time HTML scan (< 1 s), took \(elapsedMs) ms")
  }

  @Test("Preview extracts readable text for RTF-only and HTML-only items")
  func previewExtractsRichText() {
    let rtf = Data(#"{\rtf1\ansi {\fonttbl\f0 Helvetica;}Hello\par world}"#.utf8)
    let rtfPreview = TextExtraction.previewText(
      from: [Representation(type: PasteboardTypes.rtf, data: rtf)],
      fallbackTitle: "Rich text"
    )
    #expect(rtfPreview == "Hello\nworld")

    let html = Data("<style>.x{color:red}</style><p>Alpha &amp; Beta</p><p>Gamma</p>".utf8)
    let htmlPreview = TextExtraction.previewText(
      from: [Representation(type: PasteboardTypes.html, data: html)],
      fallbackTitle: "Rich text"
    )
    #expect(htmlPreview == "Alpha & Beta\nGamma\n")
  }

  @Test("Preview prefers plain text, truncates over limit, and falls back when empty")
  func previewPrecedenceTruncationAndFallback() {
    let both = [
      Representation(type: PasteboardTypes.rtf, data: Data(#"{\rtf1\ansi Rich}"#.utf8)),
      Representation(type: PasteboardTypes.plainText, data: Data("Plain wins".utf8)),
    ]
    #expect(TextExtraction.previewText(from: both, fallbackTitle: "Fallback") == "Plain wins")

    let longHTML = Data(("<p>" + String(repeating: "é", count: 40) + "</p>").utf8)
    let truncated = TextExtraction.previewText(
      from: [Representation(type: PasteboardTypes.html, data: longHTML)],
      fallbackTitle: "Rich text",
      limit: 10
    )
    #expect(truncated == "ééééé\n…")

    let emptyHTML = Data("<script>ignored()</script>   ".utf8)
    #expect(
      TextExtraction.previewText(
        from: [Representation(type: PasteboardTypes.html, data: emptyHTML)],
        fallbackTitle: "Rich text"
      ) == "Rich text"
    )
  }
}
