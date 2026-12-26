import ClipCore
import Foundation
import Testing

@Suite("A line end in the source beside a block adds no empty line")
struct HTMLLineBreakTests {
  private func read(_ text: String) -> String { TextExtraction.html(Data(text.utf8)) }

  @Test("Outside a table", arguments: [
    ("Hello<div>\nWorld</div>", "Hello\nWorld\n"), ("Hello<div>\r\n  World</div>", "Hello\r\n  World\n"),
    ("a<div>\n  <div>\n    b</div></div>", "a\n  \n    b\n\n"),  // as on main
    ("a<div><div>\nb</div></div>", "a\nb\n\n"), ("a<ul>\n<li>b</li>\n<li>c</li>\n</ul>d", "a\nb\n\nc\n\nd"),
    ("a<ul><li>\nb<li>\nc</ul>\nd", "a\nb\nc\nd"), ("a<h1>\nb</h1>c", "a\nb\nc"), ("<section>a</section>\nb", "a\nb"),
    ("a<div></div>b", "a\nb"), ("a<div><br>b</div>", "a\nb\n"), ("a<br>\n<div>b</div>", "a\n\nb\n"),
    ("a<div><br></div>b", "a\n\nb"), ("a<hr>\nb", "a\nb"), ("a<div> <b>\n b</b></div>", "a \n b\n"),
    ("a <div>  b</div>", "a \n  b\n"), ("a<div>  </div>b", "a  \nb"), ("a<div>  ", "a  "), ("a<section>", "a"),
  ])
  func outside(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("In a cell", arguments: [
    ("<td>a<div>\nb</div></td>", "a\nb"), ("<td>a<div></div>b</td>", "a\nb"), ("<td>a <div>  b</div></td>", "a \n  b"),
    ("<td>a<div>\n  <div>b</div></div></td><td>c", "a\n  b\tc"), ("<td>a<pre></pre>b</td>", "a\nb"),
    ("<td>a<ul>\n<li>b<li>\nc</ul></td>", "a\nb\nc"), ("<td>a<br><div>b</div></td>", "a\nb"),
  ])
  func inCell(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("The first line end in <pre> is no text, in a cell and outside", arguments: [
    ("A<pre>\n    foo</pre>", "A\n    foo"), ("A<pre>    foo</pre>", "A\n    foo"), ("A<pre>\n\nfoo</pre>", "A\n\nfoo"),
    ("<pre>\n    foo</pre>", "    foo"), ("<pre>\r\n\r\nfoo</pre>", "\r\nfoo"), ("<div>A</div><pre>\nfoo</pre>", "A\nfoo"),
  ])
  func preformatted(markup: String, text: String) {
    #expect(read(markup) == text + "\n")
    #expect(read("<table><tr><td>\(markup)</td></tr></table>") == text + "\n")
  }

  @Test("A table beside text", arguments: [
    ("a<table>\n<tr>\n<td>b</td></tr></table>c", "a\nb\nc"), ("a\n<table><tr><td>b</td></tr></table>", "a\nb\n"),
    ("a<div>\n<table><tr><td>b</td></tr></table></div>", "a\nb\n\n"), ("a<div><table><tr><td>b", "a\nb"),
    ("a<table></table>\nb", "a\nb"), ("a<table>\n</table>b", "a\nb"), ("a<table>\n<caption>b</caption></table>c", "a\nb\nc"),
  ])
  func besideTable(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("A limited reading is still a prefix, one character past the limit at most")
  func limits() {
    let piece = "a<div>   é</div>x <ul>\n <li>—<pre>\n  b</pre>c<table>\n<tr><td>d<div>  é<pre>\n x</pre></td></tr></table>e<section>    "
    let data = Data(String(repeating: piece, count: 3).utf8), full = TextExtraction.html(data)
    for limit in 0..<full.utf8.count {
      let part = TextExtraction.html(data, limit: limit)
      #expect(Array(full.utf8).starts(with: Array(part.utf8)) && part.utf8.count > limit)
      #expect(part.unicodeScalars.dropLast().reduce(0) { $0 + $1.utf8.count } <= limit)
    }
    let spaces = Data(("a<div>" + String(repeating: " ", count: 200_000) + "b").utf8)
    #expect(TextExtraction.html(spaces, limit: 8).utf8.count == 9)
  }
}
