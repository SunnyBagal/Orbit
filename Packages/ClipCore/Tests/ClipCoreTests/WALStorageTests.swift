@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

@Suite("WAL commit and erasure policy")
struct WALStorageTests {
  @Test("The writer uses WAL and NORMAL sync with secure deletion enabled")
  func connectionPolicy() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let queue = try Schema.makeQueue(at: directory.appendingPathComponent("orbit.sqlite"),
                                     blobs: BlobStore(directory: directory))
    try queue.read { db in
      let mode = try String.fetchOne(db, sql: "PRAGMA journal_mode")
      let synchronous = try Int.fetchOne(db, sql: "PRAGMA synchronous")
      let secureDelete = try Int.fetchOne(db, sql: "PRAGMA secure_delete")
      let autoVacuum = try Int.fetchOne(db, sql: "PRAGMA auto_vacuum")
      #expect(mode == "wal")
      #expect(synchronous == 1)
      #expect(secureDelete == 1)
      #expect(autoVacuum == 2)
    }
  }

  @Test("The database and both WAL sidecars are owner-only on first open")
  func sidecarsArePrivate() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appendingPathComponent("orbit.sqlite")
    // Exercise a pre-existing database file with permissive mode before SQLite can open it.
    try Data().write(to: database)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database.path)
    let store = try ClipStore(directory: directory)
    defer { withExtendedLifetime(store) {} }
    _ = try store.copyText("synthetic mode fixture", clock: Clock())

    for name in ["orbit.sqlite", "orbit.sqlite-wal", "orbit.sqlite-shm"] {
      let file = directory.appendingPathComponent(name)
      let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
      #expect(attrs[.posixPermissions] as? Int == 0o600, "\(name) must stay private")
    }
  }

  @Test("Deleting a copy erases its text from the database and WAL while the store stays open")
  func deleteTruncatesWAL() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    defer { withExtendedLifetime(store) {} }
    let marker = "Synthetic WAL delete \(UUID())"
    let id = try #require(try store.copyText(marker, clock: Clock()).itemID)
    try requireMarkerInWAL(marker, in: directory)

    try store.delete(id)
    try expectErased(marker, in: directory)
  }

  @Test("Dedup replacement erases text dropped from an unknown representation")
  func dedupTruncatesWALWhenItDropsText() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    defer { withExtendedLifetime(store) {} }
    let clock = Clock()
    let marker = "Synthetic WAL replaced \(UUID())"
    let privateType = "com.example.wal-fixture"
    let original = try store.copy([
      (T.plainText, .text("same allow-listed content")),
      (privateType, .text(marker)),
    ], clock: clock)
    let id = try #require(original.0.itemID)
    try requireMarkerInWAL(marker, in: directory)

    let repeatCopy = try store.copy([
      (T.plainText, .text("same allow-listed content")),
      (privateType, .text("replacement fixture")),
    ], clock: clock)
    #expect(repeatCopy.0 == .merged(id))
    try expectErased(marker, in: directory)
  }

  @Test("A busy checkpoint preserves the committed deletion and retries after the reader exits")
  func retriesBusyCheckpoint() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    defer { withExtendedLifetime(store) {} }
    let clock = Clock()
    let marker = "Synthetic busy WAL \(UUID())"
    let id = try #require(try store.copyText(marker, clock: clock).itemID)
    try requireMarkerInWAL(marker, in: directory)

    var configuration = Configuration()
    configuration.readonly = true
    let reader = try DatabaseQueue(path: directory.appendingPathComponent("orbit.sqlite").path,
                                   configuration: configuration)
    try reader.read { db in
      let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item")
      try #require(count == 1)
      try store.delete(id)
      #expect(throws: ClipCoreError.unknownItem(id)) { try store.summary(id) }
    }
    _ = try store.copyText("synthetic retry fixture", clock: clock)
    try expectErased(marker, in: directory, expectingTruncation: false)
  }

  private func requireMarkerInWAL(_ marker: String, in directory: URL) throws {
    let wal = directory.appendingPathComponent("orbit.sqlite-wal")
    let hasMarker = (try? Data(contentsOf: wal).range(of: Data(marker.utf8))) != nil
    try #require(hasMarker, "The synthetic fixture must reach the live WAL before the write under test")
  }

  private func expectErased(_ marker: String, in directory: URL, expectingTruncation: Bool = true) throws {
    let database = try Data(contentsOf: directory.appendingPathComponent("orbit.sqlite"))
    let wal = try Data(contentsOf: directory.appendingPathComponent("orbit.sqlite-wal"))
    let bytes = Data(marker.utf8)
    let inDatabase = database.range(of: bytes) != nil
    let inWAL = wal.range(of: bytes) != nil
    let truncated = wal.isEmpty
    #expect(!inDatabase, "The SQLite database retained the synthetic marker")
    #expect(!inWAL, "The WAL retained the synthetic marker")
    if expectingTruncation {
      #expect(truncated, "The WAL should be truncated before the operation returns")
    }
  }
}
