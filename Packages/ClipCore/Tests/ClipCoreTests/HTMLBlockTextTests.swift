import ClipCore
import Foundation
import Testing

@Suite("Text beside a block in HTML has its own line")
struct HTMLBlockTextTests {
  private func read(_ text: String) -> String { TextExtraction.html(Data(text.utf8)) }

  @Test("One line break before a block and after it", arguments: [
    ("Hello<div>World</div>", "Hello\nWorld\n"), ("<div>a<div>b", "a\nb"), ("<ul><li>a<li>b</ul>c", "a\nb\nc"),
    ("a<h1>b</h1>c", "a\nb\nc"), ("a<section>b</section>c", "a\nb\nc"), ("a<hr>b", "a\nb"),
    ("a<ul><li>b</li></ul>c", "a\nb\nc"), ("<dl><dt>a<dd>b</dl>c", "a\nb\nc"),
    ("before<table><tr><td>A</td></tr></table>after", "before\nA\nafter"),
    ("before <table><caption>T</caption><tr><td>A</table>", "before \nT\nA\n"),
    ("<td>a<div>b</div></td><td>c<div>d<li>e</td>", "a\nb\tc\nd\ne"),
  ])
  func ownLine(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("No second line break where the line is empty already", arguments: [
    ("<div><p>a</p></div>", "a\n\n"), ("a<br><div>b</div>", "a\nb\n"), ("a<div><p>b</p></div>", "a\nb\n\n"),
    ("<div>\n  <p>a</p></div>", "\n  a\n\n"), ("a\n  <div>b", "a\n  b"), ("<section><ul><li>a</li></ul></section>b", "a\nb"),
    ("a<b>b</b><span>c</span>", "abc"),
  ])
  func emptyLine(markup: String, text: String) { #expect(read(markup) == text) }

  @Test("Many blocks after many spaces are read in linear time")
  func staysLinear() {
    let markup = "\n" + String(repeating: " ", count: 200_000) + String(repeating: "<div>", count: 60_000)
    let start = DispatchTime.now().uptimeNanoseconds
    _ = read(markup)
    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
    #expect(elapsedMs < 1_000, "took \(elapsedMs) ms")
  }
}
