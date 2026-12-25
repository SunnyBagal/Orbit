@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// What was left around Undo in the Library: a delete that waited longer than a newer Undo, an Undo that
/// failed and waits for another try, and a delete of a copy of a clip whose Undo failed.
@Suite("Undo beside waiting deletes, new copies and restarts")
struct UndoLeftoverTests {
  private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[ItemID: ItemID]] = []
    func add(_ joined: [ItemID: ItemID]) { lock.withLock { all.append(joined) } }
    var calls: [[ItemID: ItemID]] { lock.withLock { all } }
  }
  private let start = Date(timeIntervalSince1970: 1_700_000_000)

  private func copy(_ store: ClipStore, _ name: String, _ n: Int, at seconds: Double? = nil) throws -> IngestOutcome {
    try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic " + name))]),
                     context: CaptureContext(frontmostAppBundleID: nil, now: start.addingTimeInterval(seconds ?? Double(n))))
  }
  private func add(_ store: ClipStore, _ name: String, _ n: Int, at seconds: Double? = nil) throws -> ItemID {
    guard case .stored(let id) = try copy(store, name, n, at: seconds) else { throw ClipCoreError.notImplemented("expected .stored") }
    return id
  }
  private func open(_ name: String) throws -> (store: ClipStore, folder: URL) {
    let folder = try makeTemporaryStoreDirectory("leftover-" + name)
    return (try ClipStore(directory: folder), folder)
  }
  private func shown(_ store: ClipStore) throws -> Set<ItemID> { Set(try store.page(.text).items.map(\.id)) }
  private func rows(_ store: ClipStore) throws -> Int { try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") ?? -1 } }
  /// What a crash leaves: the same folder, opened again.
  private func afterCrash(_ folder: URL) throws -> Set<ItemID> { try shown(ClipStore(directory: folder)) }

  private func refuse(_ store: ClipStore) throws {
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'synthetic'); END") }
  }
  private func accept(_ store: ClipStore) throws { try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") } }
  /// The Library deletes `ids` and Undo is refused.
  private func failUndo(_ store: ClipStore, _ ids: [ItemID], _ told: Told) throws -> Int {
    let token = try store.stageDelete(ids, asked: true)
    try refuse(store)
    #expect(throws: (any Error).self) { try store.undoStagedDelete(token: token) }
    store.keepStaged(token: token, triesOnCopy: true) { told.add($0) }
    return token
  }

  // MARK: 1. A delete that waited

  private enum Waiting: CaseIterable { case one, several, lastHour, unpinned }

  @Test("A delete or clear asked for before the Library's delete leaves that one its Undo", arguments: Waiting.allCases)
  private func waited(_ waiting: Waiting) throws {
    let (store, folder) = try open("waited")
    let older = try add(store, "older", 1), newer = try add(store, "newer", 2), other = try add(store, "other", 3, at: 7_200)
    try store.pin(newer)
    try store.stageDelete([older], asked: true)
    let asked = store.stagedSoFar
    var clear = store.makeClearBatch(preservingPins: true, hourEnding: waiting == .lastHour ? start.addingTimeInterval(7_260) : nil)
    let token = try store.stageDelete([newer], asked: true)
    switch waiting {
    case .one: try store.delete(other, asked: asked)
    case .several: try store.delete([other], asked: asked)
    case .lastHour, .unpinned: while try store.stepClear(&clear) {}
    }
    #expect(store.hasPendingDeletes && store.pendingDeleteIDs == [newer])
    #expect(try store.missingClips([older.rawValue, newer.rawValue, other.rawValue]) == [older.rawValue, other.rawValue],
            "what was deleted before is gone")
    #expect(try store.pins(.text).isEmpty, "still hidden")
    #expect(try store.undoStagedDelete(token: token) == [newer])
    #expect(try store.pins(.text).map(\.id) == [newer])
    #expect(try ClipStore(directory: folder).pins(.text).map(\.id) == [newer])
  }

  @Test("Privacy: without Undo the Library's clip goes, also after a crash")
  func waitedThenCrash() throws {
    for crash in [true, false] {
      let (store, folder) = try open("waited-crash")
      let newer = try add(store, "newer", 2), other = try add(store, "other", 3), asked = store.stagedSoFar
      let token = try store.stageDelete([newer], asked: true)
      try store.delete(other, asked: asked)
      if !crash { #expect(try store.commitStagedDelete(token: token)) }
      #expect(try afterCrash(folder).isEmpty)
      #expect(try rows(ClipStore(directory: folder)) == 0)
    }
  }

  @Test("A clip being staged while another delete is written keeps its Undo and is on the list for a crash")
  func halfStaged() throws {
    let (store, folder) = try open("half-staged")
    let newer = try add(store, "newer", 1), other = try add(store, "other", 2), asked = store.stagedSoFar
    let token = store.beginStagingDelete([newer])
    try store.delete(other, asked: asked)
    try store.persistStagedDelete(token: token)
    #expect(try shown(store).isEmpty)
    let copy = try makeTemporaryStoreDirectory("leftover-copy").appendingPathComponent("store")
    try FileManager.default.copyItem(at: folder, to: copy)
    #expect(try afterCrash(copy).isEmpty)
    #expect(try store.undoStagedDelete(token: token) == [newer])
  }

  // MARK: 2. Undo failed

  @Test("The next copy that is saved brings the clip back, so a crash doesn't lose it")
  func nextCopy() throws {
    let (store, folder) = try open("next-copy"), told = Told()
    let wanted = try add(store, "wanted", 1)
    _ = try failUndo(store, [wanted], told)
    let first = try add(store, "first", 2)
    #expect(try shown(store) == [first] && told.calls.isEmpty, "the store still refuses, and the copy is saved")
    try accept(store)
    let second = try add(store, "second", 3)
    #expect(try shown(store) == [wanted, first, second])
    #expect(told.calls == [[:]] && !store.hasPendingDeletes)
    #expect(try afterCrash(folder) == [wanted, first, second])
  }

  @Test("Privacy: a copy brings back only what was asked back")
  func onlyWhatWasAsked() throws {
    let (store, folder) = try open("only-asked"), told = Told()
    let wanted = try add(store, "wanted", 1), deleted = try add(store, "deleted", 2)
    _ = try failUndo(store, [wanted], told)
    try accept(store)
    try store.stageDelete([deleted], asked: true)
    let copied = try add(store, "copied", 3)
    #expect(try shown(store) == [wanted, copied])
    #expect(store.pendingDeleteIDs == [deleted])
    #expect(try afterCrash(folder) == [wanted, copied])
  }

  private enum Again: CaseIterable { case inPanel, inLibrary, afterItCameBack }

  @Test("Privacy: a clip that is deleted again after its Undo failed stays gone when a copy is saved", arguments: Again.allCases)
  private func deletedAgain(_ again: Again) throws {
    let (store, folder) = try open("deleted-again"), told = Told()
    let clip = try add(store, "clip", 1), token = try failUndo(store, [clip], told)
    try accept(store)
    var expected = Set<ItemID>()
    if again == .afterItCameBack {
      expected.insert(try add(store, "brings it back", 2))
      #expect(try shown(store).contains(clip))
    }
    if again == .inPanel { try store.delete(clip, asked: store.stagedSoFar) } else { try store.stageDelete([clip], asked: true) }
    #expect(told.calls == [[:]], "nobody waits for it any more")
    expected.insert(try add(store, "copy", 3))
    expected.insert(try add(store, "another copy", 4))
    #expect(try shown(store) == expected)
    #expect(try store.undoStagedDelete(token: token).isEmpty, "the old Undo has nothing left")
    #expect(try shown(store) == expected)
    #expect(try afterCrash(folder) == expected)
    #expect(try rows(ClipStore(directory: folder)) == expected.count)
  }

  @Test("The same content copied again counts as a copy of the clip that comes back")
  func sameAgain() throws {
    let (store, _) = try open("same-again"), told = Told()
    let wanted = try add(store, "same", 1)
    _ = try failUndo(store, [wanted], told)
    let meanwhile = try add(store, "same", 2)
    try accept(store)
    #expect(try copy(store, "same", 3) == .merged(wanted))
    #expect(try shown(store) == [wanted])
    #expect(try store.summary(wanted).numberOfCopies == 3)
    #expect(told.calls == [[meanwhile: wanted]])
    #expect(store.current(meanwhile) == wanted)
  }

  @Test("A copy that can't be saved brings nothing back and loses nothing")
  func copyFails() throws {
    let (store, _) = try open("copy-fails"), told = Told()
    let wanted = try add(store, "wanted", 1)
    let token = try failUndo(store, [wanted], told)
    try accept(store)
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER full BEFORE INSERT ON item BEGIN SELECT RAISE(ABORT, 'synthetic'); END") }
    #expect(throws: (any Error).self) { try copy(store, "next", 2) }
    #expect(told.calls.isEmpty && store.pendingDeleteIDs == [wanted])
    #expect(try store.undoStagedDelete(token: token) == [wanted])
  }

  // MARK: 3. The newest wish

  @Test("Deleting a copy that has just joined the clip that came back deletes that clip", arguments: [true, false])
  func deleteAfterJoin(inPanel: Bool) throws {
    let (store, folder) = try open("after-join"), told = Told()
    let wanted = try add(store, "same", 1), token = try failUndo(store, [wanted], told)
    let again = try add(store, "same", 2), asked = store.stagedSoFar
    try accept(store)
    #expect(try store.undoStagedDelete(token: token) == [wanted])
    if inPanel { try store.delete(again, asked: asked) } else {
      let staged = try store.stageDelete([again], asked: true)
      #expect(try shown(store).isEmpty)
      #expect(try store.undoStagedDelete(token: staged) == [wanted], "and Undo brings it back")
      try store.commitStagedDelete(token: store.stageDelete([again], asked: true))
    }
    #expect(try rows(store) == 0)
    #expect(try afterCrash(folder).isEmpty)
  }

  @Test("Deleting a copy while the clip still waits for Undo deletes both", arguments: [1, 2])
  func deleteBeforeJoin(wantedClips: Int) throws {
    let (store, folder) = try open("before-join"), told = Told()
    let wanted = try add(store, "same", 1), alsoWanted = wantedClips == 2 ? [try add(store, "also", 2)] : []
    _ = try failUndo(store, [wanted] + alsoWanted, told)
    let again = try add(store, "same", 3), other = try add(store, "other", 4)
    try store.delete(again, asked: store.stagedSoFar)
    #expect(try shown(store) == Set([other] + alsoWanted))
    #expect(try rows(store) == 1 + alsoWanted.count)
    #expect(told.calls == [[:]] && !store.hasPendingDeletes)
    #expect(try afterCrash(folder) == Set([other] + alsoWanted))
  }

  @Test("The Library's delete of a copy takes the waiting clip along, and its Undo makes one clip of them", arguments: [true, false])
  func stageBeforeJoin(undoes: Bool) throws {
    let (store, folder) = try open("stage-join"), told = Told()
    let wanted = try add(store, "same", 1), also = try add(store, "also", 2)
    _ = try failUndo(store, [wanted, also], told)
    let again = try add(store, "same", 3)
    try accept(store)
    let token = try store.stageDelete([again], asked: true)
    #expect(told.calls.isEmpty, "the other clip still waits")
    let next = try add(store, "next", 4)
    #expect(try shown(store) == [also, next], "a copy brings back only the clip that is still asked back")
    if undoes {
      #expect(try store.undoStagedDelete(token: token) == [wanted])
      #expect(try shown(store) == [wanted, also, next])
      #expect(try store.summary(wanted).numberOfCopies == 2)
    } else {
      #expect(try afterCrash(folder) == [also, next])
      #expect(try rows(ClipStore(directory: folder)) == 2)
    }
  }
}
