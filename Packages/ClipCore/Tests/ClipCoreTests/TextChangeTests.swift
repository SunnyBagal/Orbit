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

@Suite("Copy a text changed: tracking codes in a link")
struct TextChangeLinkTests {
  @Test("Known tracking names go, everything else stays as it was written", arguments: [
    ("https://example.com/a?utm_source=mail&utm_medium=x", "https://example.com/a"),
    ("https://example.com/a?id=7&utm_source=mail&page=2", "https://example.com/a?id=7&page=2"),
    ("https://example.com/a?utm_source=a&tag=x&utm_source=b&tag=y", "https://example.com/a?tag=x&tag=y"),
    ("https://example.com/a?fbclid=1#part", "https://example.com/a#part"),
    ("https://example.com/a?UTM_Source=mail&gclid", "https://example.com/a"),
    ("https://example.com/ü?q=a%20b+c&&x=&gclid=1", "https://example.com/ü?q=a%20b+c&&x="),
    ("HTTP://Example.com?msclkid=1", "HTTP://Example.com"),
    ("  https://example.com/?utm_id=1\n", "  https://example.com/\n"),
  ])
  func cleaned(_ link: String, _ wanted: String) {
    #expect(TextChange.isWebLink(link))
    #expect(TextChange.link.apply(to: link) == wanted)
  }

  @Test("Names that only look alike, and the part after #, are left alone", arguments: [
    "https://example.com/watch?v=1&t=20s&ref=home&source=list",
    "https://example.com/?my_utm_source=1&utm=2",
    "https://example.com/?next=utm_source",
    "https://example.com/#utm_source=1?gclid=2",
    "https://example.com/utm_source=1",
    "https://example.com/?",
  ])
  func untouched(_ link: String) {
    #expect(TextChange.link.apply(to: link) == link)
  }

  @Test("A text that isn't one web link stays the same", arguments: [
    "", " ", "plain words", "example.com/?utm_source=1", "https://", "https:///?utm_source=1", "https://?utm_source=1",
    "see https://example.com/?utm_source=1", "https://example.com/?utm_source=1 now",
    "https://example.com/?utm_source=1\nhttps://example.com/?gclid=2",
    "mailto:a@example.com?utm_source=1", "ftp://example.com/?utm_source=1",
  ])
  func notALink(_ text: String) {
    #expect(!TextChange.isWebLink(text))
    #expect(TextChange.link.apply(to: text) == text)
  }
}
