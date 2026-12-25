@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// A staged delete whose Undo failed: the person wants the clips, so no other delete may commit it.
@Suite("Staged deletes that the person wants back")
struct WantedDeleteTests {
  private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[ItemID: ItemID]] = []
    func add(_ joined: [ItemID: ItemID]) { lock.withLock { all.append(joined) } }
    var calls: [[ItemID: ItemID]] { lock.withLock { all } }
  }
  private let start = Date(timeIntervalSince1970: 1_700_000_000)

  private func add(_ store: ClipStore, _ name: String, _ n: Int, at seconds: Double? = nil) throws -> ItemID {
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic " + name))]),
      context: CaptureContext(frontmostAppBundleID: nil, now: start.addingTimeInterval(seconds ?? Double(n)))
    )
    guard case .stored(let id) = outcome else { throw ClipCoreError.notImplemented("expected .stored") }
    return id
  }

  private func shown(_ store: ClipStore) throws -> Set<ItemID> { Set(try store.page(.text).items.map(\.id)) }

  private func refuse(_ store: ClipStore, _ table: String) throws {
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse_\(table) BEFORE DELETE ON \(table) BEGIN SELECT RAISE(ABORT, 'synthetic'); END") }
  }

  private enum Other: CaseIterable { case one, several, lastHour, unpinned }

  /// `clips` of them staged, Undo refused, then another delete that fails and one that works.
  @Test("The next delete that works brings them back", arguments: [1, 3], Other.allCases)
  private func comesBack(clips: Int, other: Other) throws {
    let folder = try makeTemporaryStoreDirectory("wanted"), store = try ClipStore(directory: folder), told = Told()
    let wanted = try (1...clips).map { try add(store, "wanted \($0)", $0) }
    if other == .unpinned { try wanted.forEach(store.pin) }
    let recent = try (10...11).map { try add(store, "recent \($0)", $0, at: 7_200) }
    let token = try store.stageDelete(wanted)
    try refuse(store, "pending_delete")
    #expect(throws: (any Error).self) { try store.undoStagedDelete(token: token) }
    store.keepStaged(token: token) { told.add($0) }

    func delete() throws {
      switch other {
      case .one: try store.delete(recent[0])
      case .several: try store.delete(recent)
      case .lastHour: try store.deleteLastHour(endingAt: start.addingTimeInterval(7_260))
      case .unpinned: try store.clearHistory()
      }
    }
    try refuse(store, "item")
    #expect(throws: (any Error).self) { try delete() }
    #expect(told.calls.isEmpty && store.hasPendingDeletes)
    #expect(try shown(store) == Set(recent))
    try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse_item") }

    try delete()
    #expect(told.calls == [[:]])
    #expect(!store.hasPendingDeletes)
    let left = Set(wanted + (other == .one ? [recent[1]] : []))
    #expect(try other == .unpinned ? Set(store.pins(.text).map(\.id)) == left : shown(store) == left)
    #expect(try store.missingClips(Set(wanted.map(\.rawValue))).isEmpty)
    #expect(try ClipStore(directory: folder).missingClips(Set(wanted.map(\.rawValue))).isEmpty, "still there after a restart")
  }

  @Test("Control: a staged delete that nobody wants back is committed by the next delete, also beside a wanted one")
  func ordinaryIsCommitted() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("wanted-control")), told = Told()
    let wanted = try add(store, "wanted", 1), staged = try add(store, "staged", 2), other = try add(store, "other", 3)
    let token = try store.stageDelete([wanted])
    try store.stageDelete([staged])
    store.keepStaged(token: token) { told.add($0) }
    try store.delete(other)
    #expect(try shown(store) == [wanted])
    #expect(try store.missingClips([staged.rawValue]) == [staged.rawValue])
    #expect(told.calls.count == 1)
  }

  @Test("A clear deletes the wanted clips that it covers")
  func clearCovers() throws {
    for all in [true, false] {
      let store = try ClipStore(directory: makeTemporaryStoreDirectory("wanted-clear")), told = Told()
      let wanted = try add(store, "wanted", 1)
      store.keepStaged(token: try store.stageDelete([wanted])) { told.add($0) }
      if all { try store.clearAll() } else { try store.deleteLastHour(endingAt: start.addingTimeInterval(60)) }
      #expect(try store.missingClips([wanted.rawValue]) == [wanted.rawValue])
      #expect(!store.hasPendingDeletes && told.calls.count == 1)
    }
  }

  @Test("A clip with the same content copied meanwhile joins the one that comes back")
  func joins() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("wanted-join")), told = Told()
    let wanted = try add(store, "same", 1), other = try add(store, "other", 2)
    store.keepStaged(token: try store.stageDelete([wanted])) { told.add($0) }
    let again = try add(store, "same", 3)
    try store.delete(other)
    #expect(told.calls == [[again: wanted]])
    #expect(try shown(store) == [wanted])
    #expect(try store.summary(wanted).numberOfCopies == 2)
  }

  @Test("A delete that is rolled back at its end leaves nothing of the join behind")
  func rolledBackJoin() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("wanted-rollback")), told = Told()
    let wanted = try add(store, "same", 1), other = try add(store, "other", 2)
    store.keepStaged(token: try store.stageDelete([wanted])) { told.add($0) }
    let again = try add(store, "same", 3)
    // The constraint is only checked by the commit, after the clips have joined.
    try store.db.write { try $0.execute(sql: """
      CREATE TABLE late_parent (id INTEGER PRIMARY KEY);
      CREATE TABLE late (parent INTEGER REFERENCES late_parent(id) DEFERRABLE INITIALLY DEFERRED);
      CREATE TRIGGER late_refusal AFTER DELETE ON item BEGIN INSERT INTO late VALUES (1); END
      """) }
    #expect(throws: (any Error).self) { try store.delete(other) }
    #expect(told.calls.isEmpty && store.hasPendingDeletes)
    #expect(try shown(store) == [other, again])
    try store.db.write { try $0.execute(sql: "DROP TRIGGER late_refusal") }
    try store.delete(again)
    #expect(told.calls == [[:]], "the clip that had joined was deleted instead")
    #expect(try shown(store) == [wanted, other])
  }

  @Test("After Undo worked, or for a delete already committed, nothing is told")
  func endedTokens() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("wanted-ended")), told = Told()
    let wanted = try add(store, "wanted", 1), others = try (2...3).map { try add(store, "other \($0)", $0) }
    let token = try store.stageDelete([wanted])
    store.keepStaged(token: token) { told.add($0) }
    #expect(try store.undoStagedDelete(token: token) == [wanted])
    try store.delete(others[0])
    store.keepStaged(token: token) { told.add($0) }
    try store.delete(others[1])
    #expect(told.calls.isEmpty)
    #expect(try shown(store) == [wanted])
  }
}
