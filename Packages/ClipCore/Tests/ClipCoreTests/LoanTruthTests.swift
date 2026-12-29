@testable import ClipCore
import ClipCoreTestSupport
import Darwin
import Foundation
import GRDB
import Testing

/// Trial only (T593), never merged: why ReserveLoanTests' "while the room is lent" is refused now and then.
/// The same steps, each with its name and the free bytes before and after. Prints sizes, times and error codes, no content.
@Suite("T593 a full disk while the room is lent", .serialized)
struct LoanTruthTests {
  enum Way: String, CaseIterable {
    case asTheTest = "lent, filled at once"
    case rested = "lent, 6 s, filled"
    case notLent = "filled, not lent"
  }

  private static func free(_ url: URL) -> Int {
    var disk = statfs()
    return statfs(url.path, &disk) == 0 ? Int(disk.f_bavail) * Int(disk.f_bsize) >> 10 : -1
  }

  /// `SmallDisk.leave`, step by step the same, and how it ended.
  private static func leave(_ megabytes: Int, on url: URL) -> String {
    let descriptor = open(url.appendingPathComponent("filler").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard descriptor >= 0 else { return "filler not opened \(errno)" }
    defer { _ = close(descriptor) }
    let block = Data(repeating: 0x41, count: 1 << 20)
    var steps: [String] = [], end = "limit", unsynced = 0, short = 0
    while free(url) > megabytes << 10 {
      let was = free(url), wrote = block.withUnsafeBytes { write(descriptor, $0.baseAddress!, block.count) }, code = errno
      guard wrote > 0 else { steps.append("\(was)"); end = "write refused \(code)"; break }
      if wrote < block.count { short += 1 }
      if fsync(descriptor) != 0 { unsynced += 1 }
      steps.append("\(was)")
    }
    var info = stat()
    _ = fstat(descriptor, &info)
    var later: [Int] = []
    for _ in 0..<4 { later.append(free(url)); usleep(20_000) }
    return "ended by \(end), \(steps.count) steps, short \(short), fsync failed \(unsynced), filler \(info.st_size >> 10) K, on disk \(info.st_blocks / 2) K, "
      + "first \(steps.prefix(3)), last \(steps.suffix(8)), then \(later)"
  }

  @Test("each step", arguments: 0..<4, Way.allCases)
  func steps(_ round: Int, _ way: Way) throws {
    let image = try FullDiskTests.SmallDisk()
    try withExtendedLifetime(image) {
      let folder = image.url.appendingPathComponent("Orbit", isDirectory: true), clock = Clock(), name = "T593 \(round) \(way.rawValue)"
      let store = try ClipStore(directory: folder), disk = RemovalInPartsTests.Disk()
      let ids = try (0..<200).map { try #require(try store.copyText("synthetic \($0)", clock: clock).itemID) }
      store.db.add(transactionObserver: disk, extent: .databaseLifetime)
      func free() -> Int { Self.free(image.url) }
      func code(_ error: any Error) -> String { "\((error as? DatabaseError)?.extendedResultCode.rawValue ?? -1)" }
      /// One step of the test. If the disk itself refuses it, the same again until it goes, with the filler as it is.
      func step(_ what: String, retries: Bool = true, _ work: () throws -> Void) {
        let was = free(), start = Date()
        do { try work(); print("\(name) | \(what) | ok | free \(was) K, \(free()) K | \(Int(Date().timeIntervalSince(start) * 1_000)) ms"); return }
        catch { print("\(name) | \(what) | REFUSED \(code(error)) | free \(was) K, \(free()) K") }
        guard retries else { return }
        while Date().timeIntervalSince(start) < 8 {
          usleep(100_000)
          if (try? work()) != nil {
            print("\(name) | \(what) | went later, nothing was freed | \(Int(Date().timeIntervalSince(start) * 1_000)) ms | free \(free()) K")
            return
          }
        }
        _ = truncate(image.url.appendingPathComponent("filler").path, 0)
        let freed = Date()
        while Date().timeIntervalSince(freed) < 8 {
          if (try? work()) != nil {
            print("\(name) | \(what) | went only without the filler | \(Int(Date().timeIntervalSince(freed) * 1_000)) ms after | free \(free()) K")
            return
          }
          usleep(100_000)
        }
        print("\(name) | \(what) | never went | free \(free()) K")
      }

      print("\(name) | start | free \(free()) K, reserve \((try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(DiskReserve.fileName).path)[.size] as? Int).flatMap { $0 }.map { $0 >> 10 } ?? 0) K")
      let loan = way == .notLent ? nil : store.reserve.borrow()
      print("\(name) | lent | free \(free()) K")
      var token = 0
      step("stage") { token = try store.stageDelete([ids[0]], asked: true) }
      step("undo") { _ = try store.undoStagedDelete(token: token) }
      if way == .rested { sleep(6) }
      print("\(name) | fill | \(Self.leave(11, on: image.url))")
      disk.fill { _ in true }
      step("the planted refusal", retries: false) { try store.delete(ids[1]) }
      disk.free()
      step("stage again") { token = try store.stageDelete([ids[0]], asked: true) }
      step("delete") { try store.delete(ids[1]) }
      step("undo again") { _ = try store.undoStagedDelete(token: token) }
      loan?.end()
    }
  }
}
