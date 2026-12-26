import ClipCore
import Foundation
import Testing

/// What each text should say was checked against macOS's own reader (`textutil`).
@Suite("Words that got lost or garbled when reading RTF")
struct RTFReadingTests {
  private static let fonts = #"{\fonttbl{\f0\fnil\fcharset0 Helvetica;}{\f1\fnil\fcharset204 Helvetica;}{\f2\fnil\fcharset128 Hiragino Sans;}{\f3\fnil Other;}}"#

  private func read(_ body: String, header: String = #"\ansi\ansicpg1252"#) -> String {
    TextExtraction.rtf(Data(("{\\rtf1" + header + Self.fonts + "\\pard " + body + "}").utf8))
  }

  @Test("Two \\u codes in a row are both read, with and without a stand-in between them", arguments: [
    (#"a\uc1\u-10179\u-8704?b"#, "a😀b"),
    (#"a\uc1\u-10179?\u-8704?b"#, "a😀b"),
    (#"a\uc2\u-10179\u-8704??b"#, "a😀b"),
    (#"a\uc0\u55357 \u56832 b"#, "a😀b"),
    (#"a\uc1\u26481\u20140 ?b"#, "a東京b"),
  ])
  func codesInARow(body: String, text: String) { #expect(read(body) == text) }

  @Test("Half an emoji is left out and doesn't join a later half")
  func loneHalves() {
    #expect(read(#"a\u-10179?b\u-8704?c"#) == "abc")
  }

  @Test("\\uc ends with its group")
  func countEndsWithGroup() {
    #expect(read(#"a{\uc0\u8212 x}\u8212?y"#) == "a—x—y")
    #expect(read(#"{\uc0 {\uc2 x}\u8212 y}\u8212?z"#) == "x—y—z")
  }

  @Test("A brace ends the stand-in, and a control word counts as one", arguments: [
    (#"a{\u8212}xyz"#, "a—xyz"),
    (#"a\u8212{xyz}w"#, "a—xyzw"),
    (#"a\u8212\b xyz"#, "a—xyz"),
    (#"a\u8212\par xyz"#, "a—\nxyz"),
    (#"a\u8217\'92s"#, "a’s"),
    (#"a\uc2\u26481\'93\'8cs"#, "a東s"),
  ])
  func standIns(body: String, text: String) { #expect(read(body) == text) }
}
