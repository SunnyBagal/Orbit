@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Two threads can need the reserve's room at once: the limits keep it between their steps, and a delete
/// in the Library comes in between. The file may only be made again when nobody needs the room.
/// The disk images are small, so the reserve is there; single commits are refused with hardly any room left.
@Suite("The reserve while several need it", .serialized)
struct ReserveLoanTests {
  private func withStore(_ body: (ClipStore, [ItemID], RemovalInPartsTests.Disk, _ hasFile: () -> Bool, Clock) throws -> Void) throws {
    let image = try FullDiskTests.SmallDisk()
    try withExtendedLifetime(image) {
      let directory = image.url.appendingPathComponent("Orbit", isDirectory: true), clock = Clock()
      let store = try ClipStore(directory: directory), disk = RemovalInPartsTests.Disk(image)
      let ids = try (0..<200).map { try #require(try store.copyText("synthetic \($0)", clock: clock).itemID) }
      store.db.add(transactionObserver: disk, extent: .databaseLifetime)
      let hasFile = { FileManager.default.fileExists(atPath: directory.appendingPathComponent("orbit.sqlite-reserve").path) }
      #expect(hasFile(), "control: the disk is tight")
      try body(store, ids, disk, hasFile, clock)
    }
  }

  private func count(_ store: ClipStore) throws -> Int {
    try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") ?? -1 }
  }

  @Test("a delete between two steps of the limits doesn't take the room back")
  func deleteDuringLimits() throws {
    try withStore { store, ids, disk, hasFile, clock in
      try store.update(settings: { $0.historyLimit = 80 })
      var pass = ClipStore.LimitsPass()
      disk.fill { $0 == 1 }
      #expect(try store.stepLimits(&pass, now: clock.now))
      #expect(!hasFile(), "control: the limits have the room")

      try store.delete(ids[199])
      #expect(!hasFile(), "the limits still need it")
      while try store.stepLimits(&pass, now: clock.now) {}
      #expect(try count(store) == 80)
      #expect(hasFile(), "made again by the last one")
    }
  }

  @Test("the limits don't make the file again while a delete needs the room")
  func limitsDuringDelete() throws {
    try withStore { store, ids, disk, hasFile, _ in
      var seen: Bool?
      disk.fill { $0 == 1 }
      try store.removing({ _ in
        // What each pass over the limits does first, here on its own thread's behalf.
        store.reserve.keep()
        seen = hasFile()
        return []
      }) { try $0.execute(sql: "DELETE FROM item WHERE id = ?", arguments: [ids[0].rawValue]) }
      #expect(seen == false)
      #expect(try count(store) == 199)
      #expect(hasFile())
    }
  }

  @Test("while the room is lent a delete has the same result, error and Undo as without")
  func sameWhileLent() throws {
    try withStore { store, ids, disk, _, _ in
      let loan = store.reserve.borrow()
      let token = try store.stageDelete([ids[0]], asked: true)
      #expect(try store.undoStagedDelete(token: token) == [ids[0]])
      disk.fill { _ in true }
      do { try store.delete(ids[1]); Issue.record("it was refused") }
      catch { #expect((error as? DatabaseError)?.resultCode == .SQLITE_FULL) }
      #expect(try count(store) == 200, "nothing is half done")
      disk.free()
      let kept = try store.stageDelete([ids[0]], asked: true)
      try store.delete(ids[1])
      #expect(try store.undoStagedDelete(token: kept).isEmpty, "a plain delete ends the one before it")
      #expect(try count(store) == 198)
      loan.end()
    }
  }

  @Test("a pass over the limits that is given up halfway gives the room back")
  func abandonedPass() throws {
    try withStore { store, _, disk, hasFile, clock in
      try store.update(settings: { $0.historyLimit = 80 })
      do {
        var pass = ClipStore.LimitsPass()
        disk.fill { $0 == 1 }
        #expect(try store.stepLimits(&pass, now: clock.now))
        #expect(!hasFile(), "control: the pass has the room")
      }
      #expect(hasFile())
    }
  }
}
