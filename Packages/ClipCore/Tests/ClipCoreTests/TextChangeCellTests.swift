import ClipCore
import Foundation
import Testing

@Suite("Removing extra spaces keeps the empty cells at the edges of a row")
struct TextChangeCellTests {
  @Test("Empty first and last cells stay", arguments: [
    ("a\tb\n\tB", "a\tb\n\tB"), ("A\tB\n\tD\nE\t\n", "A\tB\n\tD\nE\t"), ("\t\tC \nA\t B\t C", "\t\tC\nA\tB\tC"),
    ("A\tB\t \t\r\nC  \t \tD", "A\tB\t\t\r\nC\t\tD"), ("  A\tB  ", "A\tB"), ("A\tB\n\t\t\n\nC\tD", "A\tB\n\nC\tD"),
  ])
  func edges(text: String, cleaned: String) {
    #expect(Array(TextChange.spaces.apply(to: text).utf8) == Array(cleaned.utf8))
  }

  @Test("Without columns a tab at the edge is an indent, and goes", arguments: [
    ("list:\n\tone\n\t\ttwo\t", "list:\none\ntwo"), ("\tone", "one"),
  ])
  func indents(text: String, cleaned: String) { #expect(TextChange.spaces.apply(to: text) == cleaned) }
}
