import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The store refuses the person's own delete after its time for Undo, and it is left to `finishRemovals`.
@Suite("Refused deletes")
struct RefusedDeleteTests {
  private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var times: Int { lock.withLock { count } }
    func tell() { lock.withLock { count += 1 } }
  }
  private let store: ClipStore, clock = Clock()
  init() throws { store = try freshStore() }

  private func add(_ text: String) throws -> ItemID { try #require(try store.copyText("synthetic " + text, clock: clock).itemID) }
  private func isStored(_ id: ItemID, in other: ClipStore? = nil) throws -> Bool { try (other ?? store).missingClips([id.rawValue]).isEmpty }
  private func shown(_ store: ClipStore) throws -> Set<ItemID> { Set(try store.allItems(.text).map(\.id)) }
  /// Undo and the delete both take the clip off this list.
  private func refuse() throws {
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END") }
  }
  private func accept() throws { try store.db.write { try $0.execute(sql: "DROP TRIGGER IF EXISTS refuse") } }
  /// As the Library does when the time for Undo ends.
  private func end(_ token: Int, _ told: Told = Told()) {
    #expect(throws: (any Error).self, "control: the delete is refused") { try store.commitStagedDelete(token: token) }
    #expect(throws: (any Error).self, "control: and its Undo") { try store.undoStagedDelete(token: token) }
    store.finishLater(token: token) { told.tell() }
  }

  @Test("Hidden while the store refuses, and gone once it works")
  func refused() throws {
    let first = try add("first"), second = try add("second"), kept = try add("kept"), told = Told()
    let token = try store.stageDelete([first, second], asked: true)
    try refuse()
    end(token, told)
    store.finishRemovals()
    #expect(try store.hasUnfinishedRemovals && isStored(first) && isStored(second) && shown(store) == [kept] && told.times == 0)
    try accept()
    store.finishRemovals()
    #expect(try !isStored(first) && !isStored(second) && shown(store) == [kept] && told.times == 1)
    #expect(!store.hasUnfinishedRemovals && !store.hasPendingDeletes)
    store.finishRemovals()
    #expect(told.times == 1)
  }

  @Test("A delete that can still be undone, and a clip whose Undo failed, are left alone")
  func othersStay() throws {
    let wanted = try add("wanted"), gone = try add("gone"), newer = try add("newer")
    let failed = try store.stageDelete([wanted], asked: true), token = try store.stageDelete([gone], asked: true)
    try refuse()
    #expect(throws: (any Error).self) { try store.undoStagedDelete(token: failed) }
    store.keepStaged(token: failed, triesOnCopy: true) { _ in }
    end(token)
    let waiting = try store.stageDelete([newer], asked: true)
    try accept()
    store.finishRemovals()
    #expect(try !isStored(gone) && isStored(wanted) && isStored(newer) && shown(store).isEmpty)
    #expect(try store.undoStagedDelete(token: waiting) == [newer] && store.undoStagedDelete(token: failed) == [wanted])
    #expect(try shown(store) == [wanted, newer])
  }

  @Test("The same text copied again is a clip of its own and stays")
  func sameText() throws {
    let id = try add("twice"), token = try store.stageDelete([id], asked: true)
    try refuse()
    end(token)
    let again = try add("twice")
    try accept()
    store.finishRemovals()
    #expect(try again != id && !isStored(id) && shown(store) == [again])
  }

  @Test("A known secret goes first")
  func secretFirst() throws {
    let own = try (1...4).map { try add("own \($0)") }, secret = try add("secret")
    let tokens = try own.map { try store.stageDelete([$0], asked: true) }
    try refuse()
    tokens.forEach { end($0) }
    store.removeSecret(secret)
    #expect(try isStored(secret), "control: the secret's delete is refused")
    try accept()
    try store.db.write { try $0.execute(sql: """
      CREATE TABLE gone (n INTEGER PRIMARY KEY, id TEXT);
      CREATE TRIGGER note AFTER DELETE ON item BEGIN INSERT INTO gone (id) VALUES (OLD.id); END
      """) }
    store.finishRemovals()
    let order = try store.db.read { try String.fetchAll($0, sql: "SELECT id FROM gone ORDER BY n") }
    #expect(order == [secret.rawValue] + own.map(\.rawValue))
  }

  @Test("A restart before the next try deletes the clip")
  func restart() throws {
    let id = try add("gone"), kept = try add("kept"), token = try store.stageDelete([id], asked: true)
    try refuse()
    end(token)
    store.finishRemovals()
    try accept()
    let next = try ClipStore(directory: store.directory)
    #expect(try !isStored(id, in: next) && shown(next) == [kept])
  }

  @Test("Many of them on a locked store hold nothing up: each is refused at once")
  func locked() throws {
    let tokens = try (1...30).map { try store.stageDelete([try add("own \($0)")], asked: true) }
    let other = try DatabaseQueue(path: store.directory.appendingPathComponent("orbit.sqlite").path)
    try other.writeWithoutTransaction { db in
      try db.execute(sql: "BEGIN IMMEDIATE")
      defer { try? db.execute(sql: "ROLLBACK") }
      tokens.forEach { end($0) }
      let took = ContinuousClock().measure { store.finishRemovals() }
      #expect(store.hasUnfinishedRemovals, "control: all are refused")
      // Waiting 2 s for each, as while the store opens, would take a minute.
      #expect(took < .seconds(2), "\(took)")
    }
    store.finishRemovals()
    #expect(try shown(store).isEmpty && !store.hasUnfinishedRemovals && !store.hasPendingDeletes)
  }

  @Test("Another delete that takes it along ends it too, and it is still told")
  func takenAlong() throws {
    let id = try add("gone"), other = try add("other"), told = Told()
    let token = try store.stageDelete([id], asked: true)
    try refuse()
    end(token, told)
    try accept()
    try store.delete(other, asked: store.stagedSoFar)
    #expect(try !isStored(id), "control: the other delete took it along")
    store.finishRemovals()
    #expect(told.times == 1 && !store.hasUnfinishedRemovals)
  }
}
