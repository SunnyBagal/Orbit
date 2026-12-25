import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The Library's first look at a long history: read once, in the table's order, and titles sorted
/// into categories byte by byte with the same answers as character by character.
@Suite("Library first count")
struct LibraryFirstCountTests {
  private typealias T = PasteboardTypes

  private final class Statements: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func add(_ sql: String) { lock.withLock { seen.append(sql) } }
    var all: [String] { lock.withLock { seen } }
  }

  private func statements(_ store: ClipStore, _ body: () throws -> Void) throws -> [String] {
    let seen = Statements()
    try store.db.writeWithoutTransaction { db in
      db.trace { event in
        if case .statement(let statement) = event { seen.add(statement.sql) }
      }
    }
    defer { try? store.db.writeWithoutTransaction { $0.trace(options: []) } }
    try body()
    return seen.all
  }

  @Test("A plain title gets the same category byte by byte")
  func sameCategories() {
    let parts = [
      "git ", "swift ", "SELECT ", "select ", "the ", "for ", "if ", "With ", "return", "go ", "make ", "it ", "#!/", "```", "`",
      "https://", "HTTP://", "mailto:", "www.", "Www.", "h", "m", "w", "example.com", "a@b", "%", "[", "~/", "~", "/usr/", "/Users/", "/", "--", "-",
      "->", " -> ", " => ", "=>", "::", ":", "();", "()", "{", "}", " ", "  ", "\t", "\n", "\u{0B}", "\u{0C}", "\u{1C}", "\u{0}", "\u{7F}",
      "word", "Word ", "flush privileges", "create table ", "import", ".", "9", String(repeating: "x", count: 118), String(repeating: "y ", count: 60),
    ]
    var random = SystemRandomNumberGenerator.Seeded(state: 384)
    var seen: [LibraryCategory: Int] = [:], wrong: [String] = []
    for _ in 0..<40_000 {
      var title = (0..<Int.random(in: 0...6, using: &random)).map { _ in parts.randomElement(using: &random)! }.joined()
      let byBytes = title.withUTF8(LibraryCategory.classifyPlainTitle), byCharacter = LibraryCategory.classifyAnyTitle(title)
      if byBytes != byCharacter { wrong.append(title.debugDescription) }
      seen[byCharacter, default: 0] += 1
    }
    #expect(wrong.isEmpty, "\(wrong.count) differ, such as \(wrong.prefix(5))")
    #expect(seen.count == 4 && seen.values.allSatisfy { $0 > 500 }, "every category was tried: \(seen)")
  }

  @Test("Other characters and carriage returns take the careful way", arguments: ["caf\u{E9}", "a\r\nb", "a\rb", "\u{A0}git status", "\u{1F680}"])
  func otherTitles(title: String) {
    var copy = title
    #expect(copy.withUTF8(LibraryCategory.classifyPlainTitle) == nil)
    #expect(LibraryCategory.classifyTextTitle(title) == LibraryCategory.classifyAnyTitle(title))
  }

  @Test("The totals and the categories read the history once between them")
  func readOnce() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    for index in 0..<20 { _ = try store.copyText("synthetic clip \(index)", clock: clock) }
    var copies = 0, categories: [LibraryCategory: Int] = [:]
    let read = try statements(store) {
      copies = try store.libraryStats().totalCopies
      categories = try store.libraryCategoryCounts()
    }.filter { $0.contains("numberOfCopies") }
    #expect(copies == 20 && categories == [.snippets: 20])
    #expect(read.count == 1, "\(read.count) reads of the whole history")
  }

  /// Many clips at once. The counts read nothing but these columns.
  private func fill(_ store: ClipStore, _ count: Int) throws {
    try store.db.write { db in
      try db.execute(sql: """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
        INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies, sourceApp)
        SELECT 'clip-' || i, CASE WHEN i % 9 = 0 THEN 'images' ELSE 'text' END,
          CASE i % 4 WHEN 0 THEN 'git status ' WHEN 1 THEN 'https://example.com/' WHEN 2 THEN 'caf\u{E9} ' ELSE 'words ' END || i,
          i, i, 1 + i % 3, CASE WHEN i % 5 = 0 THEN NULL ELSE 'com.example.' || i % 5 END FROM n
        """, arguments: [count])
    }
  }

  @Test("A long first count lets others read between its steps")
  func countsInSteps() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try fill(store, 10_000)
    let read = try statements(store) { _ = try store.libraryCategoryCounts() }
    let ends = read.indices.filter { read[$0].contains("numberOfCopies") }
    #expect(ends.count == 3)
    for (one, next) in zip(ends, ends.dropFirst()) {
      #expect(read[one..<next].contains { $0.hasPrefix("COMMIT") || $0.hasPrefix("ROLLBACK") }, "the connection was not let go")
    }
  }

  @Test("Clips that change between two steps are counted as they are in the end")
  func changesBetweenSteps() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try fill(store, 10_000)
    #expect(try !store.db.read { try store.tally.advance($0) }, "one step is not the whole count")
    try store.db.write { db in
      // One row already read and one still to come, for each kind of change.
      try db.execute(sql: "DELETE FROM item WHERE id IN ('clip-10', 'clip-9001')")
      try db.execute(sql: "UPDATE item SET title = 'git log', sourceApp = 'com.example.new', numberOfCopies = 50 WHERE id IN ('clip-11', 'clip-9002')")
      try db.execute(sql: "UPDATE item SET title = 'cut' || char(0) || ' {}' WHERE id IN ('clip-15', 'clip-9003')")
    }
    _ = try store.copyText("synthetic newest clip", clock: Clock())
    let counted = try store.libraryCategoryCounts(), stats = try store.libraryStats()
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: []) }
    #expect(counted == fresh.categories)
    #expect(stats.totalCopies == fresh.copies)
    #expect(counted.values.reduce(0, +) == 9_999 && stats.totalItems == 9_999)
    #expect(stats.topApps.contains { $0.bundleID == "com.example.new" && $0.count == 2 })
  }

  @Test("The file clips are found in the table's own order")
  func filesInTableOrder() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try store.copyText("synthetic clip", clock: Clock())
    let read = try statements(store) {
      _ = try store.libraryPage(filter: LibraryFilter(scope: .category(.files)))
    }.filter { $0.contains("FROM representation") && !$0.contains("itemId = ") }
    #expect(read.count == 1)
    for sql in read {
      let plan = try store.db.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: [T.fileURL]).map { $0["detail"] as String }
      }
      #expect(plan == ["SCAN representation"])
    }
  }
}

private extension SystemRandomNumberGenerator {
  /// The same titles in every run.
  struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
      z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
  }
}
