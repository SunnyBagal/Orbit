import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Search core edges (SPEC schema and storage, DD-7; F034–F037), beyond the frozen tests:
/// `LIKE` escaping, paging through matches, empty and odd queries, rich-text-only items,
/// deleted text leaving the index and the database file, dedup keeping one index row,
/// and the RTF/HTML conversion of the plain-text paste (F022).
@Suite("Search core: paths, paging, index lifetime")
struct SearchCoreTests {
  let clock = Clock()

  @Test("1–2 character queries treat % and _ literally")
  func likeEscaping() throws {
    let store = try freshStore()
    let percent = try #require(try store.copyText("100% done", clock: clock).itemID)
    let underscore = try #require(try store.copyText("snake_case", clock: clock).itemID)
    _ = try store.copyText("plain words", clock: clock)
    #expect(try store.search("%", in: .text).unpinned.items.map(\.id) == [percent])
    #expect(try store.search("_", in: .text).unpinned.items.map(\.id) == [underscore])
    #expect(try store.search("\\", in: .text).unpinned.items.isEmpty)
  }

  @Test("paging through matches covers each match once, newest first, on both paths", arguments: ["row", "w"])
  func pagingThroughMatches(query: String) throws {
    let store = try freshStore()
    for i in 0..<120 { _ = try store.copyText("row \(i)", clock: clock) }
    for i in 0..<30 { _ = try store.copyText("other \(i)", clock: clock) }
    var seen: [ItemSummary] = []
    var cursor: PageCursor?
    repeat {
      let page = try store.search(query, in: .text, after: cursor, limit: 50).unpinned
      seen += page.items
      cursor = page.next
    } while cursor != nil
    #expect(seen.count == 120)
    #expect(Set(seen.map(\.id)).count == 120)
    #expect(seen.allSatisfy { $0.title.hasPrefix("row ") })
    #expect(zip(seen, seen.dropFirst()).allSatisfy { $0.lastCopiedAt >= $1.lastCopiedAt })
  }

  @Test("an empty or blank query matches everything, newest first, pins in their own section")
  func emptyQuery() throws {
    let store = try freshStore()
    let a = try #require(try store.copyText("a", clock: clock).itemID)
    let b = try #require(try store.copyText("b", clock: clock).itemID)
    let c = try #require(try store.copyText("c", clock: clock).itemID)
    try store.pin(b)
    for query in ["", "   "] {
      let result = try store.search(query, in: .text)
      #expect(result.pins.map(\.id) == [b])
      #expect(result.unpinned.items.map(\.id) == [c, a])
    }
  }

  @Test("pins come in pin order, on the first page only")
  func pinsFirstPageOnly() throws {
    let store = try freshStore()
    let first = try #require(try store.copyText("note one", clock: clock).itemID)
    let second = try #require(try store.copyText("note two", clock: clock).itemID)
    for i in 0..<60 { _ = try store.copyText("note filler \(i)", clock: clock) }
    try store.pin(second)
    try store.pin(first)
    let page1 = try store.search("note", in: .text, limit: 50)
    #expect(page1.pins.map(\.id) == [second, first])
    let cursor = try #require(page1.unpinned.next)
    let page2 = try store.search("note", in: .text, after: cursor, limit: 50)
    #expect(page2.pins.isEmpty)
    #expect(page1.unpinned.items.count + page2.unpinned.items.count == 60)
  }

  @Test("queries with quotes or FTS syntax match literally and never throw")
  func oddQueries() throws {
    let store = try freshStore()
    let quoted = try #require(try store.copyText("she said \"hi there\" twice", clock: clock).itemID)
    let syntax = try #require(try store.copyText("call NEAR(a b) or x* and -y", clock: clock).itemID)
    #expect(try store.search("\"hi there\"", in: .text).unpinned.items.map(\.id) == [quoted])
    #expect(try store.search("NEAR(a", in: .text).unpinned.items.map(\.id) == [syntax])
    #expect(try store.search("x* and -y", in: .text).unpinned.items.map(\.id) == [syntax])
    #expect(try store.search("AND OR NOT", in: .text).unpinned.items.isEmpty)
  }

  @Test("RTF-only and HTML-only items are searchable by their visible text")
  func richOnlySearchable() throws {
    let store = try freshStore()
    let rtf = try #require(try store.copy([(T.rtf, .bytes(Synthetic.rtf("Ledger Rémi")))], clock: clock).0.itemID)
    let html = try #require(try store.copy([(T.html, .bytes(Data(
      "<html><head><style>.hidden { color: red }</style></head><body><p>Fish &amp; Chips</p><script>var secretvar = 1</script></body></html>".utf8)))], clock: clock).0.itemID)
    #expect(try store.search("ledger remi", in: .text).unpinned.items.map(\.id) == [rtf])
    #expect(try store.search("fish & chips", in: .text).unpinned.items.map(\.id) == [html])
    #expect(try store.search("helvetica", in: .text).unpinned.items.isEmpty, "the font table isn't text")
    #expect(try store.search("secretvar", in: .text).unpinned.items.isEmpty, "script isn't text")
    #expect(try store.search("hidden", in: .text).unpinned.items.isEmpty, "style isn't text")
  }

  @Test("deleted text leaves the index and the database file")
  func deletedTextLeavesIndex() throws {
    let store = try freshStore()
    let needle = "Zebrafinch Quasarlight Wobblenut"
    let id = try #require(try store.copyText(needle, clock: clock).itemID)
    _ = try store.copyText("something else to keep", clock: clock)
    #expect(try store.search("quasarlight", in: .text).unpinned.items.map(\.id) == [id])
    try store.delete(id)
    #expect(try store.search("quasarlight", in: .text).unpinned.items.isEmpty)
    #expect(try store.search("zebrafinch", in: .text).unpinned.items.isEmpty)
    for name in ["orbit.sqlite", "orbit.sqlite-wal", "orbit.sqlite-journal"] {
      let url = store.directory.appendingPathComponent(name)
      guard let bytes = try? Data(contentsOf: url) else { continue }
      #expect(bytes.range(of: Data(needle.utf8)) == nil, "\(name) still holds the text")
      #expect(bytes.range(of: Data(needle.lowercased().utf8)) == nil, "\(name) still holds the folded text")
      #expect(bytes.range(of: Data("quasarlight".utf8)) == nil, "\(name) still holds an indexed word")
    }
  }

  @Test("a dedup re-copy keeps exactly one index entry")
  func dedupKeepsOneIndexEntry() throws {
    let store = try freshStore()
    let id = try #require(try store.copyText("merge me once", clock: clock).itemID)
    #expect(try store.copyText("merge me once", clock: clock) == .merged(id))
    #expect(try store.copyText("merge me once", clock: clock) == .merged(id))
    #expect(try store.search("merge me", in: .text).unpinned.items.map(\.id) == [id])
    #expect(try store.search("me", in: .text).unpinned.items.map(\.id) == [id])
  }

  @Test("the plain-text paste of an HTML-only item is its visible text, entities decoded")
  func plainTextPlanFromHTML() throws {
    let store = try freshStore()
    let html = Data("<p>Tom &amp; Jerry &lt;3</p><br><b>caf&#233; &#x2615;</b><script>nope()</script>".utf8)
    let id = try #require(try store.copy([(T.html, .bytes(html))], clock: clock).0.itemID)
    let plan = try store.writePlan(for: id, mode: .plainText)
    let text = plan.items.compactMap { $0[T.plainText] }.first
    #expect(text == .data(Data("Tom & Jerry <3\n\ncafé ☕".utf8)))
    #expect(plan.items.allSatisfy { $0[T.html] == nil })
  }

  @Test("the plain-text paste of an RTF-only item decodes escapes and skips non-text groups")
  func plainTextPlanFromRTF() throws {
    let store = try freshStore()
    let rtf = Data(#"{\rtf1\ansi{\fonttbl\f0 Helvetica;}{\colortbl;\red255\green0\blue0;}{\*\generator Some App;}\f0 caf\'e9\par na\u239?ve \{x\}\tab end}"#.utf8)
    let id = try #require(try store.copy([(T.rtf, .bytes(rtf))], clock: clock).0.itemID)
    let text = try store.writePlan(for: id, mode: .plainText).items.compactMap { $0[T.plainText] }.first
    #expect(text == .data(Data("café\nnaïve {x}\tend".utf8)))
  }
}
