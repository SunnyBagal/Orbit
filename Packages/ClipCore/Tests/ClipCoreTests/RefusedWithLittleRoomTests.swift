@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// A disk that refuses a write can still report more free room than the reserve's 16 MB. What removes
/// clips then needs the reserve all the same. Each test leaves about 40 MB on a small disk image and
/// has the first write refused, so nothing depends on when the system corrects its number.
@Suite("Removals refused with little room left", .serialized)
struct RefusedWithLittleRoomTests {
  private let image: FullDiskTests.SmallDisk, folder: URL, store: ClipStore, clock = Clock()
  private let disk = RemovalInPartsTests.Disk()

  init() throws {
    image = try FullDiskTests.SmallDisk()
    folder = image.url.appendingPathComponent("Orbit", isDirectory: true)
    store = try ClipStore(directory: folder)
    store.db.add(transactionObserver: disk, extent: .databaseLifetime)
  }

  private func add(_ count: Int) throws -> [ItemID] {
    try (0..<count).map { try #require(try store.copyText("synthetic \($0)", clock: clock).itemID) }
  }
  private func leaveLittle() throws {
    try image.leave(40)
    #expect(!store.reserve.isDiskFull, "control: more is free than the reserve holds")
    #expect(FileManager.default.fileExists(atPath: folder.path + "/" + DiskReserve.fileName), "control: the room is there")
  }

  @Test("a delete that is refused with little room left is done again with the reserve")
  func delete() throws {
    let ids = try add(3)
    try leaveLittle()
    disk.fill { $0 == 1 }
    #expect(throws: Never.self) { try store.delete(ids[0]) }
    #expect(try Set(store.allItems(.text).map(\.id)) == Set(ids[1...]))
  }

  @Test("a lower limit that is refused with little room left is done again with the reserve")
  func limits() throws {
    let ids = try add(3)
    try store.update(settings: { $0.historyLimit = 1 })
    try leaveLittle()
    disk.fill { $0 == 1 }
    #expect(throws: Never.self) { try store.enforceLimits(now: clock.now) }
    #expect(try store.allItems(.text).map(\.id) == [ids[2]])
  }

  @Test("Privacy: a log whose emptying fails with little room left is emptied with the reserve")
  func log() throws {
    let marker = "synthetic marker \(UUID())"
    _ = try store.copyText(marker, clock: clock)
    try leaveLittle()
    func logHoldsIt() -> Bool {
      (try? Data(contentsOf: folder.appendingPathComponent("orbit.sqlite-wal")))?.range(of: Data(marker.utf8)) != nil
    }
    #expect(logHoldsIt(), "control")
    // Ends the next emptying with an error, and only that one.
    store.db.interrupt()
    #expect(store.checkpointAfterRemoval())
    #expect(!logHoldsIt())
  }
}
