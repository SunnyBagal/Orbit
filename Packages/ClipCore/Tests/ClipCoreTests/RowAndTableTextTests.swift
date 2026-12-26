import ClipCore
import Foundation
import Testing

@Suite("Line breaks in a row title, empty cells in a cleaned table")
struct RowAndTableTextTests {
  /// Word writes Shift-Return as U+000B; web pages and scripts use U+2028 and U+2029.
  @Test("Every kind of line break stays on one line", arguments: ["\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}"])
  func rowTitle(lineBreak: String) {
    #expect(PanelPresentationHelpers.singleLineRowTitle("a\(lineBreak)b") == "a ⏎ b")
  }

  @Test("Empty cells keep their columns when extra spaces go", arguments: [
    ("name\t\tage", "name\t\tage"), ("name \t \t  age", "name\t\tage"), ("name  age", "name age"),
  ])
  func emptyCells(text: String, cleaned: String) { #expect(TextChange.spaces.apply(to: text) == cleaned) }
}
