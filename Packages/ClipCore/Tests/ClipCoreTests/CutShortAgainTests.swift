import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// A refused delete of many clips that is finished later, and is cut short on a full disk once more.
@Suite("Refused deletes in parts")
struct CutShortAgainTests {
  /// Refuses the writes it is asked to, by their number, as a full disk does.
  private final class Disk: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0, isFull: (Int) -> Bool = { _ in false }, changed = false
    func fill(_ isFull: @escaping (Int) -> Bool) { lock.withLock { (number, self.isFull) = (0, isFull) } }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }
    func databaseWillCommit() throws {
      guard changed else { return }
      if lock.withLock({ number += 1; return isFull(number) }) { throw DatabaseError(resultCode: .SQLITE_FULL) }
    }
    func databaseDidCommit(_ db: GRDB.Database) { changed = false }
    func databaseDidRollback(_ db: GRDB.Database) { changed = false }
  }
  private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int] = [], last = 50
    var gone: [Int] { lock.withLock { counts } }
    /// Being told again of the same clips changes nothing: the Library asks which are new.
    func tell(_ gone: Int) { lock.withLock { if gone != last { counts.append(gone); last = gone } } }
  }
  private let store: ClipStore, disk = Disk(), ids: [ItemID], kept: ItemID
  /// While it is lent, removals go in parts, as they do once a full disk refused them. This disk has room.
  private let room: DiskReserve.Loan
  init() throws {
    let store = try freshStore(), clock = Clock()
    func add(_ n: Int) throws -> ItemID {
      try #require(try store.copyText("synthetic \(n) " + Synthetic.text(length: 5_000, seed: UInt64(n)), clock: clock).itemID)
    }
    ids = try (0..<120).map(add)
    kept = try add(120)
    self.store = store
    store.db.add(transactionObserver: disk, extent: .databaseLifetime)
    room = store.reserve.borrow()
  }
  private var gone: Int { get throws { try store.missingClips(Set(ids.map(\.rawValue))).count } }
  private func shown(_ store: ClipStore) throws -> [ItemID] { try store.allItems(.text).map(\.id) }
  private func files(_ store: ClipStore) -> Int { filesUnder(store.directory).filter { $0.lastPathComponent.count == 64 }.count }

  /// The delete is cut short after a part, and Undo is refused too.
  private func cutShort(_ told: Told) throws {
    let token = try store.stageDelete(ids, asked: true)
    disk.fill { $0 != 1 }
    #expect(throws: (any Error).self) { try store.commitStagedDelete(token: token) }
    #expect(throws: (any Error).self) { try store.undoStagedDelete(token: token) }
    store.finishLater(token: token) { [store, ids] in
      told.tell((try? store.missingClips(Set(ids.map(\.rawValue))).count) ?? -1)
    }
    #expect(try gone == 50 && shown(store) == [kept], "control: a part is gone and the rest is hidden")
  }

  @Test("A later try that is cut short tells of its part, and the last one of the rest")
  func again() throws {
    let told = Told()
    try cutShort(told)
    store.finishRemovals()
    #expect(try gone == 50 && told.gone.isEmpty, "nothing went, so nobody hears of any")
    disk.fill { $0 != 1 }
    store.finishRemovals()
    #expect(try gone == 100 && shown(store) == [kept] && store.hasUnfinishedRemovals)
    #expect(told.gone == [100])
    room.end()
    disk.fill { _ in false }
    store.finishRemovals()
    #expect(try gone == 120 && shown(store) == [kept] && !store.hasUnfinishedRemovals && files(store) == 1)
    #expect(told.gone == [100, 120])
  }

  @Test("Killed between the part and the rest: the next start shows none of them and keeps no file")
  func killed() throws {
    try cutShort(Told())
    let next = try ClipStore(directory: store.directory)
    #expect(try shown(next) == [kept] && files(next) == 1)
    #expect(try next.missingClips(Set(ids.map(\.rawValue))).count == 120)
  }
}
