@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Trial only (T580), never merged: two questions about a full disk that the frozen tests leave open. Prints sizes and times, no content.
@Suite("T580 what a full disk does", .serialized)
struct DiskTruthTests {
  private func free(_ url: URL) -> Int {
    var disk = statfs()
    return statfs(url.path, &disk) == 0 ? Int(disk.f_bavail) * Int(disk.f_bsize) >> 10 : -1
  }
  private func fill(_ url: URL) {
    let descriptor = open(url.appendingPathComponent("filler").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    defer { _ = close(descriptor) }
    for size in [1 << 20, 1 << 16, 1 << 12] {
      let block = Data(repeating: 0x41, count: size)
      while block.withUnsafeBytes({ write(descriptor, $0.baseAddress!, size) }) > 0 {}
      _ = fsync(descriptor)
    }
  }
  private func madeUp(_ length: Int, seed: Int) -> String {
    let letters = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
    var state = UInt64(seed)
    return String(decoding: (0..<length).map { _ in
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return letters[Int(state >> 59)]
    }, as: UTF8.self)
  }

  /// Size, frame of the marker's last place, and the two numbers that change when the log starts from its beginning again.
  private func log(_ folder: URL, _ marker: String) -> String {
    guard let log = try? Data(contentsOf: folder.appendingPathComponent("orbit.sqlite-wal")) else { return "no log" }
    guard log.count > 32 else { return "log empty" }
    let place = log.range(of: Data(marker.utf8), options: .backwards).map { "\(($0.lowerBound - 32) / 4120)" } ?? "GONE"
    // Frames of the present turn carry the header's salt.
    let salt = log[16..<24]
    var used = 0
    while 32 + (used + 1) * 4120 <= log.count, log[(32 + used * 4120 + 8)..<(32 + used * 4120 + 16)].elementsEqual(salt) { used += 1 }
    return "log \(log.count >> 10) K, frames \((log.count - 32) / 4120), in this turn \(used), turn \(salt.map { String(format: "%02x", $0) }.joined()), marker at \(place)"
  }

  /// As in FullDiskTests: "couldn't be emptied" (reader false) and "another connection reads" (reader true).
  @Test("where the marker goes", arguments: 0..<3, [false, true])
  func marker(_ round: Int, _ hasReader: Bool) throws {
    try FullDiskTests().withSmallDisk { disk in
      let folder = disk.appendingPathComponent("Orbit", isDirectory: true), clock = Clock(), marker = "synthetic marker \(UUID())"
      let store = try ClipStore(directory: folder)
      for n in 0..<50 { _ = try store.copyText("clip \(n) " + madeUp(2_000, seed: n), clock: clock) }
      let id = try #require(try store.copyText(marker, clock: clock).itemID)
      try store.db.writeWithoutTransaction { _ = try $0.checkpoint(.passive) }
      var reading = Configuration()
      reading.allowsUnsafeTransactions = true // the reader stays open while the delete runs
      let other = try DatabaseQueue(path: folder.appendingPathComponent("orbit.sqlite").path, configuration: reading)
      if !hasReader { try FileManager.default.moveItem(at: folder.appendingPathComponent(DiskReserve.fileName), to: disk.appendingPathComponent("aside")) }
      fill(disk)
      let before = log(folder, marker), was = free(disk)
      if hasReader { try other.inDatabase { try $0.execute(sql: "BEGIN; SELECT COUNT(*) FROM item") } }
      var failure = "none"
      do { try store.delete(id) } catch { failure = "\((error as? DatabaseError)?.extendedResultCode.rawValue ?? -1)" }
      let after = log(folder, marker), now = free(disk)
      if hasReader { try other.inDatabase { try $0.execute(sql: "COMMIT") } }
      print("T580 marker | reader \(hasReader) | free \(was) K, \(now) K | delete's error \(failure) | before: \(before) | after: \(after)")
    }
  }

  /// What a person waits for, or is refused, when the reserve's room comes late.
  @Test("how long a delete takes on a full disk", arguments: 0..<2)
  func late(_ round: Int) throws {
    try FullDiskTests().withSmallDisk { disk in
      let folder = disk.appendingPathComponent("Orbit", isDirectory: true), clock = Clock()
      let store = try ClipStore(directory: folder)
      var ids: [ItemID] = []
      for n in 0..<200 { ids.append(try #require(try store.copyText("clip \(n) " + madeUp(5_000, seed: n), clock: clock).itemID)) }
      func timed(_ name: String, _ work: () throws -> Void) {
        fill(disk)
        let was = free(disk), start = Date()
        var end = "done"
        do { try work() } catch { end = "REFUSED \((error as? DatabaseError)?.extendedResultCode.rawValue ?? -1)" }
        print("T580 late | \(name) | free before \(was) K | \(end) after \(Int(Date().timeIntervalSince(start) * 1000)) ms")
      }
      for n in 0..<8 { timed("one clip") { try store.delete(ids[n]) } }
      timed("Undo ran out") { try store.commitStagedDelete(token: store.stageDelete([ids[8]], asked: true)) }
      timed("100 clips") { try store.delete(Array(ids[10..<110])) }
      timed("Clear All") { try store.clearAll() }

      // The bare room: how often it is refused, and how long a write that works takes.
      for size in [1 << 16, 1 << 20, 8 << 20] {
        fill(disk)
        let loan = store.reserve.borrow(), start = Date(), test = disk.appendingPathComponent("test").path
        var refused = 0, took = -1
        while took < 0, Date().timeIntervalSince(start) < 10 {
          let descriptor = open(test, O_WRONLY | O_CREAT | O_TRUNC, 0o600), block = Data(repeating: 0x42, count: size), one = Date()
          if descriptor >= 0, block.withUnsafeBytes({ write(descriptor, $0.baseAddress!, size) }) == size, fsync(descriptor) == 0 {
            took = Int(Date().timeIntervalSince(one) * 1000)
          } else { refused += 1 }
          if descriptor >= 0 { _ = close(descriptor) }
          unlink(test)
          if took < 0 { usleep(20_000) }
        }
        print("T580 late | bare \(size >> 10) K | refused \(refused) times, the one that worked took \(took) ms | in all \(Int(Date().timeIntervalSince(start) * 1000)) ms")
        loan.end()
      }
    }
  }
}
