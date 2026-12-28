import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The note that a clear didn't finish: the next start reads it and asks. All content is made up.
@Suite("The note about a clear that didn't finish")
struct UnfinishedClearTests {
  /// Copies the store as it is after its next write.
  private final class Killer: TransactionObserver, @unchecked Sendable {
    let store: URL, copy: URL
    private var changed = false, done = false
    init(store: URL, copy: URL) { (self.store, self.copy) = (store, copy) }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }
    func databaseDidCommit(_ db: GRDB.Database) {
      guard changed, !done else { return }
      done = true
      try? FileManager.default.copyItem(at: store, to: copy)
    }
    func databaseDidRollback(_ db: GRDB.Database) { changed = false }
  }

  private let clock = Clock()

  /// 70 clips, one of them pinned, and a clear in parts of 50 that was killed after its first part.
  private func killed(keepsPins: Bool) throws -> ClipStore {
    let first = try freshStore()
    for n in 0..<70 { _ = try first.copyText("synthetic \(n)", clock: clock) }
    try first.pin(try #require(try first.allItems(.text).first).id)
    let copy = try makeTemporaryStoreDirectory().appendingPathComponent("killed")
    let killer = Killer(store: first.directory, copy: copy), room = first.reserve.borrow()
    first.db.add(transactionObserver: killer, extent: .databaseLifetime)
    if keepsPins { try first.clearHistory() } else { try first.clearAll() }
    withExtendedLifetime(room) {}
    #expect(try first.unfinishedClear() == nil, "control: this one finished")
    return try ClipStore(directory: copy)
  }

  @Test("it names the clear and how many clips are left, also at a second start", arguments: [false, true])
  func names(_ keepsPins: Bool) throws {
    let store = try killed(keepsPins: keepsPins)
    for store in [store, try ClipStore(directory: store.directory)] {
      let note = try #require(try store.unfinishedClear())
      #expect(note.command == (keepsPins ? .clearHistory : .clearAll))
      #expect(note.clipsLeft == (keepsPins ? 19 : 20))
    }
  }

  @Test("an ordinary clear ends it, whichever it is", arguments: [false, true])
  func cleared(_ keepsPins: Bool) throws {
    let store = try killed(keepsPins: false)
    if keepsPins { try store.clearHistory() } else { try store.clearAll() }
    #expect(try store.unfinishedClear() == nil)
    #expect(try ClipStore(directory: store.directory).unfinishedClear() == nil)
  }

  @Test("keeping the clips ends it and removes none")
  func kept() throws {
    let store = try killed(keepsPins: false)
    store.forgetUnfinishedClear()
    let next = try ClipStore(directory: store.directory)
    #expect(try next.unfinishedClear() == nil)
    #expect(try next.allItems(.text).count == 20)
  }
}
