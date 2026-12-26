import ClipCore
import Foundation
import Testing

/// \v hides text until \v0, \plain or the end of its group (RTF 1.9.1, "Font (Character) Formatting Properties").
@Suite("Hidden text in RTF stays hidden")
struct RTFHiddenTextTests {
  private func read(_ body: String) -> String { TextExtraction.rtf(Data(("{\\rtf1\\ansi\\pard " + body + "}").utf8)) }

  @Test("Nothing hidden comes out: letters, words for characters, codes, line breaks", arguments: [
    (#"a{\v secret}b"#, "ab"), (#"a\v secret\v0 b"#, "ab"), (#"a\v1 secret\plain b"#, "ab"),
    (#"a{\v \bullet\emdash\tab\par\~\_\'e9\u8212?\{}b"#, "ab"), (#"a{\v x{\b y}\v0 c}b"#, "acb"),
    (#"a{\v x{\v0 c}y}b"#, "acb"), (#"a{\b\v0 c}b"#, "acb"), (#"a{\v\u-10179?}\u-8704?b"#, "ab"),
    (#"{\*\note\v0 x}a"#, "a"), ("a{\\v x\\\ny}b", "ab"),
  ])
  func hidden(body: String, text: String) { #expect(read(body) == text) }

  @Test("A hidden cell keeps its place in the row")
  func hiddenCell() { #expect(read(#"A\cell{\v secret\cell}C\cell\row{\v x\row}b"#) == "A\t\tC\n\nb") }

  @Test("The end of a nested row counts, but no text in its group comes out", arguments: [
    (#"A\nestcell B\nestcell{\*\nesttableprops secret\nestrow}C\cell\row"#, "A\tB\nC\n"),
    (#"A\nestcell{\*\nesttableprops{\b secret}\bullet\nestrow more}C\cell\row"#, "A\nC\n"),
    (#"A{\*\note{\*\nesttableprops x\nestrow}}B"#, "AB"),
  ])
  func rowProperties(body: String, text: String) { #expect(read(body) == text) }
}
