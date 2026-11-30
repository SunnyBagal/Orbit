import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Storage, at-rest privacy and retention")
struct StorageAndRetentionTests {
  let clock = Clock()

  @Test("F026 large representations are content-addressed blob files: SHA-256 name, no extension, 0600, shared by identical content")
  func blobStore() throws {
    let store = try freshStore()
    let payload = Synthetic.bytes(count: 100_000, seed: 1)
    _ = try store.copy([(T.plainText, .text("one")), ("com.example.blob", .bytes(payload))], clock: clock)
    _ = try store.copy([(T.plainText, .text("two")), ("com.example.blob", .bytes(payload))], clock: clock)
    let blobs = filesUnder(store.directory).filter { (try? Data(contentsOf: $0)) == payload }
    #expect(blobs.count == 1, "identical content is stored once")
    let blob = try #require(blobs.first)
    #expect(blob.pathExtension.isEmpty)
    #expect(blob.lastPathComponent.count == 64 && blob.lastPathComponent.allSatisfy(\.isHexDigit))
    let perms = try FileManager.default.attributesOfItem(atPath: blob.path)[.posixPermissions] as? Int
    #expect(perms == 0o600)
    #expect(try store.diskUsage().blobFileCount == 1)
  }

  @Test("F027 data folder: 0700, .metadata_never_index, excluded from Time Machine by default")
  func dataFolderAtRest() throws {
    let store = try freshStore()
    _ = try store.copyText("hello", clock: clock)
    let perms = try FileManager.default.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int
    #expect(perms == 0o700)
    #expect(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(".metadata_never_index").path))
    let values = try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
    #expect(values.isExcludedFromBackup == true)
    for file in filesUnder(store.directory) where file.lastPathComponent != ".metadata_never_index" {
      let p = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
      #expect(p == 0o600, "\(file.lastPathComponent)")
    }
  }

  @Test("F028 SQLite: auto_vacuum incremental from the first migration, secure_delete on")
  func pragmas() throws {
    let store = try freshStore()
    #expect(try store.pragma("auto_vacuum") == "2", "2 = INCREMENTAL")
    #expect(try store.pragma("secure_delete") == "1")
  }

  @Test("F028 deleted text isn't left readable in the database file")
  func secureDeleteOverwrites() throws {
    let store = try freshStore()
    let marker = "synthetic-erase-me-\(UUID().uuidString)"
    let id = try #require(try store.copyText(marker, clock: clock).itemID)
    try store.delete(id)
    _ = try store.evict()
    #expect(!anyFile(under: store.directory, contains: Data(marker.utf8)))
  }

  @Test("F029 count limit applies to unpinned items only")
  func countLimit() throws {
    var settings = Settings()
    settings.historyLimit = 100
    let store = try freshStore(settings)
    let pinned = try #require(try store.copyText("keep me", clock: clock).itemID)
    try store.pin(pinned)
    for i in 0..<150 { _ = try store.copyText("item \(i)", clock: clock) }
    _ = try store.evict()
    let unpinned = try store.allItems(.text).filter { !$0.isPinned }
    #expect(unpinned.count == 100)
    #expect(unpinned.first?.title.contains("item 149") == true)
    #expect(try store.pins(.text).map(\.id) == [pinned])
  }

  @Test("F030 / B13 disk budget counts DB + WAL + blobs; evicts oldest unpinned; no orphans; pins untouched")
  func diskBudget() throws {
    var settings = Settings()
    settings.diskBudgetBytes = 20_000_000
    let store = try freshStore(settings)
    let pinned = try #require(try store.copy([(T.png, .bytes(Synthetic.image(width: 1200, height: 1200, format: .png, seed: 999)))], clock: clock).0.itemID)
    try store.pin(pinned)
    var ids: [ItemID] = []
    for i in 0..<30 {
      let payload = Synthetic.bytes(count: 1_000_000, seed: UInt64(i))
      ids.append(try #require(try store.copy([(T.plainText, .text("blob \(i)")), ("com.example.big", .bytes(payload))], clock: clock).0.itemID))
    }
    let report = try store.evict()
    #expect(report.usageAfter.totalBytes <= 20_000_000)
    #expect(report.usageAfter.orphanBlobCount == 0)
    #expect(report.evictedItems.first == ids.first, "oldest unpinned first")
    #expect(!report.evictedItems.contains(pinned))
    #expect(try store.summary(pinned).isPinned)
    let usage = try store.diskUsage()
    #expect(usage.totalBytes == usage.databaseBytes + usage.walBytes + usage.blobBytes)
  }

  @Test("F031 optional age limit evicts older unpinned items")
  func ageLimit() throws {
    var settings = Settings()
    settings.ageLimit = 7 * 24 * 3600
    let store = try freshStore(settings)
    let old = try #require(try store.copyText("old", clock: clock).itemID)
    _ = clock.tick(seconds: 8 * 24 * 3600)
    let fresh = try #require(try store.copyText("fresh", clock: clock).itemID)
    let report = try store.evict(now: clock.now)
    #expect(report.evictedItems == [old])
    #expect(try store.summary(fresh).id == fresh)
  }

  @Test("F032 orphan blob files are swept")
  func orphanSweep() throws {
    let store = try freshStore()
    _ = try store.copy([(T.plainText, .text("x")), ("com.example.blob", .bytes(Synthetic.bytes(count: 50_000, seed: 1)))], clock: clock)
    let blob = try #require(filesUnder(store.directory).first { $0.lastPathComponent.count == 64 })
    let orphan = blob.deletingLastPathComponent().appendingPathComponent(String(repeating: "a", count: 64))
    try Data("orphan".utf8).write(to: orphan)
    #expect(try store.sweepOrphans() == 1)
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
    #expect(FileManager.default.fileExists(atPath: blob.path))
  }

  @Test("F033 clear history keeps pins; clear all removes everything")
  func clearing() throws {
    let store = try freshStore()
    let pinned = try #require(try store.copyText("pinned", clock: clock).itemID)
    try store.pin(pinned)
    _ = try store.copyText("loose", clock: clock)
    try store.clearHistory()
    #expect(try store.allItems(.text).map(\.id) == [pinned])
    try store.clearAll()
    #expect(try store.allItems(.text).isEmpty)
    #expect(try store.diskUsage().blobFileCount == 0)
  }
}
