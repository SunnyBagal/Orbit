import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The clock was ahead and is set right. The copies after that have earlier dates than the one before, and
/// the limits still remove clips in the order they came, also after a restart.
@Suite("A corrected clock and a restart")
struct ClockCorrectedRestartTests {
  private static let start = Date(timeIntervalSince1970: 1_800_000_000)
  private let directory: URL
  init() throws { directory = try makeTemporaryStoreDirectory("clock-restart") }

  private func open(limit: Int) throws -> ClipStore {
    var settings = Settings()
    settings.historyLimit = limit
    return try ClipStore(directory: directory, settings: settings)
  }
  private func save(_ store: ClipStore, _ n: Int, _ offset: TimeInterval) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic \(n)"))])
    return try #require(try store.ingest(snapshot, context: CaptureContext(now: Self.start + offset)).itemID)
  }

  @Test("The clip from the wrong time goes first, then the others in their order")
  func order() throws {
    var store = try open(limit: 10), clips = [try save(store, 0, 86_400)]
    for n in 1...4 { clips.append(try save(store, n, Double(n))) }
    store = try open(limit: 10)
    #expect(store.misdated.map(\.id) == clips.dropFirst().map(\.rawValue))
    clips.append(try save(store, 5, 5))
    store = try open(limit: 3)
    #expect(try store.enforceLimits(now: Self.start + 6) == Array(clips.prefix(3)))
  }

  @Test("Once every clip is in order again, nothing is left to remember")
  func forgotten() throws {
    var store = try open(limit: 2)
    for n in 0..<4 {
      _ = try save(store, n, n == 0 ? 86_400 : Double(n))
      _ = try store.enforceLimits(now: Self.start + Double(n))
    }
    #expect(store.misdated.isEmpty)
    store = try open(limit: 2)
    #expect(store.misdated.isEmpty)
    #expect(try store.db.read { try !$0.tableExists("misdated") })
  }

  /// Refuses the next commit, after everything in it was written.
  private final class Refusal: TransactionObserver {
    struct Refused: Error {}
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseWillCommit() throws { throw Refused() }
    func databaseDidCommit(_ db: Database) {}
    func databaseDidRollback(_ db: Database) {}
  }

  @Test("A copy whose write is rolled back isn't noted, and the next one is saved and noted")
  func rolledBack() throws {
    let store = try open(limit: 10), refusal = Refusal()
    _ = try save(store, 0, 86_400)
    store.db.add(transactionObserver: refusal, extent: .databaseLifetime)
    #expect(throws: (any Error).self) { try save(store, 1, 1) }
    store.db.remove(transactionObserver: refusal)
    #expect(try store.page(.text).items.count == 1, "control: it wasn't saved")
    #expect(store.misdated.isEmpty)
    let next = try save(store, 2, 2)
    #expect(try open(limit: 10).misdated.map(\.id) == [next.rawValue])
  }
}
