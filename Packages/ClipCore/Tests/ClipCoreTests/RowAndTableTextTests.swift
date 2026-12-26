import ClipCore
import Foundation
import Testing

@Suite("Line breaks in a row title, empty cells in a cleaned table")
struct RowAndTableTextTests {
  @Test("Every kind of line break stays on one line", arguments: ["\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}"])
  func rowTitle(lineBreak: String) {
    #expect(PanelPresentationHelpers.singleLineRowTitle("a\(lineBreak)b") == "a ⏎ b")
  }
}
