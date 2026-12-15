import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("T75/T78 bug sweep regressions")
struct BugSweepRegressionTests {
  @Test("T75-01: Surrounding whitespace preserves short and trigram search matches")
  func searchWhitespace() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let id = try #require(try store.copyText("synthetic alphabet", clock: Clock()).itemID)
    for query in ["al", "alpha"] {
      for padded in [" \(query)", "\(query) ", "\n\(query)\t"] {
        let matches = try store.search(padded, in: .text)
        let matched = matches.unpinned.items.map(\.id) == [id]
        #expect(matched)
      }
    }
  }
}
