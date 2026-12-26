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

  @Test("\\'hh is read by the document's code page", arguments: [
    (#"\ansi\ansicpg1251"#, #"\'cf\'f0"#, "Пр"),
    (#"\ansi\ansicpg1250"#, #"\'a3\'f3d\'9f"#, "Łódź"),
    (#"\ansi\ansicpg932"#, #"\'93\'8c\'8b\'9e"#, "東京"),
    (#"\ansi\ansicpg932"#, #"\'83\\\'83Z"#, "ソセ"),
    (#"\ansi\ansicpg949"#, #"\'c7\'d1"#, "한"),
    (#"\mac"#, #"\'8e"#, "é"),
    (#"\mac\ansicpg10000"#, #"\'8e"#, "é"),
    (#"\pc"#, #"\'82"#, "é"),
    (#"\pca"#, #"\'9d"#, "Ø"),
    (#"\ansi"#, #"caf\'e9 \'93hi\'94"#, "café “hi”"),
    (#"\ansi\ansicpg99999"#, #"\'e9"#, "é"),
  ])
  func documentPage(header: String, body: String, text: String) { #expect(read(body, header: header) == text) }

  @Test("The font's character set goes before the document's code page")
  func fontPage() {
    #expect(read(#"\f1 \'cf\'f0\f0 \'cf"#) == "ПрÏ")
    #expect(read(#"{\f1 \'cf\'f0}\'cf"#) == "ПрÏ")
    #expect(read(#"\f2 \'93\'8c\'8b\'9e"#) == "東京")
    #expect(read(#"\f0 \'cf\f3 \'cf"#, header: #"\ansi\ansicpg1251"#) == "ÏП")
  }

  @Test("A limited reading is still a prefix of the full one")
  func limits() {
    let body = String(repeating: #"\f1\'cf\'f0 {\uc0\u55357 \u56832 }\u8212\f2 \'93\'8c "#, count: 200)
    let data = Data(("{\\rtf1\\ansi" + Self.fonts + body + "}").utf8), full = TextExtraction.rtf(data)
    for limit in 1..<60 { #expect(full.hasPrefix(TextExtraction.rtf(data, limit: limit))) }
  }

  @Test("Half a letter of two bytes doesn't take the next control symbol with it")
  func halfLetter() {
    #expect(read(#"a\'83\~b"#, header: #"\ansi\ansicpg932"#) == "aƒ b")
    #expect(read(#"a\'83\-b"#, header: #"\ansi\ansicpg932"#) == "aƒb")
    #expect(read(#"a\'83\{b"#, header: #"\ansi\ansicpg932"#).hasSuffix("b"))
  }

  @Test("A zero byte after half a letter doesn't change how the half is read")
  func zeroByte() {
    #expect(read(#"a\'fd\'00\'fd"#, header: #"\ansi\ansicpg10008"#) == "a©\0©")
    #expect(read(#"a\'fd{b}\'fd\'00"#, header: #"\ansi\ansicpg10008"#) == "a©b©\0")
  }

  @Test("The two halves of an emoji may stand in two groups, as macOS reads them")
  func halvesInGroups() {
    #expect(read(#"a{\b\u-10179?}{\b\u-8704?}c"#) == "a😀c")
  }
}
