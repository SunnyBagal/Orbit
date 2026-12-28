import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// On a full disk a clear goes in parts. Whether it was refused or Orbit didn't live to finish it: nothing more goes
/// unless the person says so. All content is made up.
@Suite("A clear that was cut short")
struct KilledClearTests {
  /// Refuses the writes it is asked to, by their number, and copies the store as it is after the first one.
  private final class Disk: TransactionObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var number = 0, isFull: (Int) -> Bool = { _ in false }, onFirst: () -> Void = {}, changed = false
    func fill(_ isFull: @escaping (Int) -> Bool, onFirst: @escaping () -> Void = {}) {
      lock.withLock { (number, self.isFull, self.onFirst) = (0, isFull, onFirst) }
    }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }
    func databaseWillCommit() throws {
      guard changed else { return }
      if lock.withLock({ number += 1; return isFull(number) }) { throw DatabaseError(resultCode: .SQLITE_FULL) }
    }
    func databaseDidCommit(_ db: GRDB.Database) {
      guard changed else { return }
      changed = false
      if lock.withLock({ number == 1 }) { onFirst() }
    }
    func databaseDidRollback(_ db: GRDB.Database) { changed = false }
  }

  private let store: ClipStore, disk = Disk(), clock = Clock(), pins: [ItemID], count = 170
  /// While it is lent, removals go in parts, as they do once a full disk refused them. This disk has room.
  private let room: DiskReserve.Loan

  init() throws {
    let store = try freshStore()
    var ids: [ItemID] = []
    for n in 0..<count {
      ids.append(try #require(try store.copyText("synthetic \(n) " + Synthetic.text(length: 5_000, seed: UInt64(n)), clock: clock).itemID))
    }
    pins = [ids[3], ids[100]]
    for id in pins { try store.pin(id) }
    self.store = store
    store.db.add(transactionObserver: disk, extent: .databaseLifetime)
    room = store.reserve.borrow()
  }

  private func shown(_ store: ClipStore) throws -> Set<ItemID> { Set(try store.allItems(.text).map(\.id)) }
  private func files(_ store: ClipStore) -> Int { filesUnder(store.directory).filter { $0.lastPathComponent.count == 64 }.count }

  @Test("killed after the first part: the next start removes nothing by itself", arguments: [false, true])
  func killed(_ keepsPins: Bool) throws {
    let copy = try makeTemporaryStoreDirectory().appendingPathComponent("killed")
    defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
    disk.fill({ _ in false }, onFirst: { [store] in try? FileManager.default.copyItem(at: store.directory, to: copy) })
    if keepsPins { try store.clearHistory() } else { try store.clearAll() }
    #expect(try shown(store) == (keepsPins ? Set(pins) : []), "control: nobody killed this one")
    let next = try ClipStore(directory: copy)
    #expect(try shown(next).count == count - 50)
    #expect(files(next) == count - 50, "the files of the first part are gone, the others are there")
  }

  /// The second part is refused, and so is every write after it, also the one that takes the note back.
  private func refuse(keepsPins: Bool = false) throws -> Set<ItemID> {
    disk.fill { $0 != 1 }
    #expect(throws: (any Error).self) { if keepsPins { try store.clearHistory() } else { try store.clearAll() } }
    disk.fill { _ in false }
    let left = try shown(store)
    #expect(left.count == count - 50)
    return left
  }

  @Test("refused: the person was told and may keep the rest, so the next start removes nothing")
  func refused() throws {
    let left = try refuse()
    #expect(try shown(try ClipStore(directory: store.directory)) == left)
  }

  @Test("a copy made after a refused clear stays, also beside a clip that is dated years ahead")
  func datedAhead() throws {
    let (number, now) = clock.tick()
    _ = try store.ingest(RecordingSnapshot(changeCount: number, [(T.plainText, .text("synthetic, dated ahead"))]),
                         context: CaptureContext(now: now + 4 * 365 * 86_400))
    disk.fill { $0 != 1 }
    #expect(throws: (any Error).self) { try store.clearAll() }
    disk.fill { _ in false }
    let fresh = try #require(try store.copyText("synthetic, made after the refusal", clock: clock).itemID)
    #expect(try shown(try ClipStore(directory: store.directory)).contains(fresh))
  }

  @Test("a pin that Clear History spared stays when it is unpinned later")
  func unpinnedLater() throws {
    _ = try refuse(keepsPins: true)
    try store.unpin(pins[0])
    #expect(try shown(try ClipStore(directory: store.directory)).contains(pins[0]))
  }
}
