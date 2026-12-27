@testable import ClipCore
import Foundation
import Testing

/// Each check compares two times of the same run, so it doesn't depend on how fast the Mac is.
@Suite("The text of a copy of many items", .serialized)
struct ManyItemsTextTests {
  private func shortest(_ work: () -> Void) -> Duration {
    (0..<3).map { _ in ContinuousClock().measure(work) }.min() ?? .zero
  }

  /// Read item by item, ten times the items take about ten times as long; searched anew for each, a hundred times.
  @Test("The time grows with the number of items, not with its square")
  func manyItems() {
    func formats(_ count: Int) -> [(item: Int, type: String, data: Data)] {
      (0..<count).flatMap { [($0, T.fileURL, Data("file:///synthetic/\($0)".utf8)), ($0, T.plainText, Data("name \($0)".utf8))] }
    }
    let few = formats(800), many = formats(8_000)
    var texts = 0
    let short = shortest { texts = TextExtraction.texts(of: few) { $0 }.count }
    #expect(texts == 800)
    let long = shortest { texts = TextExtraction.texts(of: many) { $0 }.count }
    #expect(texts == 8_000)
    #expect(long < short * 35, "800 items: \(short), 8,000 items: \(long)")
  }

  @Test("Search reads no rich text after its limit")
  func searchLimit() {
    let rtf = Data(("{\\rtf1\\ansi " + String(repeating: "synthetic words ", count: 4_000) + "}").utf8)
    let first = (item: 0, type: T.plainText, data: Data(String(repeating: "a", count: SearchIndex.textLimit).utf8))
    let rich = (1...40).map { (item: $0, type: T.rtf, data: rtf) }
    let one = shortest { _ = TextExtraction.rtf(rtf) }
    var text = ""
    let all = shortest { text = SearchIndex.text(panel: .text, title: "", representations: [first] + rich) }
    #expect(text.count == SearchIndex.textLimit)
    #expect(all < one * 20, "one RTF: \(one), a text at the limit and 40 RTFs: \(all)")
  }

  /// By characters, as the limit is: a letter can take several bytes.
  @Test("Search still reads on until its limit is full")
  func searchFillsLimit() {
    let first = (item: 0, type: T.plainText, data: Data(String(repeating: "é", count: 40_000).utf8))
    let second = (item: 1, type: T.rtf, data: Data(#"{\rtf1\ansi lighthouse}"#.utf8))
    #expect(SearchIndex.text(panel: .text, title: "", representations: [first, second]).hasSuffix("\nlighthouse"))
  }
}
