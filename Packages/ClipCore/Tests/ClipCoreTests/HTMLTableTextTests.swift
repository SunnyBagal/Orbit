import ClipCore
import Foundation
import Testing

/// A tab between the cells of a row and a line break after it, as spreadsheets write plain text.
/// macOS's own reader gives every cell a line of its own ("A\nB\n"); it is a guide
/// for the cells' own text here, not for what stands between them.
@Suite("Cells of a table in HTML stay apart")
struct HTMLTableTextTests {
  private func read(_ text: String) -> String { TextExtraction.html(Data(text.utf8)) }

  @Test("A tab between cells, a line break after a row", arguments: [
    ("<table><tr><td>A</td><td>B</td></tr><tr><th>C</th><td>D</td></tr></table>after", "A\tB\nC\tD\nafter"),
    ("<TABLE><TR><TD>A<TD>B<TR><TD>C<TD>D</TABLE>after", "A\tB\nC\tD\nafter"),
    ("<table><thead><tr><th>A</th><th>B</th></tr></thead><tbody><tr><td>1</td><td>2</td></tr></tbody></table>", "A\tB\n1\t2\n"),
    ("<tr><td>A</td><td>B</td></tr>", "A\tB\n"),
    ("<td>A</td><td>B</td>", "A\tB"),
    ("<table><caption>Title</caption><tr><td>A</td></tr></table>", "Title\nA\n"),
    ("<table>stray </table>after", "stray\nafter"),
    ("<table>stray <tr><td>A</td></tr></table>after", "stray\nA\nafter"),
  ])
  func cells(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("The source's own line breaks and indents aren't part of a table", arguments: [
    // Excel
    ("<table>\r\n <!--StartFragment-->\r\n <tr height=20>\r\n  <td>A</td>\r\n  <td>B</td>\r\n </tr>\r\n <!--EndFragment-->\r\n</table>\r\nafter",
     "A\tB\n\r\nafter"),
    // Word
    ("<table><tr>\n  <td>\n  <p class=MsoNormal>A<o:p></o:p></p>\n  </td>\n  <td>\n  <p class=MsoNormal><o:p>&nbsp;</o:p></p>\n  </td>\n  <td>\n  <p>C</p>\n  </td>\n </tr></table>",
     "A\t\tC\n"),
    ("<table><tr><td><div>A</div><div>A2</div></td> <td>B<br></td></tr></table>", "A\nA2\tB\n"),
    ("<table>\n<tr>\n<td>two\n words</td>\n</tr></table>", "two\n words\n"),
  ])
  func source(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("Spaces in a cell stay, such as the indent of a line of code")
  func spaces() {
    #expect(read("<table><tr><td>1</td><td>    let a = 1 </td></tr><tr><td>2</td><td>\tb</td></tr></table>")
      == "1\t    let a = 1 \n2\t\tb\n")
  }

  @Test("Only the exact names are a table's tags", arguments: [
    ("<td-box>A</td-box> <td-box>B</td-box><br>", "A B\n"),
    ("<table-row>go</table-row> <table-row>now</table-row>", "go now"),
    ("<tr:x>a</tr:x> <th_y>b</th_y>", "a b"), ("<head-line>a</head-line>", "a"),
    ("<TD\nclass=x>A</TD ><td/>B", "A\tB"),
  ])
  func exactNames(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("Preformatted text in a cell keeps its indent", arguments: [
    ("<table><tr><td><pre>\n    foo\n    bar</pre></td></tr></table>", "    foo\n    bar\n"),
    ("<tr><td>\n  <pre>\r\n\n  a\n</pre>\n </td><td>b</td></tr>", "\n  a\tb\n"),
    ("<td>x\n  <pre>  a</pre>y<td>\n  b", "x\n  a\ny\tb"),
    ("<td><pre>  a<td>\n  b", "  a\tb"),
  ])
  func preformatted(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("In a table that only lays out a page, one space stands between cells", arguments: [
    (#"<table role="presentation"><tr><td>Dear</td><td> Pat</td></tr></table>"#, "Dear Pat\n"),
    ("<table border=0 ROLE = 'None'><tr><td>Dear </td><td>&nbsp;</td><td></td><td>\n Pat </td></tr></table>", "Dear Pat\n"),
    ("<table role=none><tr><td></td><td>a</td><td></td></tr><tr><td>b</td><td>c</td></tr></table>", "a\nb c\n"),
    ("<table role=none><tr><td>a</td><td><table role=none><tr><td></td><td>b</td></tr></table></td><td>c</td></tr></table>", "a b c\n"),
    ("<table role=none><tr><td>a</td><td><table><tr><td>1</td><td>2</td></tr></table></td></tr></table>", "a 1\t2\n"),
    ("<table><tr><td><table role=none><tr><td>a</td><td>b</td></tr></table></td><td>c</td></tr></table>", "a b\tc\n"),
    (#"<table title="role=none" data-role="none"><tr><td>a</td><td>b</td></tr></table>"#, "a\tb\n"),
    ("<table role=grid><tr><td>a</td><td>b</td></tr></table>", "a\tb\n"),
  ])
  func layoutTables(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("Empty cells keep their place")
  func emptyCells() {
    #expect(read("<table><tr><td>A</td><td></td><td>C</td></tr><tr><td><td>B</td><td></td></tr></table>") == "A\t\tC\n\tB\t\n")
  }

  @Test("A table in a cell keeps its own cells and rows apart", arguments: [
    ("<table><tr><td>A<table><tr><td>1</td><td>2</td></tr><tr><td></td><td>4</td></tr></table></td><td>B</td></tr></table>after",
     "A\n1\t2\n\t4\tB\nafter"),
    ("<table><tr><td>\n<table><tr><td>1</td></tr></table>\n x</td><td>B</td></tr></table>", "1\nx\tB\n"),
    ("<table><tr><td><table><tr><td>Only</td></tr></table></td></tr></table>", "Only\n"),
  ])
  func nested(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("Text outside a table reads as before", arguments: [
    ("a  b\n c", "a  b\n c"), ("<p> a </p>\n<p>b</p>\n", " a \n\nb\n\n"), ("<ul>\n<li>a</li>\n</ul>", "\na\n\n"),
    ("</td>a</tr>b</table> c", "a\nb c"), ("a<br> b<tbody> c", "a\n b c"),
  ])
  func outside(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("Removing extra spaces from a table's text keeps its columns")
  func extraSpaces() {
    let fromHTML = read("<table>\n<tr>\n<td> A  a </td>\n<td> </td>\n<td>C</td>\n</tr>\n<tr><td>D</td><td>E</td></tr></table>")
    #expect(TextChange.spaces.apply(to: fromHTML) == "A a\t\tC\nD\tE")
  }

  @Test("A limited reading is still a prefix of the full one")
  func limits() {
    let rows = String(repeating: "<tr>\n <td> <p>Aé</p>\n </td><td></td> <td><table><tr><td>1<td>2</table>\n</td></tr>", count: 30)
    let markup = Data(("<table>" + rows + "</table>").utf8), full = TextExtraction.html(markup)
    #expect(full.hasPrefix(" Aé\t\t1\t2\n"))
    for limit in 0..<80 {
      let part = TextExtraction.html(markup, limit: limit)
      #expect(full.hasPrefix(part) && part.utf8.count > limit && part.utf8.count < limit + 8)
    }
  }

  @Test("Broken and endless tables are read in linear time")
  func staysLinear() {
    for piece in ["<table>", "<td>", "<tr><td>a", "<table><tr><td> ", "</table>", "<td>\n", "<table> a"] {
      let data = Data(String(repeating: piece, count: 60_000).utf8), start = DispatchTime.now().uptimeNanoseconds
      _ = TextExtraction.html(data)
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
      #expect(elapsedMs < 1_000, "\(piece) took \(elapsedMs) ms")
    }
  }
}
