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
    ("<script>const s = \"</script\" + \">\";</script><p>After</p>", "After\n"),
    ("<script>x</script/><style>x</style\n><title>x</title\t>After", "After"),
  ])
  func rawContents(html: String, text: String) { #expect(read(html) == text) }

  @Test("A greater-than sign in a comment doesn't end it", arguments: [
    ("<!-- a > b --><p>After</p>", "After\n"),
    ("<!--[if gte mso 9]><xml><w:View>Normal</w:View></xml><![endif]--><p>After</p>", "After\n"),
    ("<!--><p>After</p>", "After\n"),
    ("<p>Before</p><!-- draft: a > secret <p>After</p>", "Before\n"),
  ])
  func comments(html: String, text: String) { #expect(read(html) == text) }

  @Test("A greater-than sign in a quoted attribute doesn't end the tag", arguments: [
    ("<div title=\"a>b\">After</div>", "After\n"),
    ("<div title = 'a>b' lang=\"it's\">After</div>", "After\n"),
    ("<div title=it's>After</div><p>it's</p>", "After\nit's\n"),
    ("<a href=\"x>After</a><p>more</p>", "Aftermore\n"),
  ])
  func attributes(html: String, text: String) { #expect(read(html) == text) }

  @Test("Named characters are read")
  func namedCharacters() {
    #expect(read("&mdash;&ndash;&rsquo;&lsquo;&ldquo;&rdquo;&hellip;&eacute;&Eacute;&uuml;&szlig;&copy;&euro;&bull;&thetasym;")
      == "—–’‘“”…éÉüß©€•ϑ")
    #expect(read("&amp;&lt;&gt;&quot;&apos;&nbsp;|&bogus; AT&T; a&b") == "&<>\"' |&bogus; AT&T; a&b")
  }

  @Test("A name with a NUL in it stays as it is")
  func nameWithNUL() { #expect(read("&mdash\0xy;") == "&mdash\0xy;") }

  /// The rules read plain text only, never HTML, so what a comment hides can't slip past them.
  @Test("An ignore rule sees the same beside a comment that never ends")
  func rulesBesideComment() throws {
    var settings = Settings()
    settings.regexRules = ["secret"]
    let store = try freshStore(settings), clock = Clock(), html = "<!-- draft: a > secret"
    let both = try store.copy([(T.plainText, .text("a secret")), (T.html, .text(html))], clock: clock).0
    #expect(both == .skipped(.regexMatch))
    #expect(try store.copyText(html, clock: clock) == .skipped(.regexMatch))
    #expect(try store.copy([(T.html, .text("<b>secret</b>"))], clock: clock).0.itemID != nil, "as on main")
  }

  @Test("Many tags with an open quote or an open comment are read in linear time")
  func staysLinear() {
    for piece in ["<a b=\">", "<a b=\"> <a c=' ", "<!-- x > ", "<script>a<b", "<title/>", "&amp"] {
      let html = String(repeating: piece, count: 60_000)
      let start = DispatchTime.now().uptimeNanoseconds
      _ = read(html)
      let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
      #expect(elapsedMs < 1_000, "\(piece) took \(elapsedMs) ms")
    }
  }

  @Test("A letter of several bytes is never cut by a limit")
  func limitKeepsLetters() {
    let html = String(repeating: "日本😀", count: 100)
    for limit in 0..<24 {
      let part = TextExtraction.html(Data(html.utf8), limit: limit)
      #expect(html.hasPrefix(part) && part.utf8.count > limit)
    }
  }

  /// 0x80 only goes on with a letter. Alone it is a wrong byte, one U+FFFD each.
  @Test("A long run of wrong bytes stops at the limit, a short one reads as before")
  func wrongBytes() {
    let long = TextExtraction.html(Data(repeating: 0x80, count: 1_000_000), limit: 4_096)
    #expect(long.unicodeScalars.count > 4_096 && long.unicodeScalars.count < 4_096 + 16)
    for count in 1...12 {
      let run = [UInt8](repeating: 0x80, count: count)
      for bytes in [run, Array("a".utf8) + run + Array("b".utf8), Array("é".utf8) + run, [0xF0, 0x9F] + run, [0xE6] + run] {
        #expect(TextExtraction.html(Data(bytes)) == String(decoding: bytes, as: UTF8.self))
      }
    }
  }
}
