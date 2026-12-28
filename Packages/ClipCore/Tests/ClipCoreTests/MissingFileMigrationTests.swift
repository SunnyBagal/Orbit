import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// A history from before the search index, restored without one of its files. All content is made up.
@Suite("Upgrading a history with a missing file")
struct MissingFileMigrationTests {
  /// Takes a store back to what the schema was before the search index.
  private func takeBack(_ directory: URL) throws {
    let queue = try DatabaseQueue(path: directory.appendingPathComponent("orbit.sqlite").path)
    try queue.write { db in
      try db.execute(sql: """
        DROP TRIGGER item_search_delete;
        DROP TABLE item_fts;
        DROP TABLE item_search;
        DROP INDEX item_pins;
        DROP INDEX item_newest_unpinned;
        DELETE FROM grdb_migrations WHERE identifier IN ('v5-search', 'v6-pin-indexes');
        """)
    }
    try queue.close()
  }

  @Test("the other clips open and are found, and the one without its file still has its row", arguments: [false, true])
  func opens(_ isMissing: Bool) throws {
    let directory = try makeTemporaryStoreDirectory(), clock = Clock()
    defer { try? FileManager.default.removeItem(at: directory) }
    var ids: [ItemID] = [], hash = ""
    do {
      let store = try ClipStore(directory: directory)
      for name in ["apricot", "walnut", "cherry"] {
        ids.append(try #require(try store.copyText("\(name) " + Synthetic.text(length: 20_000, seed: 7), clock: clock).itemID))
      }
      ids.append(try #require(try store.copyText("small almond", clock: clock).itemID))
      hash = try #require(try store.db.read {
        try String.fetchOne($0, sql: "SELECT blobHash FROM representation WHERE itemId = ?", arguments: [ids[1].rawValue])
      })
    }
    try takeBack(directory)
    let file = directory.appendingPathComponent("blobs").appendingPathComponent(hash)
    if isMissing { try FileManager.default.removeItem(at: file) }

    let store = try ClipStore(directory: directory)
    #expect(try store.allItems(.text).map(\.id) == ids.reversed())
    for (name, id) in zip(["apricot", "walnut", "cherry", "almond"], ids) {
      #expect(try store.search(name, in: .text).unpinned.items.map(\.id) == [id], "\(name) is found")
    }
    #expect(throws: Never.self) { try store.writePlan(for: ids[0], mode: .normal) }
    if isMissing {
      #expect(throws: (any Error).self, "as with any missing file") { try store.writePlan(for: ids[1], mode: .normal) }
    }
  }

  @Test("a clip with only rich text whose file is missing is found by the title that its row shows")
  func richText() throws {
    let directory = try makeTemporaryStoreDirectory(), clock = Clock()
    defer { try? FileManager.default.removeItem(at: directory) }
    var id: ItemID?, title = ""
    do {
      let store = try ClipStore(directory: directory), rtf = Data("{\\rtf1 synthetic \(Synthetic.text(length: 20_000, seed: 9))}".utf8)
      id = try store.copy([(T.rtf, .bytes(rtf))], clock: clock).0.itemID
      title = try #require(try store.allItems(.text).first).title
    }
    try takeBack(directory)
    for file in filesUnder(directory) where file.lastPathComponent.count == 64 { try FileManager.default.removeItem(at: file) }
    let store = try ClipStore(directory: directory)
    #expect(title.count > 3)
    #expect(try store.search(title, in: .text).unpinned.items.map(\.id) == [try #require(id)])
  }
}
