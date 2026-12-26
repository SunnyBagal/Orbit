import ClipCore
import Foundation
import Testing

@Suite("Words that got lost or garbled when reading HTML")
struct HTMLReadingTests {
  private func read(_ html: String) -> String { TextExtraction.html(Data(html.utf8)) }

  @Test("A letter of several bytes is never cut by a limit")
  func limitKeepsLetters() {
    let html = String(repeating: "日本😀", count: 100)
    for limit in 0..<24 {
      let part = TextExtraction.html(Data(html.utf8), limit: limit)
      #expect(html.hasPrefix(part) && part.utf8.count > limit)
    }
  }
}
