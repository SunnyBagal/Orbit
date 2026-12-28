import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// Lists read a limited number of pins. A pin past that can still be moved, into the part that is shown.
@Suite("Moving a pin among very many")
struct ManyPinsMoveTests {
  @Test("The last of 501 pins moves up into the list, and the others keep their order")
  func lastPinMovesUp() throws {
    let store = try freshStore(), count = SearchIndex.pinLimit + 1
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let ids = (1...count).map { String(format: "synthetic-%04d", $0) }
    try store.db.write { db in
      for (index, id) in ids.enumerated() {
        try db.execute(sql: """
          INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, contentHash, pinOrder) VALUES (?, 'text', ?, ?, ?, ?, ?)
          """, arguments: [id, id, index, index, "hash \(index)", index + 1])
      }
    }
    #expect(try store.pins(.text).last?.id.rawValue == ids[count - 2])
    try store.movePin(ItemID(ids[count - 1]), by: -1)
    let shown = try store.pins(.text).map(\.id.rawValue)
    #expect(shown == ids.dropLast(2) + [ids[count - 1]])
  }
}
