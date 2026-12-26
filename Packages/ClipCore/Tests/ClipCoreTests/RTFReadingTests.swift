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
}
