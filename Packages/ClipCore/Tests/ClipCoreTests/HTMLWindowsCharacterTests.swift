import ClipCore
import Foundation
import Testing

/// Browsers read &#128; to &#159; as Windows-1252 (HTML standard, "numeric character reference end
/// state"). macOS's own reader gives the same characters for every number below.
@Suite("HTML numbers that mean Windows characters")
struct HTMLWindowsCharacterTests {
  private func read(_ html: String) -> String { TextExtraction.html(Data(html.utf8)) }

  @Test("The numbers from 128 to 159 are read as browsers do")
  func all() {
    let html = (128...159).map { "&#\($0);" }.joined()
    #expect(read(html) == "€\u{81}‚ƒ„…†‡ˆ‰Š‹Œ\u{8D}Ž\u{8F}\u{90}‘’“”•–—˜™š›œ\u{9D}žŸ")
    #expect(read("don&#146;t don&#x92;t don&#X0092;t") == "don’t don’t don’t")
  }

  @Test("The numbers beside them stay as they are")
  func neighbours() { #expect(read("&#126;&#127;&#160;&#161;&#8217;") == "~\u{7F}\u{A0}¡’") }
}
