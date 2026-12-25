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
