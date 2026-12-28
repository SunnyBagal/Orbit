import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// On a full disk a clear goes in parts of 50. Another program that has the history open can pin a clip in between.
/// All content is made up.
@Suite("A pin that comes during a clear")
struct PinDuringClearTests {
  /// Runs `action` after the first write that it sees.
  private final class AfterFirstPart: TransactionObserver, @unchecked Sendable {
    private let action: () -> Void
    private var changed = false, done = false
    init(_ action: @escaping () -> Void) { self.action = action }
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) { changed = true }
    func databaseDidCommit(_ db: GRDB.Database) {
      guard changed, !done else { return }
      done = true
      action()
    }
    func databaseDidRollback(_ db: GRDB.Database) { changed = false }
  }

  @Test("Clear History keeps it, and Clear All takes it as any pin", arguments: [true, false])
  func pinned(_ keepsPins: Bool) throws {
    let clock = Clock(), store = try freshStore()
    for n in 0..<170 { _ = try store.copyText("synthetic \(n)", clock: clock) }
    let other = try ClipStore(directory: store.directory)
    // In the order in which the clear takes them.
    let all = try store.db.read { try String.fetchAll($0, sql: "SELECT id FROM item" + (keepsPins ? " WHERE pinOrder IS NULL" : "")) }.map { ItemID($0) }
    var isPinned = false
    // After 50 of 170, whichever end they are taken from, the clip in the middle still waits for its part.
    let room = store.reserve.borrow()
    let observer = AfterFirstPart { isPinned = (try? other.pin(all[85])) != nil }
    store.db.add(transactionObserver: observer, extent: .databaseLifetime)
    if keepsPins { try store.clearHistory() } else { try store.clearAll() }
    withExtendedLifetime(room) {}
    #expect(isPinned, "control: the pin came in between")
    #expect(try store.allItems(.text).map(\.id) == (keepsPins ? [all[85]] : []))
  }
}
