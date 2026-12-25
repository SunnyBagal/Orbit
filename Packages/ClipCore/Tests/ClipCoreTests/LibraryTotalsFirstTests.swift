import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The totals on the Library's first opening need the clips only. Which clips hold a file is found
/// after them, so the totals don't wait for a pass over every stored type.
@Suite("Library totals before files")
struct LibraryTotalsFirstTests {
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

  /// Made-up clips: every ninth a picture, every seventh with a file, pictures with one included.
  private func fill(_ store: ClipStore, _ count: Int) throws {
    try store.db.write { db in
      try db.execute(sql: """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
        INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies, sourceApp)
        SELECT 'clip-' || i, CASE WHEN i % 9 = 0 THEN 'images' ELSE 'text' END,
          CASE i % 3 WHEN 0 THEN 'git status ' WHEN 1 THEN 'https://example.com/' ELSE 'words ' END || i,
          i, i, 1 + i % 3, CASE WHEN i % 5 = 0 THEN NULL ELSE 'com.example.' || i % 5 END FROM n
        """, arguments: [count])
      try db.execute(sql: """
        INSERT INTO representation (itemId, ord, type, data)
        SELECT id, 0, ?, x'00' FROM item WHERE CAST(substr(id, 6) AS INTEGER) % 7 = 0
        """, arguments: [PasteboardTypes.fileURL])
    }
  }

  private func expectExact(_ stats: LibraryStats, _ store: ClipStore, _ step: String) throws {
    let pending = store.pendingDeleteSnapshot().ids
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: pending) }
    #expect(stats.totalCopies == fresh.copies, "\(step): copies")
    #expect(Dictionary(uniqueKeysWithValues: stats.topApps.map { ($0.bundleID, $0.count) }) == fresh.apps, "\(step): apps")
    #expect(stats.totalItems == fresh.categories.values.reduce(0, +), "\(step): clips")
  }

  @Test("The first totals don't read the stored types, and the categories then read only those")
  func totalsBeforeFiles() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try fill(store, 9_000)
    var stats: LibraryStats?, categories: [LibraryCategory: Int] = [:]
    let first = try statements(store) { stats = try store.libraryStats() }
    let then = try statements(store) { categories = try store.libraryCategoryCounts() }
    #expect(!first.contains { $0.contains("representation") }, "the totals waited for the files")
    #expect(first.filter { $0.contains("numberOfCopies") }.count == 3)
    #expect(then.filter { $0.contains("representation") }.count == 1)
    #expect(!then.contains { $0.contains("numberOfCopies") }, "the clips were read twice")
    try expectExact(#require(stats), store, "first")
    let files = (1...9_000).filter { $0 % 7 == 0 && $0 % 9 != 0 }.count
    #expect(categories[.files] == files && categories[.images] == 1_000)
    #expect(categories.values.reduce(0, +) == 9_000)
  }

  @Test("Clips that change after the totals and before the files are counted as they are in the end")
  func changesBeforeFiles() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try fill(store, 5_000)
    _ = try store.libraryStats()
    try store.db.write { db in
      // Gone: a file, a text. No longer a picture: one with a file. Its file gone: one. A new file.
      try db.execute(sql: "DELETE FROM item WHERE id IN ('clip-7', 'clip-8')")
      try db.execute(sql: "UPDATE item SET panel = 'text', numberOfCopies = 40 WHERE id = 'clip-63'")
      try db.execute(sql: "DELETE FROM representation WHERE itemId = 'clip-14'")
      try db.execute(sql: "UPDATE item SET title = 'git log', sourceApp = 'com.example.new' WHERE id = 'clip-14'")
    }
    _ = try store.copy([(PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/tmp/orbit-synthetic/new.pdf")))], app: "com.example.new", clock: Clock())
    // The totals are right at once, while the files are still not looked for.
    let read = try statements(store) { try expectExact(try store.libraryStats(), store, "changed") }
    #expect(read.filter { $0.contains("CROSS JOIN item") }.count == 1, "only the fresh count looks for the files")
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: []) }
    #expect(try store.libraryCategoryCounts() == fresh.categories)
    // Later changes are read in as after any full count.
    try store.db.write { try $0.execute(sql: "DELETE FROM item WHERE id = 'clip-21'") }
    #expect(try store.libraryCategoryCounts()[.files] == fresh.categories[.files]! - 1)
    try expectExact(try store.libraryStats(), store, "after the files")
  }

  @Test("A delete right after the first totals is out of the next ones, also while Undo waits")
  func deleteBeforeFiles() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try fill(store, 5_000)
    let before = try store.libraryStats()
    let token = try store.stageDelete([ItemID("clip-7"), ItemID("clip-8")])
    let staged = try store.libraryStats()
    #expect(staged.totalItems == before.totalItems - 2 && staged.totalCopies == before.totalCopies - 5)
    try expectExact(staged, store, "staged")
    _ = try store.commitStagedDelete(token: token)
    try expectExact(try store.libraryStats(), store, "deleted")
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: []) }
    #expect(try store.libraryCategoryCounts() == fresh.categories)
  }
}
