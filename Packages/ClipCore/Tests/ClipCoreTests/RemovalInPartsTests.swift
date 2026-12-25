@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// What a removal does that a full disk refused at first: it runs again, and many clips go in parts.
/// Single commits are refused here as SQLite refuses them, on a small disk image with hardly any room
/// left; `FullDiskTests` fills one completely.
@Suite("Removals that run again on a full disk", .serialized)
struct RemovalInPartsTests {
  /// Refuses the commits it is asked to, and looks at the store at each one that it lets through.
  final class Disk: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private let image: FullDiskTests.SmallDisk?
    /// Without an image nothing but the commits is refused.
    init(_ image: FullDiskTests.SmallDisk? = nil) { self.image = image }
    private var number = 0, isFull: (Int) -> Bool = { _ in false }, onCommit: (Int, GRDB.Database) -> Void = { _, _ in }
    func fill(_ isFull: @escaping (Int) -> Bool, onCommit: @escaping (Int, GRDB.Database) -> Void = { _, _ in }) {
      #expect(throws: Never.self) { try image?.leave(11) }
      lock.withLock { (number, self.isFull, self.onCommit) = (0, isFull, onCommit) }
    }
    func free() { lock.withLock { (number, isFull, onCommit) = (0, { _ in false }, { _, _ in }) } }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }
    private var changed = false
    func databaseWillCommit() throws {
      guard changed else { return }
      let refuse = lock.withLock { () -> Bool in number += 1; return isFull(number) }
      if refuse { throw DatabaseError(resultCode: .SQLITE_FULL) }
    }
    func databaseDidCommit(_ db: GRDB.Database) {
      guard changed else { return }
      changed = false
      onCommit(lock.withLock { number }, db)
    }
    func databaseDidRollback(_ db: GRDB.Database) { changed = false }
  }
  private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0
    func add() { lock.withLock { number += 1 } }
    var count: Int { lock.withLock { number } }
  }

  private let store: ClipStore, disk: Disk, clock = Clock()
  init() throws {
    let image = try FullDiskTests.SmallDisk()
    disk = Disk(image)
    store = try ClipStore(directory: image.url.appendingPathComponent("Orbit", isDirectory: true))
    store.db.add(transactionObserver: disk, extent: .databaseLifetime)
  }

  private func add(_ count: Int, _ name: String = "clip") throws -> [ItemID] {
    try (0..<count).map { try #require(try store.copyText("synthetic \(name) \($0)", clock: clock).itemID) }
  }
  private func stored() throws -> Set<ItemID> {
    Set(try store.db.read { try String.fetchAll($0, sql: "SELECT id FROM item") }.map { ItemID($0) })
  }
  private func totalsAreRight() throws -> Bool {
    let known = try store.libraryCategoryCounts()
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: store.pendingDeleteSnapshot().ids) }
    return known.filter { $0.value > 0 } == fresh.categories.filter { $0.value > 0 }
  }

  @Test("every kind of removal does the same as with room, if each first try is refused")
  func runsTwice() throws {
    let ids = try add(400), later = ids[150..<200], calls = Calls()
    _ = try store.libraryCategoryCounts()
    try store.pin(ids[399])
    disk.fill { $0 % 2 == 1 }
    try store.delete(ids[0], asked: store.stagedSoFar, onCommit: calls.add)
    disk.fill { $0 == 1 }
    try store.delete(Array(ids[1..<121]), asked: store.stagedSoFar, onCommit: calls.add)
    #expect(calls.count == 2, "told once each")
    disk.fill { $0 % 2 == 1 }
    let kept = try store.stageDelete([ids[121]], asked: true)
    let gone = try store.stageDelete([ids[122]], asked: true)
    #expect(try store.commitStagedDelete(token: gone, onCommit: calls.add))
    #expect(calls.count == 3)
    #expect(store.pendingDeleteIDs == [ids[121]], "the other delete can still be undone")
    disk.free()
    #expect(try store.undoStagedDelete(token: kept) == [ids[121]])
    #expect(try stored() == Set(ids[123...] + [ids[121]]))
    #expect(try totalsAreRight())

    // Delete Last Hour takes 100 at a time and keeps the rest of its list in the store.
    try store.db.write { db in
      for id in later { try db.execute(sql: "UPDATE item SET lastCopiedAt = lastCopiedAt - 90000 WHERE id = ?", arguments: [id.rawValue]) }
    }
    disk.fill { $0 % 2 == 1 }
    try store.deleteLastHour(endingAt: clock.now)
    #expect(try stored() == Set(later + [ids[399]]))
    #expect(try !store.hasPendingDeleteLastHour())
    disk.fill { $0 == 1 }
    try store.clearAll()
    #expect(try stored().isEmpty && !store.isSearchRebuildPending())
    #expect(try totalsAreRight())
  }

  @Test("what the person means with a delete is worked out before the first part goes")
  func wantedTwinGoesToo() throws {
    let wanted = try add(1, "twin")[0], other = try add(1, "other")[0], ids = try add(120)
    let token = try store.stageDelete([wanted, other], asked: true)
    store.keepStaged(token: token) { _ in }
    // The same text again, as a clip of its own while the first one waits for its Undo. Last in the list, so in the first part.
    let twin = try add(1, "twin")[0]
    #expect(twin != wanted)
    disk.fill { $0 == 1 }
    try store.delete(ids + [twin], asked: store.stagedSoFar)
    #expect(try stored() == [other], "the twin whose Undo failed goes along, the other one is back")
    #expect(store.pendingDeleteIDs.isEmpty)
  }

  @Test("clips that are gone when a later part fails leave every list, and the rest stays", arguments: [false, true])
  func cutShort(_ staged: Bool) throws {
    let ids = try add(180), calls = Calls(), rewrites = Calls()
    _ = try store.libraryCategoryCounts()
    store.setSingleDeleteHandler(rewrites.add)
    let token = staged ? try store.stageDelete(Array(ids[0..<170])) : 0
    disk.fill { $0 == 1 || $0 > 3 }
    #expect(throws: (any Error).self) {
      if staged { try store.commitStagedDelete(token: token, onCommit: calls.add) }
      else { try store.delete(Array(ids[0..<170]), asked: store.stagedSoFar, onCommit: calls.add) }
    }
    disk.free()
    #expect(calls.count == 1, "the lists are told")
    #expect(rewrites.count == 1, "their words leave the search index")
    if staged { _ = try store.undoStagedDelete(token: token) }
    let left = try stored()
    #expect(left.count == 80 && left.isSuperset(of: ids[170...]))
    #expect(Set(try store.allItems(.text).map(\.id)) == left)
    #expect(try totalsAreRight())
    #expect(try store.missingClips(Set(ids.map(\.rawValue))).count == 100)
    try store.delete(Array(ids[0..<170]))
    #expect(try stored() == Set(ids[170...]), "trying again removes the rest")
  }

  @Test("Privacy: a known secret goes before all other clips, also one found while they go")
  func secretsFirst() throws {
    let known = try add(1, "known")[0], found = try add(1, "found")[0], ids = try add(200)
    disk.fill { _ in true }
    store.removeSecret(known)
    #expect(store.hasUnfinishedRemovals, "control: the store refuses")

    var secretsAt: [Int: [Bool]] = [:]
    disk.fill({ $0 == 1 }) { [store] number, db in
      if number == 3 { store.removals.set(found, .init(token: store.beginStagingDelete([found]))) }
      secretsAt[number] = [known, found].map { id in
        (try? Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)", arguments: [id.rawValue])) ?? true
      }
    }
    try store.delete(ids)
    #expect(secretsAt[2] == [false, true], "the known one goes with the first write that works")
    #expect(secretsAt[4] == [false, false], "the other with the next one")
    #expect(secretsAt.count > 4, "control: clips were still to go")
    disk.free()
    store.finishRemovals()
    #expect(!store.hasUnfinishedRemovals)
    #expect(try stored().isEmpty)
  }

  /// Also on a Mac with less than 5 GB free, where the reserve's file is there.
  @Test("a write that is refused while the disk has room isn't tried again", arguments: [false, true])
  func notFull(_ isTight: Bool) throws {
    let image = isTight ? try FullDiskTests.SmallDisk() : nil
    let folder = try image?.url.appendingPathComponent("Orbit", isDirectory: true) ?? makeTemporaryStoreDirectory("not-full")
    let store = try ClipStore(directory: folder), disk = Disk()
    let ids = try (0..<3).map { try #require(try store.copyText("synthetic \($0)", clock: clock).itemID) }
    store.db.add(transactionObserver: disk, extent: .databaseLifetime)
    disk.fill { $0 == 1 }
    #expect(throws: DatabaseError.self) { try store.delete(ids[0]) }
    try store.update(settings: { $0.historyLimit = 1 })
    disk.fill { $0 == 1 }
    #expect(throws: DatabaseError.self) { try store.enforceLimits(now: clock.now) }
    #expect(try store.allItems(.text).count == 3)
    withExtendedLifetime(image) {}
  }

  @Test("a lower limit that is refused at first removes the oldest clips in small batches")
  func limits() throws {
    let ids = try add(300)
    try store.update(settings: { $0.historyLimit = 130 })
    var commits = 0
    disk.fill({ $0 == 1 }) { _, _ in commits += 1 }
    #expect(try store.enforceLimits(now: clock.now) == Array(ids[0..<170]))
    #expect(commits >= 4, "50 at a time")
    #expect(try stored() == Set(ids[170...]))
  }
}
