import ClipCore
import Foundation
import Testing

/// "👩‍👩‍👧" and "स्ते" look like one or two letters but hold three or more characters, enough for the index.
@Suite("Searching one or two joined letters")
struct SearchJoinedLettersTests {
  @Test("They are found beyond the first 1,024 characters", arguments: ["👩‍👩‍👧", "स्ते", "க்ஷ"])
  func foundFarIn(letters: String) throws {
    let store = try freshStore(), clock = Clock()
    let id = try #require(try store.copyText(String(repeating: "lorem ", count: 1_000) + letters, clock: clock).itemID)
    _ = try store.copyText("something else", clock: clock)
    #expect(try store.search(letters, in: .text).unpinned.items.map(\.id) == [id])
    #expect(try store.libraryPage(filter: LibraryFilter(query: letters)).items.map(\.id) == [id])
  }
}
