import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// A clip turned out to be secret and the store refuses to delete it.
@Suite("Unfinished removals")
struct UnfinishedRemovalTests {
  private func rows(_ store: ClipStore) throws -> Int { try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") ?? -1 } }
  private func notes(_ store: ClipStore) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasPrefix(".remove-") }
  }
  /// Another connection holds the write lock while `body` runs.
  private func locked(_ store: ClipStore, _ body: () throws -> Void) throws {
    let other = try DatabaseQueue(path: store.directory.appendingPathComponent("orbit.sqlite").path)
    try other.writeWithoutTransaction { db in
      try db.execute(sql: "BEGIN IMMEDIATE")
      defer { try? db.execute(sql: "ROLLBACK") }
      try body()
    }
  }
  private func secret(_ store: ClipStore, _ clock: Clock) throws -> ItemID {
    try #require(try store.copyText("synthetic secret", clock: clock).itemID)
  }

  @Test("A working store deletes at once and leaves no note")
  func atOnce() throws {
    let store = try freshStore(), id = try secret(store, Clock())
    store.removeSecret(id)
    #expect(try rows(store) == 0)
    #expect(try !store.hasUnfinishedRemovals && notes(store).isEmpty && !store.hasPendingDeletes)
  }

  @Test("Refused: hidden everywhere, noted by ID only, and gone once the store works")
  func refused() throws {
    let store = try freshStore(), id = try secret(store, Clock())
    try locked(store) { () throws -> Void in
      store.removeSecret(id)
      store.finishRemovals()
      #expect(try rows(store) == 1, "control: the delete was refused")
      #expect(store.hasUnfinishedRemovals)
      #expect(try store.allItems(.text).isEmpty)
      #expect(try store.search("synthetic", in: .text).unpinned.items.isEmpty)
      #expect(try store.initialSelection() == nil && store.quickSlots().isEmpty)
      #expect(throws: ClipCoreError.self) { try store.writePlan(for: id, mode: .normal) }
      #expect(try notes(store) == [".remove-" + id.rawValue])
      let note = store.directory.appendingPathComponent(".remove-" + id.rawValue)
      #expect(try Data(contentsOf: note).isEmpty)
      #expect(try FileManager.default.attributesOfItem(atPath: note.path)[.posixPermissions] as? Int == 0o600)
    }
    store.finishRemovals()
    #expect(try rows(store) == 0)
    #expect(try !store.hasUnfinishedRemovals && notes(store).isEmpty && !store.hasPendingDeletes)
  }

  @Test("Refused, then a restart: gone, also from the search index's files")
  func restart() throws {
    let store = try freshStore(), id = try secret(store, Clock())
    try locked(store) { store.removeSecret(id) }
    let next = try ClipStore(directory: store.directory)
    #expect(try rows(next) == 0)
    #expect(try !next.hasUnfinishedRemovals && notes(next).isEmpty)
    #expect(try !next.isSearchRebuildPending())
  }

  @Test("Still refused after a restart: hidden, and gone later")
  func refusedAgain() throws {
    let store = try freshStore(), id = try secret(store, Clock())
    try locked(store) { store.removeSecret(id) }
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    let next = try ClipStore(directory: store.directory)
    #expect(try rows(next) == 1, "control: the delete was refused")
    #expect(try next.allItems(.text).isEmpty && next.hasUnfinishedRemovals)
    #expect(try notes(next).count == 1)
    try next.db.write { try $0.execute(sql: "DROP TRIGGER refuse") }
    next.finishRemovals()
    #expect(try rows(next) == 0 && notes(next).isEmpty)
  }

  @Test("Only deletes are refused: the clip is hidden, and other copies are still saved")
  func onlyDeletes() throws {
    let store = try freshStore(), clock = Clock(), id = try secret(store, clock)
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    store.removeSecret(id)
    #expect(try rows(store) == 1 && store.allItems(.text).isEmpty && store.hasUnfinishedRemovals)
    #expect(try notes(store).isEmpty, "the store could take the note itself")
    let next = try #require(try store.copyText("synthetic next", clock: clock).itemID)
    #expect(try store.allItems(.text).map(\.id) == [next])
    try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") }
    store.finishRemovals()
    #expect(try rows(store) == 1 && !store.hasUnfinishedRemovals)
    #expect(try store.allItems(.text).map(\.id) == [next])
  }

  @Test("The same text copied again without a mark is a clip of its own and stays")
  func sameText() throws {
    let store = try freshStore(), clock = Clock(), id = try secret(store, clock)
    try locked(store) { store.removeSecret(id) }
    let again = try secret(store, clock)
    store.finishRemovals()
    #expect(again != id)
    #expect(try store.allItems(.text).map(\.id) == [again])
  }

  @Test("Undo of another delete still works, before and after")
  func undo() throws {
    let store = try freshStore(), clock = Clock()
    let kept = try #require(try store.copyText("synthetic kept", clock: clock).itemID), id = try secret(store, clock)
    let token = try store.stageDelete([kept])
    try locked(store) { store.removeSecret(id) }
    store.finishRemovals()
    #expect(try rows(store) == 1)
    #expect(try store.undoStagedDelete(token: token) == [kept])
    #expect(try store.allItems(.text).map(\.id) == [kept])
  }

  @Test("Hidden also while no staged delete covers it, and noted again for the next start")
  func withoutStaging() throws {
    let store = try freshStore(), id = try secret(store, Clock())
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    store.removeSecret(id)
    // Another write that was under way when the mark came can end the staging, and take the note along.
    let token = try #require(store.removals.all[id]?.token)
    _ = try store.undoStagedDelete(token: token)
    #expect(try store.allItems(.text).isEmpty && store.search("synthetic", in: .text).unpinned.items.isEmpty)
    #expect(throws: ClipCoreError.self) { try store.writePlan(for: id, mode: .normal) }
    store.finishRemovals()
    #expect(try rows(store) == 1 && store.allItems(.text).isEmpty, "control: still refused")
    #expect(try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_delete") } == 1)
    try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") }
    store.finishRemovals()
    #expect(try rows(store) == 0 && !store.hasUnfinishedRemovals)
  }

  @Test("A benchmark store with a note is still taken as one, and a new seed removes the note")
  func benchStore() throws {
    let root = try makeTemporaryStoreDirectory("removal-bench"), bench = root.appendingPathComponent("bench")
    let ordinary = root.appendingPathComponent("ordinary"), note = bench.appendingPathComponent(".remove-" + UUID().uuidString)
    do { try BenchStoreLease.seed(at: bench, protecting: ordinary).markReady(itemCount: 0) }
    #expect(FileManager.default.createFile(atPath: note.path, contents: nil))
    do { _ = try BenchStoreLease.open(at: bench, protecting: ordinary) }
    do { _ = try BenchStoreLease.seed(at: bench, protecting: ordinary) }
    #expect(!FileManager.default.fileExists(atPath: note.path))
    #expect(FileManager.default.createFile(atPath: bench.appendingPathComponent("other").path, contents: nil))
    #expect(throws: BenchStoreLease.Failure.self, "control: another file") { _ = try BenchStoreLease.seed(at: bench, protecting: ordinary) }
  }

  @Test("Another delete that takes it along ends it too")
  func takenAlong() throws {
    let store = try freshStore(), id = try secret(store, Clock())
    try locked(store) { store.removeSecret(id) }
    try store.clearAll()
    store.finishRemovals()
    #expect(try rows(store) == 0 && !store.hasUnfinishedRemovals && notes(store).isEmpty)
  }
}
