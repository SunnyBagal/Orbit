@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Baseline characterization of two separate settings on Orbit's own writer connection:
/// `PRAGMA secure_delete` (per connection) and the FTS5 `secure-delete` option (stored per
/// table). Stores are empty. Only configuration metadata is read, never rows or files.
/// A setting that reads as on says nothing about physical erasure.
///
/// `#require` guards the detector and the fixture; a failure there is a harness error.
/// `#expect` states what the product should do; a failure there is a baseline observation.
@Suite("Index deletion capability", .serialized)
struct IndexDeletionCapabilityTests {
  enum MainSetting: Equatable { case off, on, fast, unknown }
  enum IndexSetting: Equatable { case noTable, unset, off, on, unknown }

  /// Everything else about the migrated schema that the fixture must leave alone.
  struct SchemaShape: Equatable {
    let objects: Int
    let schemaVersion: Int
    let migrations: Int
    let otherIndexOptions: Int
  }

  // MARK: Detectors

  private func mainSetting(_ db: GRDB.Database) throws -> MainSetting {
    switch try Int.fetchOne(db, sql: "PRAGMA secure_delete") {
    case 0: .off
    case 1: .on
    case 2: .fast
    default: .unknown
    }
  }

  private func indexSetting(_ db: GRDB.Database) throws -> IndexSetting {
    guard try db.tableExists("item_fts_config") else { return .noTable }
    let values = try Int.fetchAll(db, sql: "SELECT v FROM item_fts_config WHERE k = 'secure-delete'")
    switch values {
    case []: return .unset
    case [0]: return .off
    case [1]: return .on
    default: return .unknown
    }
  }

  private func setIndexOption(_ db: GRDB.Database, _ value: Int) throws {
    try db.execute(sql: "INSERT INTO item_fts(item_fts, rank) VALUES ('secure-delete', ?)", arguments: [value])
  }

  private func shape(_ db: GRDB.Database) throws -> SchemaShape {
    SchemaShape(
      objects: try #require(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_master")),
      schemaVersion: try #require(try Int.fetchOne(db, sql: "PRAGMA schema_version")),
      migrations: try #require(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM grdb_migrations")),
      otherIndexOptions: try #require(
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item_fts_config WHERE k <> 'secure-delete'"))
    )
  }

  /// Known-off and known-on states for both settings, in a private in-memory database.
  /// Returns how many states the detectors identified.
  private func requireWorkingDetectors() throws -> Int {
    try DatabaseQueue().writeWithoutTransaction { db in
      var confirmed = 0
      try db.execute(sql: "PRAGMA secure_delete = OFF")
      try #require(try mainSetting(db) == .off)
      confirmed += 1
      try db.execute(sql: "PRAGMA secure_delete = ON")
      try #require(try mainSetting(db) == .on)
      confirmed += 1

      try #require(try indexSetting(db) == .noTable)
      confirmed += 1
      try db.execute(sql: """
        CREATE VIRTUAL TABLE item_fts USING fts5(text, content='', contentless_delete=1, tokenize='trigram')
        """)
      // The main setting is on here, so this also proves it isn't mistaken for the index option.
      try #require(try indexSetting(db) == .unset)
      confirmed += 1
      try setIndexOption(db, 0)
      try #require(try indexSetting(db) == .off)
      confirmed += 1
      try setIndexOption(db, 1)
      try #require(try indexSetting(db) == .on)
      confirmed += 1

      // And the other way round: index option on, main setting off.
      try db.execute(sql: "PRAGMA secure_delete = OFF")
      try #require(try mainSetting(db) == .off)
      try #require(try indexSetting(db) == .on)
      confirmed += 1

      // An option this SQLite doesn't know is an error, not a silent success.
      #expect(throws: DatabaseError.self) {
        try db.execute(sql: "INSERT INTO item_fts(item_fts, rank) VALUES ('orbit-unknown-option', 1)")
      }
      return confirmed
    }
  }

  private func settings(_ store: ClipStore) throws -> (main: MainSetting, index: IndexSetting) {
    // `store.db` is the store's only connection, so this is the writer's own state.
    try store.db.read { (try mainSetting($0), try indexSetting($0)) }
  }

  // MARK: Tests

  @Test("Control: the detectors tell known-off from known-on for each setting")
  func detectorControl() throws {
    let confirmed = try requireWorkingDetectors()
    try #require(confirmed == 7)
    let version = try DatabaseQueue().read { try String.fetchOne($0, sql: "SELECT sqlite_version()") }
    print("T18 control states=\(confirmed) sqlite=\(version ?? "unknown")")
  }

  @Test("Fresh store: both settings are on")
  func freshStoreSettings() throws {
    _ = try requireWorkingDetectors()
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)

    let found = try settings(store)
    let contentlessDelete = try store.db.read { db in
      try Bool.fetchOne(db, sql: """
        SELECT instr(sql, 'contentless_delete=1') > 0 FROM sqlite_master WHERE name = 'item_fts'
        """)
    }
    print("T18 fresh main=\(found.main) index=\(found.index) contentlessDelete=\(contentlessDelete == true)")
    #expect(found.main == .on)
    #expect(found.index == .on)
  }

  @Test("Reopened store: both settings are on")
  func reopenedStoreSettings() throws {
    _ = try requireWorkingDetectors()
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    weak var first: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      first = store
      _ = try settings(store)
    }
    try #require(first == nil, "The first store must be closed before reopening")

    let found = try settings(ClipStore(directory: directory))
    print("T18 reopened main=\(found.main) index=\(found.index)")
    #expect(found.main == .on)
    #expect(found.index == .on)
  }

  @Test("Opening a migrated store whose index option was turned off turns it back on")
  func migratedStoreWithIndexOptionOff() throws {
    _ = try requireWorkingDetectors()
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    weak var first: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      first = store
      _ = try settings(store)
    }
    try #require(first == nil, "The first store must be closed before changing the fixture")

    // Change only the FTS option, through FTS5's own configuration command.
    let path = directory.appendingPathComponent("orbit.sqlite").path
    do {
      let editor = try DatabaseQueue(path: path)
      let before = try editor.read { try shape($0) }
      try editor.write { try setIndexOption($0, 0) }
      let after = try editor.read { try shape($0) }
      try #require(before == after, "Only the index option may change")
      try editor.close()
    }
    do {
      let checker = try DatabaseQueue(path: path)
      try #require(try checker.read { try indexSetting($0) } == .off, "The fixture must start known-off")
      try checker.close()
    }

    let store = try ClipStore(directory: directory)
    let found = try settings(store)
    print("T18 migrated-off main=\(found.main) index=\(found.index)")
    #expect(found.main == .on)
    #expect(found.index == .on)

    // Positive control: the option can be turned on in this same store.
    try store.db.write { try setIndexOption($0, 1) }
    try #require(try settings(store).index == .on)
    print("T18 migrated-off recovery control=on")
  }
}
