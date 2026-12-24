import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The Library's sidebar counts after a change: exact, and read from the changed clips only.
/// Work is counted in statements that read the whole history, not in time.
@Suite("Library tally")
struct LibraryTallyTests {
  private final class Scans: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
    func reset() { lock.withLock { count = 0 } }
  }

  private func fill(_ store: ClipStore, _ clock: Clock) throws -> [ItemID] {
    let entries: [[(String, Provider)]] = [
      [(T.plainText, .text("https://example.com/tally"))],
      [(T.plainText, .text("git status --short"))],
      [(T.plainText, .text(String(repeating: "A longer synthetic paragraph. ", count: 8)))],
      [(T.plainText, .text("short phrase"))],
      [(T.fileURL, .bytes(Synthetic.fileURL("/tmp/orbit-synthetic/tally.pdf")))],
      [(T.png, .bytes(Synthetic.image(width: 12, height: 12, format: .png, seed: 5)))],
    ]
    return try entries.enumerated().map { index, reps in
      try #require(try store.copy(reps, app: index % 2 == 0 ? "com.example.even" : nil, clock: clock).0.itemID)
    }
  }

  /// What a store that never counted before says about the same history.
  private func expectFreshAnswer(_ store: ClipStore, _ step: String) throws {
    let known = try store.libraryCategoryCounts(), stats = try store.libraryStats()
    store.invalidateLibraryAggregatesCache()
    let counted = try store.libraryStats()
    let pending = store.pendingDeleteSnapshot().ids
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: pending) }
    #expect(known == fresh.categories, "\(step): categories")
    #expect(counted.totalCopies == fresh.copies && stats.totalCopies == fresh.copies, "\(step): copies")
    #expect(Dictionary(uniqueKeysWithValues: stats.topApps.map { ($0.bundleID, $0.count) }) == fresh.apps, "\(step): apps")
    #expect(known.values.reduce(0, +) == stats.totalItems, "\(step): total")
  }

  @Test("After a copy, neither the stats nor the category counts read the history again")
  func copyDoesNotRecount() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock(), scans = Scans()
    _ = try fill(store, clock)
    #expect(try store.libraryCategoryCounts().count == 6)
    try store.db.writeWithoutTransaction { db in
      db.trace { event in
        guard case .statement(let statement) = event else { return }
        let sql = statement.sql.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if sql.contains("GROUP BY sourceApp") || (sql.contains("item.title") || sql.contains("title,")) && !sql.contains("WHERE rowid") && !sql.hasPrefix("INSERT") && !sql.hasPrefix("UPDATE") { scans.add() }
      }
    }
    for index in 0..<3 {
      _ = try store.copyText("synthetic new clip \(index)", clock: clock)
      _ = try store.libraryStats()
      #expect(try store.libraryCategoryCounts()[.snippets] == 2 + index)
    }
    #expect(scans.value == 0, "\(scans.value) reads of the whole history for 3 copies")
  }

  @Test("Every kind of change leaves the counts equal to a full count")
  func countsStayExact() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let ids = try fill(store, clock)
    try expectFreshAnswer(store, "first")
    _ = try store.copyText("short phrase", clock: clock, app: "com.example.other")
    try expectFreshAnswer(store, "copied again from another app")
    let token = try store.stageDelete([ids[0], ids[5]])
    try expectFreshAnswer(store, "staged delete")
    _ = try store.undoStagedDelete(token: token)
    try expectFreshAnswer(store, "undo")
    let last = try store.stageDelete([ids[1]])
    _ = try store.commitStagedDelete(token: last)
    try expectFreshAnswer(store, "staged delete made final")
    let newest = try #require(try store.copyText("a clip at the end", clock: clock).itemID)
    try expectFreshAnswer(store, "copy")
    try store.delete(newest)
    _ = try store.copyText("swift build -c release", clock: clock)
    try expectFreshAnswer(store, "the deleted clip's row used again")
    struct Stop: Error {}
    #expect(throws: Stop.self) {
      try store.db.write { db in
        try db.execute(sql: "DELETE FROM item")
        throw Stop()
      }
    }
    try expectFreshAnswer(store, "rolled back")
    try store.pin(ids[2])
    try store.clearHistory()
    try expectFreshAnswer(store, "clear keeping pins")
    #expect(try store.libraryCategoryCounts() == [.notes: 1])
    try store.clearAll()
    #expect(try store.libraryCategoryCounts().isEmpty)
  }

  @Test("Pins, limits and a restart leave the counts equal to a full count")
  func countsAfterPinsLimitsAndRestart() throws {
    var settings = Settings()
    settings.historyLimit = 4
    var store = try freshStore()
    let directory = store.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = Clock()
    let ids = try fill(store, clock)
    try expectFreshAnswer(store, "first")
    try store.pin(ids[0])
    try expectFreshAnswer(store, "pin")
    try store.unpin(ids[0])
    try expectFreshAnswer(store, "unpin")
    try store.pin(ids[0])
    store = try ClipStore(directory: directory, settings: settings)
    try expectFreshAnswer(store, "restart")
    #expect(try store.enforceLimits(now: clock.now) == [ids[1]])
    try expectFreshAnswer(store, "history limit")
    #expect(try store.libraryCategoryCounts()[.code] == nil)
    _ = try store.copyText("synthetic after the limit", clock: clock)
    #expect(try store.enforceLimits(now: clock.now) == [ids[2]])
    try expectFreshAnswer(store, "copy at the limit")
  }

  @Test("A write by another connection makes the next count a full one")
  func otherConnection() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    let ids = try fill(store, clock)
    #expect(try store.libraryCategoryCounts()[.links] == 1)
    try await store.drainBackgroundWork()
    var patient = Configuration()
    patient.busyMode = .timeout(5)
    let other = try DatabaseQueue(path: store.directory.appendingPathComponent("orbit.sqlite").path, configuration: patient)
    try await other.write { try $0.execute(sql: "UPDATE item SET title = 'plain words' WHERE id = ?", arguments: [ids[0].rawValue]) }
    #expect(try store.libraryCategoryCounts()[.links] == nil)
    #expect(try store.libraryCategoryCounts()[.snippets] == 2)
  }
}
