import ClipCore
import Foundation
import Testing

/// \binN says that N bytes follow which aren't RTF, such as those of a picture (RTF 1.9.1, pages 14, 150).
/// macOS's own reader doesn't skip them: a brace in them ends its text early.
@Suite("Binary data in RTF")
struct RTFBinaryDataTests {
  private func read(_ body: String) -> String { TextExtraction.rtf(Data(("{\\rtf1\\ansi " + body + "}").utf8)) }

  @Test("Braces and backslashes in the data don't count", arguments: [
    (#"a{\pict\wmetafile8\bin6 }}{\{\}b"#, "ab"),
    (#"a{\*\shppict{\pict\bin4 }}}}}}b"#, "ab"),
    (#"a{\pict\bin3 {{{}b"#, "ab"),
    (#"a\bin3 xyzb"#, "ab"),
    (#"a{\pict\bin3\'}}b"#, "ab"),
  ])
  func skipped(body: String, text: String) { #expect(read(body) == text) }

  @Test("Any byte may stand in the data")
  func anyByte() {
    let data = Data("{\\rtf1 a{\\pict\\bin256 ".utf8) + Data(0...255) + Data("}b}".utf8)
    #expect(TextExtraction.rtf(data) == "ab")
  }

  @Test("A count of nothing skips nothing", arguments: [#"\bin xyz"#, #"\bin0 xyz"#, #"\bin-2 xyz"#])
  func nothing(body: String) { #expect(read(body) == "xyz") }

  @Test("A count past the end stops at the end", arguments: ["99", "2147483647", "9223372036854775807", "9223372036854775808", "99999999999999999999999"])
  func pastTheEnd(count: String) {
    #expect(read("a\\bin\(count) xyz") == "a")
    #expect(TextExtraction.rtf(Data("{\\rtf1 a\\bin\(count)".utf8)) == "a")
    #expect(read("a{\\pict\\bin\(count) }xyz}b") == "a")
  }

  @Test("The word and its data stand in for one character of a \\u code")
  func standIn() { #expect(read(#"a\uc2\u8212\bin3 {{{xb"#) == "a—b") }
}
