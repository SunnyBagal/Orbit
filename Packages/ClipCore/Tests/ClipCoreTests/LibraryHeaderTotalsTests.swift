import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The numbers in the Library's header come from SQLite's own small tables and indexes, so they
/// don't wait for the count that reads every clip.
@Suite("Library header totals")
struct LibraryHeaderTotalsTests {
  private final class Statements: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []
    func add(_ sql: String) { lock.withLock { seen.append(sql) } }
    var all: [String] { lock.withLock { seen } }
  }

  private func statements(_ store: ClipStore, _ body: () throws -> Void) throws -> [String] {
    let seen = Statements()
    try store.db.writeWithoutTransaction { db in
      db.trace { event in
        if case .statement(let statement) = event { seen.add(statement.sql) }
      }
    }
    defer { try? store.db.writeWithoutTransaction { $0.trace(options: []) } }
    try body()
    return seen.all
  }

  /// Against plain SQL over every clip, and the full count against a tally that never counted before.
  private func expectExact(_ store: ClipStore, _ now: Date, _ step: String) throws {
    let totals = try store.libraryTotals(now: now), stats = try store.libraryStats(now: now, withStorage: false)
    let pending = Set(store.pendingDeleteSnapshot().ids)
    let today = Calendar.current.startOfDay(for: now).timeIntervalSince1970
    let rows = try store.db.read { try Row.fetchAll($0, sql: "SELECT id, panel, lastCopiedAt, pinOrder FROM item") }
      .filter { !pending.contains($0["id"]) }
    #expect(totals.totalItems == rows.count, "\(step): clips")
    #expect(totals.textItems == rows.filter { $0["panel"] == "text" }.count, "\(step): texts")
    #expect(totals.imageItems == rows.filter { $0["panel"] == "images" }.count, "\(step): pictures")
    #expect(totals.pinnedItems == rows.filter { ($0["pinOrder"] as Int?) != nil }.count, "\(step): pins")
    #expect(totals.todayItems == rows.filter { ($0["lastCopiedAt"] as Double) >= today }.count, "\(step): today")
    #expect(stats.totals == totals, "\(step): the full count says the same")
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: Array(pending)) }
    #expect(stats.totalCopies == fresh.copies, "\(step): copies")
    #expect(Dictionary(uniqueKeysWithValues: stats.topApps.map { ($0.bundleID, $0.count) }) == fresh.apps, "\(step): apps")
  }

  @Test("The header's numbers read no clip, and leave the full count undone")
  func readsNoClip() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    for i in 0..<5 { _ = try store.copyText("synthetic header clip \(i)", clock: clock) }
    var totals: LibraryTotals?
    let read = try statements(store) { totals = try store.libraryTotals(now: clock.now) }
    #expect(totals?.totalItems == 5 && totals?.todayItems == 5)
    #expect(!read.contains { $0.contains("numberOfCopies") || $0.contains("title") || $0.contains("sourceApp") })
    let then = try statements(store) { _ = try store.libraryStats(now: clock.now) }
    #expect(then.contains { $0.contains("numberOfCopies") }, "the count was made too early")
  }

  @Test("Exact after copies, pins, deletes, Undo, a limit, and when an app's last clip goes")
  func staysExact() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    try expectExact(store, clock.now, "empty")
    var ids: [ItemID] = []
    for i in 0..<8 {
      let copy = try store.copy([(T.plainText, .text("synthetic exact clip \(i)"))],
                                app: i == 3 ? "com.example.once" : "com.example.often", clock: clock)
      ids.append(try #require(copy.0.itemID))
    }
    let picture = try store.copy([(T.png, .bytes(Synthetic.image(width: 12, height: 12, format: .png, seed: 7)))], clock: clock)
    ids.append(try #require(picture.0.itemID))
    try expectExact(store, clock.now, "copies")
    try store.pin(ids[0])
    try store.pin(ids[8])
    try expectExact(store, clock.now, "pins")
    try store.delete(ids[3])
    try expectExact(store, clock.now, "an app without clips")
    #expect(try store.libraryStats(now: clock.now).topApps.contains { $0.bundleID == "com.example.once" } == false)
    let token = try store.stageDelete([ids[0], ids[4]])
    try expectExact(store, clock.now, "staged")
    _ = try store.commitStagedDelete(token: token)
    try expectExact(store, clock.now, "deleted")
    var limits = Settings()
    limits.historyLimit = 2
    store.update(settings: limits)
    _ = try store.evict(now: clock.now)
    try expectExact(store, clock.now, "limit")
    #expect(try store.libraryTotals(now: clock.now).totalItems == 3, "two and the pinned picture")
    try expectExact(store, clock.now.addingTimeInterval(2 * 86_400), "two days later")
  }

  @Test("The Library's count leaves the stored files alone, and the size is still right when asked for")
  func sizeOnlyWhenAsked() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    _ = try store.copyText("synthetic size clip", clock: clock)
    store.blobs.forgetTotalBytes()
    _ = try store.libraryStats(now: clock.now, withStorage: false)
    // A file that came past the store is counted only by a look at the folder after this.
    let stray = store.directory.appendingPathComponent("blobs").appendingPathComponent(String(repeating: "a", count: 64))
    try Data(count: 5_000).write(to: stray)
    let whole = try store.libraryStats(now: clock.now)
    #expect(whole.storageBytes == (try store.libraryStorageBytes()))
    #expect(whole.storageBytes >= 5_000 && store.blobs.totalBytes() == 5_000, "the folders were read before the size was asked for")
  }
}
