import ClipCore
import Foundation
import Testing

@Suite("Words that got lost or garbled when reading HTML")
struct HTMLReadingTests {
  private func read(_ html: String) -> String { TextExtraction.html(Data(html.utf8)) }

  @Test("A less-than sign in a script, a style or a title doesn't swallow the rest of the clip", arguments: [
    ("<script>if(a<b){}</script><p>After</p>", "After\n"),
    ("<style>a<b{}</STYLE ><p>After</p>", "After\n"),
    ("<title>a <b> c</title><p>After</p>", "After\n"),
    ("<head><title>x<y</title><script>if(a<b){}</script></head><p>After</p>", "After\n"),
    ("<script>var s = \"</head>\"; '</scripts>'</script><p>After</p>", "After\n"),
    ("<head><style>p{}</style><body><p>After</p>", "After\n"),
    ("<p>Before</p><script>if(a<b){}", "Before\n"),
  ])
  func rawContents(html: String, text: String) { #expect(read(html) == text) }

  @Test("A greater-than sign in a comment doesn't end it", arguments: [
    ("<!-- a > b --><p>After</p>", "After\n"),
    ("<!--[if gte mso 9]><xml><w:View>Normal</w:View></xml><![endif]--><p>After</p>", "After\n"),
    ("<!--><p>After</p>", "After\n"),
    ("<!-- never closed <p>After</p>", "After\n"),
  ])
  func comments(html: String, text: String) { #expect(read(html) == text) }

  @Test("A letter of several bytes is never cut by a limit")
  func limitKeepsLetters() {
    let html = String(repeating: "日本😀", count: 100)
    for limit in 0..<24 {
      let part = TextExtraction.html(Data(html.utf8), limit: limit)
      #expect(html.hasPrefix(part) && part.utf8.count > limit)
    }
  }
}
