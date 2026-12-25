import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The Library's first look at a long history: read in the table's own order.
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
