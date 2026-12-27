import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The first full count reads the database file from front to back before it looks at the clips,
/// which lie all over it. Once, and only where that is less work than reading them one by one.
@Suite("Library read-ahead")
struct LibraryReadAheadTests {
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

  /// Made-up clips, written through to the database file itself. Returns the file's size.
  private func fill(_ store: ClipStore, clips: Int, titleBytes: Int) throws -> Int {
    try store.db.write { db in
      try db.execute(sql: """
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
        INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, numberOfCopies, sourceApp)
        SELECT 'clip-' || i, 'text', 'words ' || hex(zeroblob(?)), i, i, 1, 'com.example.' || i % 5 FROM n
        """, arguments: [clips, titleBytes / 2])
    }
    try store.db.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
    let file = store.directory.appendingPathComponent("orbit.sqlite").path
    return try #require(FileManager.default.attributesOfItem(atPath: file)[.size] as? Int)
  }

  @Test("The whole file is read before the first count, and not again after it")
  func wholeFileOnce() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let size = try fill(store, clips: 10_000, titleBytes: 200)
    #expect(size > 3 << 20, "more than one block: \(size)")
    #expect(try store.readAheadForFirstCount() == size)
    #expect(try store.libraryStats().totalCopies == 10_000)
    #expect(try store.readAheadForFirstCount() == 0, "the clips are known, nothing waits for the disk")
  }

  @Test("It stops between two blocks when nobody wants it any more")
  func stops() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try fill(store, clips: 10_000, titleBytes: 200)
    var asked = 0
    #expect(try store.readAheadForFirstCount(while: { asked += 1; return asked <= 2 }) == 2 << 20)
    #expect(try store.readAheadForFirstCount(while: { false }) == 0)
    #expect(try store.libraryStats().totalCopies == 10_000)
  }

  @Test("Counting alone never reads ahead: only who opens the Library asks for it")
  func onlyWhenAsked() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    _ = try fill(store, clips: 5_000, titleBytes: 200)
    let read = try statements(store) {
      _ = try store.libraryTotals()
      _ = try store.libraryStats()
      _ = try store.libraryCategoryCounts()
    }
    #expect(!read.contains { $0.contains("SUM(itemCount)") })
  }

  @Test("A large file with few clips is not read whole")
  func fewClipsInALargeFile() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let size = try fill(store, clips: 50, titleBytes: 100_000)
    #expect(size > 50 * 8_192)
    #expect(try store.readAheadForFirstCount() == 0)
    #expect(try store.libraryStats().totalCopies == 50)
  }
}
