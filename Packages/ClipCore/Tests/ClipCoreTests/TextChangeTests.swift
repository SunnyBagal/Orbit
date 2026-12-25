import ClipCore
import Foundation
import Testing

/// "Copy Changed" in the Library. Made-up texts only.
@Suite("Copy a text changed: letters")
struct TextChangeLetterTests {
  private let english = Locale(identifier: "en_US"), turkish = Locale(identifier: "tr_TR")

  @Test("Capitals: German ß becomes SS, accents and emoji stay whole")
  func capitals() {
    #expect(TextChange.capitals.apply(to: "Straße, café 👩‍👩‍👧 e\u{301}", locale: english) == "STRASSE, CAFÉ 👩‍👩‍👧 E\u{301}")
  }

  @Test("Small letters, with the Greek sigma at the end of a word")
  func small() {
    #expect(TextChange.small.apply(to: "ÉCOLE Nr. 5 👍🏽", locale: english) == "école nr. 5 👍🏽")
    #expect(TextChange.small.apply(to: "ΟΔΟΣ", locale: english) == "οδο\u{3C2}")
  }

  @Test("Turkish i keeps or loses its dot by the language of the Mac")
  func turkishI() {
    #expect(TextChange.capitals.apply(to: "izmir ılık", locale: turkish) == "İZMİR ILIK")
    #expect(TextChange.small.apply(to: "IŞIK İZ", locale: turkish) == "ışık iz")
    #expect(TextChange.title.apply(to: "izmir IŞIK", locale: turkish) == "İzmir Işık")
    #expect(TextChange.capitals.apply(to: "izmir", locale: english) == "IZMIR")
  }

  @Test("Title letters: one capital a word, none inside it", arguments: [
    ("the quick BROWN fox", "The Quick Brown Fox"),
    ("don't, don’t", "Don't, Don’t"),
    ("'hello' “world”", "'Hello' “World”"),
    ("the 3rd well-known straße", "The 3rd Well-Known Straße"),
    ("école e\u{301}tude", "École E\u{301}tude"),
  ])
  func title(_ text: String, _ wanted: String) {
    #expect(TextChange.title.apply(to: text, locale: english) == wanted)
  }

  @Test("Windows line ends and an empty text come through", arguments: [TextChange.capitals, .small, .title])
  func lineEnds(_ change: TextChange) {
    let changed = change.apply(to: "one\r\ntwo\r\n", locale: english)
    #expect(Array(changed.lowercased().utf8) == Array("one\r\ntwo\r\n".utf8))
    #expect(change.apply(to: "", locale: english) == "")
  }
}

@Suite("Copy a text changed: extra spaces")
struct TextChangeSpaceTests {
  @Test("Runs of spaces and empty lines get shorter, single ones stay", arguments: [
    ("one  two   three", "one two three"),
    ("  indented line \nnext", "indented line\nnext"),
    ("one\n\n\n\ntwo\n \t \nthree", "one\n\ntwo\n\nthree"),
    ("\n\n  one\ntwo\n\n", "one\ntwo"),
    ("one\r\n\r\n\r\ntwo  three\r\nfour", "one\r\n\r\ntwo three\r\nfour"),
    ("10\u{A0}km  \u{A0}away", "10\u{A0}km away"),
    ("name\tage\nAda  \t36", "name\tage\nAda\t36"),
    ("👩‍👩‍👧  e\u{301}", "👩‍👩‍👧 e\u{301}"),
    ("nothing to do", "nothing to do"),
  ])
  func spaces(_ text: String, _ wanted: String) {
    // By bytes: Swift counts é and e + accent as equal.
    #expect(Array(TextChange.spaces.apply(to: text).utf8) == Array(wanted.utf8))
  }

  @Test("A text of nothing but spaces and line ends becomes empty", arguments: ["", "  ", "\r\n \t\r\n", "\u{A0}\n"])
  func empty(_ text: String) {
    #expect(TextChange.spaces.apply(to: text).isEmpty)
  }
}
