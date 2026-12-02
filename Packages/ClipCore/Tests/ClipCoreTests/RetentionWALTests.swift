import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Retention and live WAL erasure")
struct RetentionWALTests {
  @Test("Clearing history erases its text while keeping pinned content and shared blobs")
  func clearHistoryTruncatesWAL() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    defer { withExtendedLifetime(store) {} }
    let clock = Clock()
    let shared = Synthetic.bytes(count: 8_192, seed: 41)
    let marker = "Synthetic clear history \(UUID())"
    let pin = try #require(try store.copy([
      (T.plainText, .text("synthetic retained pin")), ("com.example.shared", .bytes(shared)),
    ], clock: clock).0.itemID)
    try store.pin(pin)
    let removed = try #require(try store.copy([
      (T.plainText, .text(marker)), ("com.example.shared", .bytes(shared)),
      ("com.example.removed", .bytes(Synthetic.bytes(count: 8_192, seed: 42))),
    ], clock: clock).0.itemID)
    try requireMarkerInWAL(marker, directory: directory)

    try store.clearHistory()
    #expect(throws: ClipCoreError.unknownItem(removed)) { try store.summary(removed) }
    #expect(try store.summary(pin).isPinned)
    #expect(try store.diskUsage().blobFileCount == 1)
    try expectErased(marker, directory: directory)
  }

  @Test("Clearing all erases pinned text and its blob")
  func clearAllTruncatesWAL() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    defer { withExtendedLifetime(store) {} }
    let marker = "Synthetic clear all \(UUID())"
    let id = try #require(try store.copy([
      (T.plainText, .text(marker)),
      ("com.example.blob", .bytes(Synthetic.bytes(count: 8_192, seed: 50))),
    ], clock: Clock()).0.itemID)
    try store.pin(id)
    try requireMarkerInWAL(marker, directory: directory)

    try store.clearAll()
    #expect(throws: ClipCoreError.unknownItem(id)) { try store.summary(id) }
    #expect(try store.diskUsage().blobFileCount == 0)
    try expectErased(marker, directory: directory)
  }

  @Test("Eviction erases the oldest unpinned text while the WAL connection stays open")
  func evictionTruncatesWAL() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var settings = Settings()
    settings.historyLimit = 1
    let store = try ClipStore(directory: directory, settings: settings)
    defer { withExtendedLifetime(store) {} }
    let clock = Clock()
    let pin = try #require(try store.copyText("synthetic kept pin", clock: clock).itemID)
    try store.pin(pin)
    let marker = "Synthetic evicted copy \(UUID())"
    let older = try #require(try store.copyText(marker, clock: clock).itemID)
    let newest = try #require(try store.copyText("synthetic newest copy", clock: clock).itemID)
    try requireMarkerInWAL(marker, directory: directory)

    let report = try store.evict(now: clock.now)
    #expect(report.evictedItems == [older])
    #expect(try store.summary(newest).id == newest)
    #expect(try store.summary(pin).isPinned)
    try expectErased(marker, directory: directory)
  }

  @Test("Disk eviction reclaims WAL space before removing history")
  func diskBudgetReclaimsWALFirst() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    let clock = Clock()
    let retained = try #require(try store.copyText("synthetic retained copy", clock: clock).itemID)
    let temporary = try #require(try store.copyText("synthetic temporary copy", clock: clock).itemID)
    try store.delete(temporary)
    var settings = store.settings
    settings.diskBudgetBytes = try store.diskUsage().totalBytes
    store.update(settings: settings)
    _ = try store.copyText("synthetic retained copy", clock: clock)
    let before = try store.diskUsage()
    try #require(before.totalBytes > settings.diskBudgetBytes)

    let report = try store.evict(now: clock.now)
    #expect(report.evictedItems.isEmpty)
    #expect(report.usageAfter.totalBytes <= settings.diskBudgetBytes)
    #expect(try store.summary(retained).id == retained)
  }

  @Test("Opening a store sweeps unreferenced payloads and thumbnails")
  func launchSweep() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let id: ItemID
    do {
      let store = try ClipStore(directory: directory)
      id = try #require(try store.copy([
        (T.plainText, .text("synthetic reopened item")),
        ("com.example.blob", .bytes(Synthetic.bytes(count: 8_192, seed: 62))),
      ], clock: Clock()).0.itemID)
    }
    let hash = String(repeating: "b", count: 64)
    let orphan = directory.appendingPathComponent("blobs").appendingPathComponent(hash)
    let preview = directory.appendingPathComponent("thumbnails").appendingPathComponent(hash)
    try Data([1]).write(to: orphan)
    try Data([2]).write(to: preview)

    let reopened = try ClipStore(directory: directory)
    #expect(try reopened.summary(id).id == id)
    #expect(try reopened.diskUsage().blobFileCount == 1)
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
    #expect(!FileManager.default.fileExists(atPath: preview.path))
  }

  private func requireMarkerInWAL(_ marker: String, directory: URL) throws {
    let wal = try Data(contentsOf: directory.appendingPathComponent("orbit.sqlite-wal"))
    let present = wal.range(of: Data(marker.utf8)) != nil
    try #require(present, "The synthetic erasure marker must start in the live WAL")
  }

  private func expectErased(_ marker: String, directory: URL) throws {
    let needle = Data(marker.utf8)
    for name in ["orbit.sqlite", "orbit.sqlite-wal"] {
      let file = directory.appendingPathComponent(name)
      let present = try Data(contentsOf: file).range(of: needle) != nil
      #expect(!present, "\(name) retained the synthetic marker")
    }
  }
}
