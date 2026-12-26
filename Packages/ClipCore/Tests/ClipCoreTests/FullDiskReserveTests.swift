@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// The room Orbit keeps for a full disk must still be enough after it was used many times. All content is made up.
@Suite("Full disk, again and again", .serialized)
struct FullDiskReserveTests {
  private func madeUp(_ length: Int, seed: Int) -> String {
    let letters = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
    var state = UInt64(seed)
    return String(decoding: (0..<length).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return letters[Int(state >> 59)]
    }, as: UTF8.self)
  }

  /// Another program that takes all the room there is.
  private func fill(_ disk: URL) throws {
    let descriptor = open(disk.appendingPathComponent("filler").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    try #require(descriptor >= 0)
    defer { _ = close(descriptor) }
    for size in [1 << 20, 1 << 16, 1 << 12] {
      let block = Data(repeating: 0x41, count: size)
      while block.withUnsafeBytes({ write(descriptor, $0.baseAddress!, size) }) > 0 {}
      _ = fsync(descriptor)
    }
  }

  private func largeStore(_ directory: URL, _ clock: Clock) throws -> (ClipStore, [ItemID]) {
    let store = try ClipStore(directory: directory), ids = (0..<1_500).map { ItemID("clip \($0)") }
    try store.db.write { db in
      for (n, id) in ids.enumerated() {
        let text = "clip \(n) " + madeUp(5_000, seed: n), at = clock.tick().1.timeIntervalSince1970
        try db.execute(sql: """
          INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, contentHash) VALUES (?, 'text', ?, ?, ?, ?)
          """, arguments: [id.rawValue, String(text.prefix(100)), at, at, "hash \(n)"])
        try db.execute(sql: "INSERT INTO representation (itemId, ord, type, data) VALUES (?, 0, ?, ?)",
                       arguments: [id.rawValue, "public.utf8-plain-text", Data(text.utf8)])
        try SearchIndex.write(db, itemID: id.rawValue, text: text)
      }
    }
    _ = try store.db.writeWithoutTransaction { try $0.checkpoint(.truncate) }
    return (store, ids)
  }

  private func size(_ name: String, _ directory: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: directory.path + "/" + name)[.size] as? Int) ?? 0
  }

  @Test("the room is as large after it was lent many times, though others take all the rest")
  func reserveStaysLarge() throws {
    try FullDiskTests().withSmallDisk { disk in
      let reserve = DiskReserve(directory: disk)
      reserve.keep()
      #expect(size(DiskReserve.fileName, disk) == DiskReserve.size, "control")
      var sizes: [Int] = []
      for _ in 0..<12 {
        try fill(disk)
        let loan = reserve.borrow()
        #expect(size(DiskReserve.fileName, disk) == 0, "control: it is lent")
        loan.end()
        sizes.append(size(DiskReserve.fileName, disk))
      }
      #expect(sizes.allSatisfy { $0 > DiskReserve.size - 1 << 20 }, "\(sizes.map { $0 >> 10 }) K")
    }
  }

  @Test("Clear works after many single deletes on a full disk", arguments: [6, 24])
  func clearAfterManyDeletes(_ deletes: Int) throws {
    try FullDiskTests().withSmallDisk { disk in
      let (store, ids) = try largeStore(disk.appendingPathComponent("Orbit", isDirectory: true), Clock())
      for id in ids.prefix(deletes) {
        try fill(disk)
        try store.delete(id)
      }
      try fill(disk)
      #expect(throws: Never.self) { try store.clearHistory() }
      #expect(try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") } == 0)
    }
  }
}
