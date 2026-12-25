@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import os
import Testing

/// A full disk must not stop anyone from removing clips, or from opening the history. Each test fills a
/// small disk image of its own, never the Mac's disk. All content is made up.
/// One after the other, as each image takes 150 MB.
@Suite("Full disk", .serialized)
struct FullDiskTests {
  private struct DiskFailure: Error { let status: Int32 }

  private static func hdiutil(_ arguments: String...) throws {
    let run = Process()
    run.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    run.arguments = arguments
    run.standardOutput = FileHandle.nullDevice
    run.standardError = FileHandle.nullDevice
    try run.run()
    run.waitUntilExit()
    guard run.terminationStatus == 0 else { throw DiskFailure(status: run.terminationStatus) }
  }

  /// A disk image of 150 MB, there for as long as this object is.
  final class SmallDisk: Sendable {
    let url: URL
    private let folder: URL
    /// The run can end before the last object is gone, and an image would stay on the Mac.
    private static let mounted = OSAllocatedUnfairLock(initialState: Set<URL>())
    private static let atEnd: Void = { atexit { SmallDisk.mounted.withLock { $0 }.forEach { SmallDisk.remove($0) } } }()
    private static func remove(_ url: URL) {
      // All of it under the lock, so that the end of the run waits for it.
      mounted.withLock {
        guard $0.remove(url) != nil else { return }
        try? hdiutil("detach", "-force", url.path)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
      }
    }
    init() throws {
      folder = try makeTemporaryStoreDirectory()
      url = folder.appendingPathComponent("disk", isDirectory: true)
      let image = folder.appendingPathComponent("disk.dmg")
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      try hdiutil("create", "-size", "150m", "-fs", "APFS", "-volname", "ORBITFULL", image.path)
      try hdiutil("attach", "-nobrowse", "-noautoopen", "-mountpoint", url.path, image.path)
      _ = Self.atEnd
      Self.mounted.withLock { _ = $0.insert(url) }
    }
    /// Fills the disk, but for about `megabytes` that the system still reports as free.
    func leave(_ megabytes: Int) throws {
      let descriptor = open(url.appendingPathComponent("filler").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
      guard descriptor >= 0 else { throw DiskFailure(status: errno) }
      defer { _ = close(descriptor) }
      let block = Data(repeating: 0x41, count: 1 << 20)
      var disk = statfs()
      while statfs(url.path, &disk) == 0, Int(disk.f_bavail) * Int(disk.f_bsize) > megabytes << 20 {
        guard block.withUnsafeBytes({ write(descriptor, $0.baseAddress!, block.count) }) > 0 else { return }
        _ = fsync(descriptor)
      }
    }
    deinit { Self.remove(url) }
  }

  func withSmallDisk(_ body: (URL) throws -> Void) throws {
    let disk = try SmallDisk()
    try withExtendedLifetime(disk) { try body(disk.url) }
  }

  /// Letters without a pattern: words that repeat make a search index too small for these tests.
  private func madeUp(_ length: Int, seed: Int) -> String {
    let letters = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
    var state = UInt64(seed), text: [UInt8] = []
    text.reserveCapacity(length)
    for _ in 0..<length {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      text.append(letters[Int(state >> 59)])
    }
    return String(decoding: text, as: UTF8.self)
  }

  /// Writes a file until nothing more fits.
  private func fill(_ disk: URL) throws {
    let descriptor = open(disk.appendingPathComponent("filler").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
    guard descriptor >= 0 else { throw DiskFailure(status: errno) }
    defer { _ = close(descriptor) }
    for size in [1 << 20, 1 << 16, 1 << 12] {
      let block = Data(repeating: 0x41, count: size)
      while block.withUnsafeBytes({ write(descriptor, $0.baseAddress!, size) }) > 0 {}
      _ = fsync(descriptor)
    }
  }

  /// A history whose database is larger than anything Orbit could keep free for a removal.
  private func largeStore(_ directory: URL, _ clock: Clock) throws -> (ClipStore, [ItemID]) {
    let store = try ClipStore(directory: directory), ids = (0..<1_500).map { ItemID("clip \($0)") }
    // In one write: saved copy by copy this takes minutes.
    try store.db.write { db in
      for (n, id) in ids.enumerated() {
        let text = "clip \(n) " + madeUp(5_000, seed: n), at = clock.tick().1.timeIntervalSince1970
        try db.execute(sql: """
          INSERT INTO item (id, panel, title, firstCopiedAt, lastCopiedAt, contentHash) VALUES (?, 'text', ?, ?, ?, ?)
          """, arguments: [id.rawValue, String(text.prefix(100)), at, at, "hash \(n)"])
        try db.execute(sql: "INSERT INTO representation (itemId, ord, type, data) VALUES (?, 0, ?, ?)",
                       arguments: [id.rawValue, T.plainText, Data(text.utf8)])
        try SearchIndex.write(db, itemID: id.rawValue, text: text)
      }
    }
    _ = try store.db.writeWithoutTransaction { try $0.checkpoint(.truncate) }
    #expect(try store.diskUsage().databaseBytes > 20 << 20, "too small to show anything")
    return (store, ids)
  }

  private func count(_ store: ClipStore) throws -> Int {
    try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") ?? -1 }
  }

  @Test("on a full disk clips can be deleted one by one, with Undo, as secrets, and by Clear All")
  func deleteAndClear() throws {
    try withSmallDisk { disk in
      let directory = disk.appendingPathComponent("Orbit", isDirectory: true), clock = Clock()
      let (store, ids) = try largeStore(directory, clock)
      let marker = "synthetic marker \(UUID())"
      let large = try #require(try store.copyText(marker + String(repeating: " large", count: 35_000), clock: clock).itemID)
      let inline = try #require(try store.copyText(marker + " small", clock: clock).itemID)
      try store.pin(ids[9])

      try fill(disk)
      #expect(throws: (any Error).self) { try store.copyText(String(repeating: "a", count: 4_000_000), clock: clock) }
      #expect(throws: Never.self, "a clip with a file") { try store.delete(large) }
      try fill(disk)
      #expect(throws: Never.self, "a small clip") { try store.delete(inline) }
      #expect(!anyFile(under: directory, contains: Data(marker.utf8)))

      try fill(disk)
      #expect(throws: Never.self, "with Undo") {
        let token = try store.stageDelete([ids[0], ids[1]], asked: true)
        try fill(disk)
        try store.commitStagedDelete(token: token)
      }
      try fill(disk)
      store.removeSecret(ids[2])
      #expect(!store.hasUnfinishedRemovals, "a secret")
      #expect(try count(store) == 1_497)

      try fill(disk)
      #expect(throws: Never.self, "Clear History") { try store.clearHistory() }
      #expect(try store.allItems(.text).map(\.id) == [ids[9]], "only the pin stays")
      try fill(disk)
      #expect(throws: Never.self, "Clear All") { try store.clearAll() }
      #expect(try count(store) == 0)
      #expect(try !store.isSearchRebuildPending())
    }
  }

  @Test("on a full disk a lower limit, Delete Last Hour and a delete of many clips work")
  func manyAtOnce() throws {
    try withSmallDisk { disk in
      let clock = Clock()
      let (store, ids) = try largeStore(disk.appendingPathComponent("Orbit", isDirectory: true), clock)
      try fill(disk)
      #expect(throws: Never.self, "a lower limit") {
        try store.update(settings: { $0.historyLimit = 900 })
        let removed = try store.enforceLimits(now: clock.now)
        #expect(Set(removed) == Set(ids.prefix(600)))
      }
      #expect(try count(store) == 900)

      try fill(disk)
      #expect(throws: Never.self, "many clips") { try store.delete(Array(ids[600..<1_200])) }
      #expect(try count(store) == 300)

      try fill(disk)
      #expect(throws: Never.self, "Delete Last Hour") { try store.deleteLastHour(endingAt: clock.now) }
      #expect(try count(store) == 0)
    }
  }

  @Test("a delete works whose first try takes the last room itself")
  func firstTryFillsTheDisk() throws {
    let disk = try SmallDisk(), clock = Clock()
    let (store, _) = try largeStore(disk.url.appendingPathComponent("Orbit", isDirectory: true), clock)
    try disk.leave(24)
    #expect(!store.reserve.isDiskFull, "control: there is room before it")
    #expect(throws: Never.self) { try store.clearAll() }
    #expect(try count(store) == 0)
    withExtendedLifetime(disk) {}
  }

  @Test("a delete works whose first try takes the room that the limits had borrowed")
  func firstTryTakesTheLoan() throws {
    try withSmallDisk { disk in
      let clock = Clock()
      let (store, ids) = try largeStore(disk.appendingPathComponent("Orbit", isDirectory: true), clock)
      try store.update(settings: { $0.historyLimit = 1_400 })
      try fill(disk)
      var pass = ClipStore.LimitsPass()
      #expect(try store.stepLimits(&pass, now: clock.now))
      #expect(!store.reserve.isDiskFull, "control: the limits have the room")
      #expect(throws: Never.self) { try store.delete(Array(ids[200...])) }
      #expect(try count(store) == 200)
      #expect(throws: Never.self) { while try store.stepLimits(&pass, now: clock.now) {} }
      #expect(try count(store) == 200, "now below the limit")
    }
  }

  @Test("a delete of many clips on a full disk leaves none of their files")
  func filesGoToo() throws {
    try withSmallDisk { disk in
      let directory = disk.appendingPathComponent("Orbit", isDirectory: true), clock = Clock()
      let store = try ClipStore(directory: directory)
      let ids = try (0..<200).map { n in
        try #require(try store.copyText("file \(n) " + madeUp(9_000, seed: n), clock: clock).itemID)
      }
      try fill(disk)
      #expect(throws: Never.self) { try store.delete(Array(ids.dropLast())) }
      #expect(try count(store) == 1)
      #expect(filesUnder(directory).filter { $0.lastPathComponent.count == 64 }.count == 1)
    }
  }

  @Test("a closed history opens again on a full disk")
  func openAgain() throws {
    try withSmallDisk { disk in
      let directory = disk.appendingPathComponent("Orbit", isDirectory: true), clock = Clock()
      do {
        let store = try ClipStore(directory: directory)
        for n in 0..<200 { _ = try store.copyText("clip \(n)", clock: clock) }
      }
      for _ in 0..<2 {
        try fill(disk)
        var opened = -1
        #expect(throws: Never.self) { opened = try count(ClipStore(directory: directory)) }
        #expect(opened == 200)
      }
    }
  }

  @Test("a history that can't open because the disk is full says so")
  func namesTheCause() throws {
    try withSmallDisk { disk in
      let directory = disk.appendingPathComponent("Orbit", isDirectory: true)
      do { _ = try ClipStore(directory: directory).copyText("one", clock: Clock()) }
      // As in a history from before Orbit kept some room.
      try? FileManager.default.removeItem(at: directory.appendingPathComponent("orbit.sqlite-reserve"))
      try fill(disk)
      do {
        _ = try ClipStore(directory: directory)
        Issue.record("the disk wasn't full")
      } catch {
        #expect(StorageFailure(error) == .diskFull)
      }
    }
  }
}
