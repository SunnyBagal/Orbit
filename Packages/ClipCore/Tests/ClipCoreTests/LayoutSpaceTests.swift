import ClipCore
import Foundation
import Testing

@Suite("At the edges of a layout table's cell every nonbreaking space counts the same")
struct LayoutSpaceTests {
  private func read(_ cells: String, role: String = " role=presentation") -> String {
    TextExtraction.html(Data("<table\(role)><tr>\(cells)</tr></table>".utf8))
  }

  /// NB is the space.
  @Test("One space between the cells", arguments: ["&nbsp;", "&#160;", "&#xA0;", "\u{A0}"])
  func edges(space: String) {
    func cells(_ text: String) -> String { text.replacingOccurrences(of: "NB", with: space) }
    #expect(read(cells("<td>HiNB</td><td>NB</td><td>Sam</td>")) == "Hi Sam\n")
    #expect(read(cells("<td>NB NBHi NB</td><td>NBNB<b>Sam</b>NB</td>")) == "Hi Sam\n")
    #expect(read(cells("<td>HiNB<b>Sam</b></td>")).unicodeScalars.count == 7, "inside a cell it stays")
  }

  @Test("In another table it stays")
  func otherTables() {
    #expect(Array(read("<td>Hi&#160;</td><td>\u{A0}</td><td>Sam</td>", role: "").utf8) == Array("Hi\u{A0}\t\u{A0}\tSam\n".utf8))
  }

  @Test("A limit doesn't cut one")
  func limits() {
    let markup = Data("<table role=none><tr><td>é&#160;&#160;&#160;<b>x</b></td><td>&#160;y</td></tr></table>".utf8)
    let full = Array(TextExtraction.html(markup).utf8)
    for limit in 0..<full.count { #expect(full.starts(with: Array(TextExtraction.html(markup, limit: limit).utf8))) }
  }
}
