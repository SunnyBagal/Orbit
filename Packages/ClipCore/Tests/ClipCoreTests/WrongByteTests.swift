import ClipCore
import Foundation
import Testing

/// 0xFF never occurs in UTF-8.
@Suite("One wrong byte in a clip's plain text")
struct WrongByteTests {
  private let bytes = Data("tok_12345678 lighthouse ".utf8) + [0xFF] + Data(" keeper".utf8)

  @Test("Title, search, preview and saved text show the same text")
  func sameTextEverywhere() throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copy([(T.plainText, .bytes(bytes))], clock: clock).0.itemID)
    let shown = "tok_12345678 lighthouse \u{FFFD} keeper"
    #expect(try store.summary(id).title == shown)
    for query in ["lighthouse", "keeper", "ke"] {
      #expect(try store.search(query, in: .text).unpinned.items.map(\.id) == [id], "\(query)")
    }
    #expect(TextExtraction.previewText(from: try store.representations(id), fallbackTitle: "") == shown)
    #expect(try store.exportableTexts(for: [id])[id] == shown)
  }

  @Test("An ignore rule sees the text")
  func ruleSkips() throws {
    var settings = Settings()
    settings.regexRules = [#"tok_\d{8}"#]
    let store = try freshStore(settings), clock = Clock()
    #expect(try store.copy([(T.plainText, .bytes(bytes))], clock: clock).0 == .skipped(.regexMatch))
    settings.regexRules = ["^tok_"]
    let start = try freshStore(settings)
    #expect(try start.copy([(T.plainText, .bytes([0xEF, 0xBB, 0xBF] + bytes))], clock: clock).0 == .skipped(.regexMatch))
  }

  /// macOS's strict reading drops a mark at the start of a text, a lossy one keeps it in front of `^`.
  @Test("A rule still skips every text it skipped before")
  func ruleSkipsAsBefore() throws {
    var settings = Settings()
    settings.regexRules = ["^secret"]
    let store = try freshStore(settings), clock = Clock()
    for text in ["secret", "\u{FEFF}secret", "secret \u{FFFD}"] {
      #expect(try store.copy([(T.plainText, .text(text))], clock: clock).0 == .skipped(.regexMatch))
    }
    #expect(try store.copyText("no secret", clock: clock).itemID != nil)
  }
}
