@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// `ClipStore.deleteLastHour(endingAt:)`: which items go, and that it cleans up like Clear.
/// Everything copied here is synthetic.
@Suite("Delete Last Hour")
struct DeleteLastHourTests {
  private static let end: TimeInterval = 1_800_000_000
  private let instant = Date(timeIntervalSince1970: end)

  /// Copies at chosen instants. Each copy is a new pasteboard change.
  private final class Copier {
    let store: ClipStore
    private var changeCount = 0
    init(_ store: ClipStore) { self.store = store }

    func callAsFunction(_ text: String, at date: Date, extra: [(String, Provider)] = []) throws -> ItemID {
      changeCount += 1
      let snapshot = RecordingSnapshot(changeCount: changeCount, [(T.plainText, .text(text))] + extra)
      return try #require(store.ingest(
        snapshot, context: CaptureContext(frontmostAppBundleID: "com.example.app", now: date)).itemID)
    }
  }

  private func at(_ offset: TimeInterval) -> Date { instant.addingTimeInterval(offset) }

  private func ids(_ store: ClipStore, _ panel: Panel = .text) throws -> Set<ItemID> {
    Set(try store.page(panel, limit: 50).items.map(\.id))
  }

  /// Both search paths: FTS for three or more characters, LIKE for two.
  private func expectSearch(_ store: ClipStore, _ query: String, finds expected: Set<ItemID>) throws {
    for text in [query, String(query.prefix(2))] {
      let result = try store.search(text, in: .text, limit: 50)
      let matches = Set((result.pins + result.unpinned.items).map(\.id)) == expected
      #expect(matches)
    }
  }

  /// Every table that hangs off `item` holds exactly the surviving rows.
  private func expectConsistent(_ store: ClipStore, itemCount: Int) throws {
    try store.db.read { db in
      let items = try String.fetchAll(db, sql: "SELECT id FROM item ORDER BY id")
      let owners = try String.fetchAll(db, sql: "SELECT DISTINCT itemId FROM representation ORDER BY itemId")
      let searched = try String.fetchAll(db, sql: "SELECT itemId FROM item_search ORDER BY itemId")
      let mapped = try Int64.fetchAll(db, sql: "SELECT ftsRowid FROM item_search ORDER BY ftsRowid")
      let indexed = try Int64.fetchAll(db, sql: "SELECT rowid FROM item_fts ORDER BY rowid")
      let counted = try Int.fetchOne(db, sql: "SELECT SUM(itemCount) FROM panel_stats") ?? 0
      let consistent = owners == items && searched == items && mapped == indexed && counted == items.count
      #expect(items.count == itemCount)
      #expect(consistent)
    }
  }

  // MARK: Which items go

  /// Whole, fractional, and an instant finer than the stored column can hold.
  @Test("Both ends are inclusive to the last stored digit", arguments: [
    Date(timeIntervalSince1970: end),
    Date(timeIntervalSince1970: end + 0.123456),
    Date(timeIntervalSince1970: end + 0.999999),
    Date(timeIntervalSinceReferenceDate: (end - 978_307_200 + 0.1).nextUp),
    Date(timeIntervalSinceReferenceDate: (end - 978_307_200 + 0.1).nextDown),
  ])
  func fractionalBoundaries(_ instant: Date) throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let copy = Copier(store)
    let upper = instant.timeIntervalSince1970
    let lower = upper - 3_600
    let before = try copy("kept just before", at: Date(timeIntervalSince1970: lower.nextDown))
    _ = try copy("gone at the start", at: instant.addingTimeInterval(-3_600))
    _ = try copy("gone just inside the start", at: Date(timeIntervalSince1970: lower.nextUp))
    _ = try copy("gone just inside the end", at: Date(timeIntervalSince1970: upper.nextDown))
    _ = try copy("gone at the end", at: instant)
    let after = try copy("kept just after", at: Date(timeIntervalSince1970: upper.nextUp))

    // The setup is only meaningful if the column kept all six instants apart.
    let stored = try store.db.read { db in
      try Double.fetchAll(db, sql: "SELECT lastCopiedAt FROM item ORDER BY lastCopiedAt")
    }
    try #require(stored == [lower.nextDown, lower, lower.nextUp, upper.nextDown, upper, upper.nextUp])

    try store.deleteLastHour(endingAt: instant)
    let exact = try ids(store) == [before, after]
    #expect(exact)
    try expectConsistent(store, itemCount: 2)
  }

  @Test("The latest copy decides, and an item goes or stays as a whole")
  func latestCopyDecides() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let copy = Copier(store)
    let payload = Synthetic.bytes(count: 8_192, seed: 331)
    // First copied long ago, copied again inside the hour: gone, large payload included.
    let recopied = try copy("gone recopied", at: at(-90_000), extra: [("com.example.blob", .bytes(payload))])
    let sameRow = try copy("gone recopied", at: at(-30), extra: [("com.example.blob", .bytes(payload))]) == recopied
    try #require(sameRow)
    // Copied inside the hour, then again after the fixed instant: the newer copy stays.
    let newer = try copy("kept newer", at: at(-40))
    let sameNewer = try copy("kept newer", at: at(5)) == newer
    try #require(sameNewer)
    // Pasting from Orbit moves an old item into the hour without a new capture.
    let pasted = try copy("gone pasted", at: at(-90_000))
    try store.recordOwnWrite(itemID: pasted, changeCount: 900)
    let touch = try store.ingest(RecordingSnapshot(changeCount: 900, [(T.plainText, .text("gone pasted"))]),
                                 context: CaptureContext(frontmostAppBundleID: nil, now: at(-20)))
    let touched = touch == .ownWriteTouched(pasted)
    try #require(touched)
    try #require(try store.diskUsage().blobFileCount == 1)

    try store.deleteLastHour(endingAt: instant)
    let exact = try ids(store) == [newer]
    #expect(exact)
    #expect(try store.summary(newer).numberOfCopies == 2)
    #expect(try store.diskUsage().blobFileCount == 0)
    try expectSearch(store, "gone", finds: [])
    try expectSearch(store, "kept", finds: [newer])
    try expectConsistent(store, itemCount: 1)

    // Copying the same content again is a new item, not a revival of the deleted one.
    let fresh = try copy("gone recopied", at: at(10))
    #expect(fresh != recopied)
    #expect(try store.summary(fresh).numberOfCopies == 1)
    try expectSearch(store, "gone", finds: [fresh])
  }

  @Test("Pins stay with their order; an unpinned item is ordinary again; a repeat changes nothing")
  func pinsRepeatAndReopen() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let pins: [ItemID]
    let survivors: Set<ItemID>
    let before: [ItemSummary]
    do {
      let store = try ClipStore(directory: directory)
      let copy = Copier(store)
      let first = try copy("kept first", at: at(-10))
      let second = try copy("kept second", at: at(-3_600))
      let third = try copy("kept third", at: at(0))
      let unpinned = try copy("gone unpinned", at: at(-15))
      for id in [first, unpinned, second, third] { try store.pin(id) }
      try store.movePin(third, by: -2)
      try store.unpin(unpinned)
      let old = try copy("kept old", at: at(-7_200))
      let future = try copy("kept future", at: at(7_200))
      before = try store.pins(.text)
      pins = before.map(\.id)
      survivors = [first, second, third, old, future]
      let ordered = pins == [first, third, second]
      try #require(ordered)

      for _ in 0..<2 {
        try store.deleteLastHour(endingAt: instant)
        let exact = try ids(store) == survivors
        let pinsUnchanged = try store.pins(.text) == before
        #expect(exact)
        #expect(pinsUnchanged)
        try expectConsistent(store, itemCount: 5)
      }
    }
    let reopened = try ClipStore(directory: directory)
    let exact = try ids(reopened) == survivors
    let pinsUnchanged = try reopened.pins(.text) == before
    #expect(exact)
    #expect(pinsUnchanged)
    try expectSearch(reopened, "kept", finds: survivors)
    try expectSearch(reopened, "gone", finds: [])
    try expectConsistent(reopened, itemCount: 5)
  }

  @Test("Pins and copies committed while the call waits its turn are respected")
  func decidesInsideTheSerializedWrite() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let copy = Copier(store)
    let pinnedLate = try copy("kept pinned late", at: at(-10))
    let copiedLate = try copy("kept copied late", at: at(-20))
    let movedIn = try copy("gone moved in", at: at(-7_200))
    let instant = instant
    let called = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let failed = Flag()

    try store.db.write { db in
      Thread.detachNewThread {
        called.signal()
        do { try store.deleteLastHour(endingAt: instant) } catch { failed.set() }
        finished.signal()
      }
      called.wait()
      // The store's queue is held here, so the delete can't have run yet.
      #expect(finished.wait(timeout: .now() + .milliseconds(100)) == .timedOut)
      try db.execute(sql: "UPDATE item SET pinOrder = 1 WHERE id = ?", arguments: [pinnedLate.rawValue])
      for (id, offset) in [(copiedLate, 1.0), (movedIn, -5.0)] {
        try db.execute(sql: "UPDATE item SET lastCopiedAt = ? WHERE id = ?",
                       arguments: [Self.end + offset, id.rawValue])
      }
    }
    try #require(finished.wait(timeout: .now() + .seconds(60)) == .success)
    #expect(!failed.isSet)
    let exact = try ids(store) == [pinnedLate, copiedLate]
    #expect(exact)
    try expectConsistent(store, itemCount: 2)
  }

  // MARK: Payloads and the WAL

  @Test("Shared image bytes and their thumbnail stay for a survivor; unshared ones go")
  func sharedPayloads() async throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    let copy = Copier(store)
    let shared = Synthetic.image(width: 120, height: 90, format: .png, seed: 332)
    let unshared = Synthetic.image(width: 120, height: 90, format: .png, seed: 333)
    let older = try copy("kept image", at: at(-7_200), extra: [(T.png, .bytes(shared))])
    let sharing = try copy("gone image", at: at(-60), extra: [(T.png, .bytes(shared))])
    let alone = try copy("gone image alone", at: at(-50), extra: [(T.png, .bytes(unshared))])
    let text = try copy("gone text", at: at(-40))
    try await store.drainBackgroundWork()
    let setUp = try ids(store, .images) == [older, sharing, alone] && ids(store) == [text]
    try #require(setUp)
    let thumbnails = directory.appendingPathComponent("thumbnails")
    try #require(try store.diskUsage().blobFileCount == 2)
    try #require(filesUnder(thumbnails).count == 2)

    try store.deleteLastHour(endingAt: instant)
    for panelsMatch in [try ids(store, .images) == [older], try ids(store).isEmpty] { #expect(panelsMatch) }
    let usage = try store.diskUsage()
    #expect(usage.blobFileCount == 1)
    #expect(usage.orphanBlobCount == 0)
    #expect(filesUnder(thumbnails).count == 1)
    #expect(try store.thumbnailURL(older) != nil)
    let intact = try store.representations(older).contains { $0.type == T.png && $0.data == shared }
    #expect(intact)
    try expectConsistent(store, itemCount: 1)
  }

  @Test("Deleted text leaves the database and WAL; a busy reader only delays that")
  func checkpointAndRetry() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let copy = Copier(store)
    let plain = "Synthetic hour \(UUID())"
    _ = try copy(plain, at: at(-5))
    try #require(try holds(plain, "orbit.sqlite-wal", in: store))
    try store.deleteLastHour(endingAt: instant)
    #expect(try !holds(plain, "orbit.sqlite", in: store))
    #expect(try Data(contentsOf: store.directory.appendingPathComponent("orbit.sqlite-wal")).isEmpty)

    let busy = "Synthetic busy hour \(UUID())"
    let id = try copy(busy, at: at(-4))
    try #require(try holds(busy, "orbit.sqlite-wal", in: store))
    var configuration = Configuration()
    configuration.readonly = true
    let reader = try DatabaseQueue(path: store.directory.appendingPathComponent("orbit.sqlite").path,
                                   configuration: configuration)
    try reader.read { db in
      try #require(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item") == 1)
      try store.deleteLastHour(endingAt: instant)
      #expect(throws: ClipCoreError.unknownItem(id)) { try store.summary(id) }
      // Without this the retry below would prove nothing.
      #expect(try holds(busy, "orbit.sqlite-wal", in: store))
    }
    try store.deleteLastHour(endingAt: instant)
    #expect(try !holds(busy, "orbit.sqlite", in: store))
    #expect(try !holds(busy, "orbit.sqlite-wal", in: store))
  }

  private func holds(_ marker: String, _ file: String, in store: ClipStore) throws -> Bool {
    try Data(contentsOf: store.directory.appendingPathComponent(file)).range(of: Data(marker.utf8)) != nil
  }

  // MARK: Failures

  @Test("A delete that fails partway or can't start removes nothing, and works when repeated")
  func failedDeleteChangesNothing() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let copy = Copier(store)
    let blob = Synthetic.bytes(count: 8_192, seed: 334)
    let items = Set(try (1...4).map {
      try copy("gone \($0)", at: at(-Double($0)), extra: [("com.example.blob", .bytes(blob))])
    })
    let other = try DatabaseQueue(path: store.directory.appendingPathComponent("orbit.sqlite").path)

    // Fails on the last of the four rows, after the others were deleted in the transaction.
    try other.write { db in
      try db.execute(sql: """
        CREATE TRIGGER synthetic_fault AFTER DELETE ON item WHEN (SELECT COUNT(*) FROM item) = 0
        BEGIN SELECT RAISE(ABORT, 'synthetic'); END
        """)
    }
    #expect(throws: DatabaseError.self) { try store.deleteLastHour(endingAt: instant) }
    try expectUntouched(store, items)
    try other.write { db in try db.execute(sql: "DROP TRIGGER synthetic_fault") }

    // Another connection holds the write lock.
    try other.write { db in
      try db.execute(sql: "UPDATE item SET numberOfCopies = numberOfCopies")
      #expect(throws: DatabaseError.self) { try store.deleteLastHour(endingAt: instant) }
    }
    try expectUntouched(store, items)

    try store.deleteLastHour(endingAt: instant)
    #expect(try ids(store).isEmpty)
    #expect(try store.diskUsage().blobFileCount == 0)
    try expectConsistent(store, itemCount: 0)
  }

  private func expectUntouched(_ store: ClipStore, _ items: Set<ItemID>) throws {
    let unchanged = try ids(store) == items
    #expect(unchanged)
    #expect(try store.diskUsage().blobFileCount == 1)
    #expect(try store.diskUsage().orphanBlobCount == 0)
    try expectSearch(store, "gone", finds: items)
    try expectConsistent(store, itemCount: items.count)
  }

  @Test("If a file can't be removed the items are still gone, and a repeat removes it")
  func failedUnlinkIsRetried() throws {
    try #require(geteuid() != 0, "root ignores the folder permission this fault relies on")
    let store = try freshStore()
    let blobs = store.directory.appendingPathComponent("blobs")
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path)
      try? FileManager.default.removeItem(at: store.directory)
    }
    let copy = Copier(store)
    _ = try copy("gone payload", at: at(-5),
                 extra: [("com.example.blob", .bytes(Synthetic.bytes(count: 8_192, seed: 335)))])
    try #require(try store.diskUsage().blobFileCount == 1)

    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blobs.path)
    var failure: StorageFailure?
    do { try store.deleteLastHour(endingAt: instant) } catch { failure = StorageFailure(error) }
    #expect(failure == .noPermission)
    #expect(try ids(store).isEmpty)
    #expect(try store.diskUsage().orphanBlobCount == 1)
    try expectConsistent(store, itemCount: 0)

    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path)
    try store.deleteLastHour(endingAt: instant)
    #expect(try store.diskUsage().blobFileCount == 0)
  }

  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
  }
}
