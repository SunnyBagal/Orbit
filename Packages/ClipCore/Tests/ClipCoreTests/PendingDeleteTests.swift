@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

@Suite("Library pending delete staging, undo, commit, and crash recovery")
struct PendingDeleteTests {
  private func ingestText(
    _ store: ClipStore,
    _ text: String,
    changeCount: Int,
    app: String = "com.apple.Notes",
    at date: Date
  ) throws -> ItemID {
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: changeCount, [(PasteboardTypes.plainText, .text(text))]),
      context: CaptureContext(frontmostAppBundleID: app, now: date)
    )
    guard case .stored(let id) = outcome else {
      throw ClipCoreError.notImplemented("expected .stored")
    }
    return id
  }

  private func ingestImage(
    _ store: ClipStore,
    seed: UInt64,
    changeCount: Int,
    at date: Date
  ) throws -> ItemID {
    let png = Synthetic.image(width: 64, height: 48, format: .png, seed: seed)
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: changeCount, [(PasteboardTypes.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.apple.Preview", now: date)
    )
    guard case .stored(let id) = outcome else {
      throw ClipCoreError.notImplemented("expected .stored")
    }
    return id
  }

  private func ftsBlockMatches(_ db: GRDB.Database, _ needle: String) throws -> Int {
    try Int.fetchOne(
      db,
      sql: "SELECT COUNT(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0",
      arguments: [needle]
    ) ?? 0
  }

  @Test("Staging hides text and image items across every ClipStore surface while keeping grdb_migrations == 6")
  func stageHidesAcrossAllSurfaces() async throws {
    let dir = try makeTemporaryStoreDirectory("pending-hide")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let idOld = try ingestText(store, "older survivor alpha", changeCount: 1, at: base)
    let idTarget = try ingestText(store, "staged secret zephyr", changeCount: 2, at: base.addingTimeInterval(10))
    let idNew = try ingestText(store, "newer survivor beta", changeCount: 3, at: base.addingTimeInterval(20))
    let idImage = try ingestImage(store, seed: 42, changeCount: 4, at: base.addingTimeInterval(30))
    try await store.drainBackgroundWork()
    try store.pin(idTarget)

    let token = try store.stageDelete([idTarget, idImage])
    #expect(store.hasPendingDeletes)
    #expect(store.pendingDeleteIDs == Set([idTarget, idImage]))

    // Panel reads
    #expect(try store.page(.text).items.map(\.id) == [idNew, idOld])
    #expect(try store.page(.images).items.isEmpty)
    let snapText = try store.panelDisplaySnapshot(.text, firstVisibleRow: 0, restoring: PanelReloadState(selection: idTarget, firstVisible: nil))
    #expect(snapText.totalRows == 2)
    #expect(snapText.window.rows.map(\.id) == [idNew, idOld])
    #expect(snapText.selectedID == idNew)
    #expect(try store.panelDisplayID(.text, at: 0) == idNew)
    #expect(try store.panelDisplayID(.text, at: 1) == idOld)
    #expect(try store.panelDisplayID(.text, at: 2) == nil)
    let snapImg = try store.panelDisplaySnapshot(.images, firstVisibleRow: 0, restoring: PanelReloadState(selection: idImage, firstVisible: nil))
    #expect(snapImg.totalRows == 0)
    #expect(snapImg.window.rows.isEmpty)
    #expect(try store.pins(.text).isEmpty)
    #expect(try store.quickSlots().map(\.id) == [idNew, idOld])
    #expect(try store.initialSelection()?.id == idNew)

    // Search reads
    let search = try store.search("zephyr", in: .text)
    #expect(search.pins.isEmpty && search.unpinned.items.isEmpty)

    // Library reads & stats
    #expect(try store.libraryPage(filter: LibraryFilter()).items.map(\.id) == [idNew, idOld])
    #expect(try store.libraryPage(filter: LibraryFilter(scope: .pinned)).items.isEmpty)
    #expect(try store.libraryPage(filter: LibraryFilter(query: "zephyr")).items.isEmpty)
    let stats = try store.libraryStats(now: base.addingTimeInterval(60))
    #expect(stats.totalItems == 2)
    #expect(stats.textItems == 2)
    #expect(stats.imageItems == 0)
    #expect(stats.pinnedItems == 0)

    // Direct item, preview, thumbnail, paste & pin mutations must treat staged items as gone
    #expect(throws: ClipCoreError.unknownItem(idTarget)) { _ = try store.summary(idTarget) }
    #expect(throws: ClipCoreError.unknownItem(idTarget)) { _ = try store.representations(idTarget) }
    #expect(throws: ClipCoreError.unknownItem(idTarget)) { _ = try store.writePlan(for: idTarget, mode: .normal) }
    #expect(throws: ClipCoreError.unknownItem(idTarget)) { _ = try store.previewSource(idTarget) }
    #expect(throws: ClipCoreError.unknownItem(idTarget)) { _ = try store.exportableText(for: idTarget) }
    #expect(throws: ClipCoreError.unknownItem(idImage)) { _ = try store.exportableImage(for: idImage) }
    #expect(throws: ClipCoreError.unknownItem(idTarget)) { try store.unpin(idTarget) }
    #expect(try store.thumbnailLookup(idImage) == .unavailable)
    #expect(try await store.waitForThumbnail(idImage) == nil)

    // Schema migration count stays untouched (frozen contract == 6)
    let migrations = try await store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM grdb_migrations") }
    #expect(migrations == 6)

    // Undo restores exact order, pin state, image, stats, and drops pending_delete
    let restored = try store.undoStagedDelete(token: token)
    #expect(Set(restored) == Set([idTarget, idImage]))
    #expect(!store.hasPendingDeletes)
    #expect(try store.page(.text).items.map(\.id) == [idNew, idTarget, idOld])
    #expect(try store.pins(.text).map(\.id) == [idTarget])
    #expect(try store.page(.images).items.map(\.id) == [idImage])
    #expect(try store.search("zephyr", in: .text).pins.map(\.id) == [idTarget])
    _ = try store.writePlan(for: idTarget, mode: .normal)
    if case .ready = try store.thumbnailLookup(idImage) {
    } else {
      Issue.record("expected image thumbnail to be ready again after undo")
    }
    let userVersion = try await store.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }
    let tableExists = try await store.db.read {
      try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete')")
    }
    #expect(userVersion == 0)
    #expect(tableExists == false)
  }

  @Test("Undo restores exact middle pin order and position without copying content")
  func undoRestoresExactPinOrderAndPosition() throws {
    let dir = try makeTemporaryStoreDirectory("pending-pin-order")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let id1 = try ingestText(store, "pin one", changeCount: 1, at: base)
    let id2 = try ingestText(store, "pin two middle", changeCount: 2, at: base.addingTimeInterval(10))
    let id3 = try ingestText(store, "pin three", changeCount: 3, at: base.addingTimeInterval(20))
    try store.pin(id1)
    try store.pin(id2)
    try store.pin(id3)

    let beforeSummary = try store.summary(id2)
    let token = try store.stageDelete([id2])
    #expect(try store.pins(.text).map(\.id) == [id1, id3])

    let restored = try store.undoStagedDelete(token: token)
    #expect(restored == [id2])
    #expect(try store.pins(.text).map(\.id) == [id1, id2, id3])
    #expect(try store.page(.text).items.map(\.id) == [id3, id2, id1])
    #expect(try store.summary(id2) == beforeSummary)
  }

  @Test("Committing a staged delete removes row, blob, sets FTS rebuild flag, and fires singleDeleteHandler")
  func commitDeletesRowBlobAndFTS() async throws {
    let dir = try makeTemporaryStoreDirectory("pending-commit")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let kept = try ingestText(store, String(repeating: "k", count: 30), changeCount: 1, at: base)
    let gone = try ingestText(store, String(repeating: "z", count: 30), changeCount: 2, at: base.addingTimeInterval(10))
    let img = try ingestImage(store, seed: 99, changeCount: 3, at: base.addingTimeInterval(20))
    try await store.drainBackgroundWork()

    final class Counter: @unchecked Sendable {
      let lock = NSLock()
      var handlerCalls = 0
      var commitCalls = 0
    }
    let counter = Counter()
    store.setSingleDeleteHandler { counter.lock.withLock { counter.handlerCalls += 1 } }

    let token = try store.stageDelete([gone, img])
    #expect(counter.lock.withLock { counter.handlerCalls } == 0)

    let committed = try store.commitStagedDelete(token: token, onCommit: {
      counter.lock.withLock { counter.commitCalls += 1 }
    })
    #expect(committed)
    #expect(counter.lock.withLock { counter.commitCalls } == 1)
    #expect(counter.lock.withLock { counter.handlerCalls } == 1)
    #expect(try store.isSearchRebuildPending())

    // Undo after commit cannot resurrect
    #expect(try store.undoStagedDelete(token: token).isEmpty)

    // FTS rewrite removes the deleted terms while keeping the survivor
    #expect(try store.rebuildSearchIndexIfPending())
    let remaining = try await store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") }
    let goneBlocks = try await store.db.read { try ftsBlockMatches($0, "zzz") }
    let keptBlocks = try await store.db.read { try ftsBlockMatches($0, "kkk") }
    let userVersion = try await store.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }
    #expect(remaining == 1)
    #expect(goneBlocks == 0)
    #expect(keptBlocks > 0)
    #expect(userVersion == 0)
    #expect(try store.page(.text).items.map(\.id) == [kept])
    let usage = try store.diskUsage()
    #expect(usage.orphanBlobCount == 0 && usage.blobFileCount == 0)
  }

  @Test("Crash mid-window permanently deletes staged items and scrubs FTS on next launch")
  func crashRecoveryDeletesStagedItemsOnRelaunch() async throws {
    let dir = try makeTemporaryStoreDirectory("pending-crash")
    defer { try? FileManager.default.removeItem(at: dir) }
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let keptID: ItemID
    let crashedID: ItemID
    do {
      let store = try ClipStore(directory: dir)
      keptID = try ingestText(store, String(repeating: "s", count: 30), changeCount: 1, at: base)
      crashedID = try ingestText(store, String(repeating: "q", count: 30), changeCount: 2, at: base.addingTimeInterval(10))
      let img = try ingestImage(store, seed: 7, changeCount: 3, at: base.addingTimeInterval(20))
      try await store.drainBackgroundWork()
      try store.pin(crashedID)
      _ = try store.stageDelete([crashedID, img])
      // Drop store without committing or undoing (simulates SIGKILL / crash mid-window).
    }

    // Reopen store: crash recovery must delete staged rows, blobs, and scrub FTS.
    let reopened = try ClipStore(directory: dir)
    #expect(!reopened.hasPendingDeletes)
    #expect(try reopened.page(.text).items.map(\.id) == [keptID])
    #expect(try reopened.page(.images).items.isEmpty)
    #expect(try reopened.pins(.text).isEmpty)
    #expect(throws: ClipCoreError.unknownItem(crashedID)) { _ = try reopened.summary(crashedID) }
    let rawCount = try await reopened.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") }
    let goneFTS = try await reopened.db.read { try ftsBlockMatches($0, "qqq") }
    let keptFTS = try await reopened.db.read { try ftsBlockMatches($0, "sss") }
    let userVersion = try await reopened.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }
    let pendingTable = try await reopened.db.read {
      try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pending_delete')")
    }
    #expect(rawCount == 1)
    #expect(goneFTS == 0)
    #expect(keptFTS > 0)
    #expect(userVersion == 0)
    #expect(pendingTable == false)
    let usage = try reopened.diskUsage()
    #expect(usage.orphanBlobCount == 0 && usage.blobFileCount == 0)
  }

  @Test("Clear History and Delete Last Hour permanently commit staged items even if pinned or old")
  func clearAndDeleteLastHourCommitStagedItems() throws {
    let dir1 = try makeTemporaryStoreDirectory("pending-clear")
    defer { try? FileManager.default.removeItem(at: dir1) }
    let store1 = try ClipStore(directory: dir1)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let keptPin = try ingestText(store1, "kept pin", changeCount: 1, at: base)
    let stagedPin = try ingestText(store1, "staged pin secret", changeCount: 2, at: base.addingTimeInterval(10))
    try store1.pin(keptPin)
    try store1.pin(stagedPin)
    let token1 = try store1.stageDelete([stagedPin])

    try store1.clearHistory()
    #expect(!store1.hasPendingDeletes)
    #expect(try store1.undoStagedDelete(token: token1).isEmpty)
    #expect(try store1.pins(.text).map(\.id) == [keptPin])
    let raw1 = try store1.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") }
    #expect(raw1 == 1)

    // Delete Last Hour also commits a staged item that is older than 1 hour.
    let dir2 = try makeTemporaryStoreDirectory("pending-hour")
    defer { try? FileManager.default.removeItem(at: dir2) }
    let store2 = try ClipStore(directory: dir2)
    let oldStaged = try ingestText(store2, "staged old item", changeCount: 1, at: base)
    let oldKept = try ingestText(store2, "kept old item", changeCount: 2, at: base.addingTimeInterval(10))
    let recent = try ingestText(store2, "recent item", changeCount: 3, at: base.addingTimeInterval(7_200))
    _ = recent
    let token2 = try store2.stageDelete([oldStaged])

    try store2.deleteLastHour(endingAt: base.addingTimeInterval(7_260))
    #expect(!store2.hasPendingDeletes)
    #expect(try store2.undoStagedDelete(token: token2).isEmpty)
    #expect(try store2.page(.text).items.map(\.id) == [oldKept])
    let raw2 = try store2.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") }
    #expect(raw2 == 1)
  }

  @Test("Second direct delete commits staged item; re-ingest during window never resurrects staged item; commit after undo is a no-op")
  func secondDeleteReingestAndUndoCommitRace() throws {
    let dir = try makeTemporaryStoreDirectory("pending-race")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let idA = try ingestText(store, "duplicate payload text", changeCount: 1, at: base)
    let idB = try ingestText(store, "second item", changeCount: 2, at: base.addingTimeInterval(10))
    let idC = try ingestText(store, "third item", changeCount: 3, at: base.addingTimeInterval(20))

    // 1. Re-ingesting the same content during the window creates a fresh item instead of resurrecting idA.
    let tokenA = try store.stageDelete([idA])
    let reingested = try store.ingest(
      RecordingSnapshot(changeCount: 4, [(PasteboardTypes.plainText, .text("duplicate payload text"))]),
      context: CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: base.addingTimeInterval(30))
    )
    guard case .stored(let idFresh) = reingested else {
      Issue.record("re-ingest during undo window should store a fresh item, not merge/resurrect staged item")
      return
    }
    #expect(idFresh != idA)

    // 2. Direct delete(idB) commits staged idA too, while keeping idFresh and idC.
    try store.delete(idB)
    #expect(!store.hasPendingDeletes)
    #expect(try store.undoStagedDelete(token: tokenA).isEmpty)
    #expect(try store.page(.text).items.map(\.id) == [idFresh, idC])

    // 3. Commit after undo must be a safe no-op and leave the restored item intact.
    let tokenC = try store.stageDelete([idC])
    #expect(try store.undoStagedDelete(token: tokenC) == [idC])
    #expect(try store.commitStagedDelete(token: tokenC) == false)
    #expect(try store.page(.text).items.map(\.id) == [idFresh, idC])
  }

  @Test("Multi-batch stepClear Delete Last Hour commits an out-of-hour staged item while preserving independent user_version bits")
  func chunkedDeleteLastHourCommitsOutOfHourStagedItem() async throws {
    let dir = try makeTemporaryStoreDirectory("pending-chunked-hour")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let oldStaged = try ingestText(store, String(repeating: "x", count: 24), changeCount: 1, at: base)
    let oldKept = try ingestText(store, String(repeating: "y", count: 24), changeCount: 2, at: base.addingTimeInterval(10))
    for i in 1...6 {
      _ = try ingestText(store, "in-hour item \(i)", changeCount: 10 + i, at: base.addingTimeInterval(7_200 + Double(i)))
    }
    let token = try store.stageDelete([oldStaged])
    // Bit 2 must be set without setting bit 0 or bit 1 yet.
    let versionBefore = try await store.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? 0 }
    #expect((versionBefore & 4) == 4 && (versionBefore & 2) == 0 && (versionBefore & 1) == 0)

    var state = store.makeClearBatch(preservingPins: true, hourEnding: base.addingTimeInterval(7_260))
    var steps = 0
    var more = true
    while more {
      more = try store.stepClear(&state, deleteBatchSize: 2)
      steps += 1
      #expect(steps < 50)
    }
    #expect(steps >= 3) // Actually exercised multiple chunks!
    #expect(!store.hasPendingDeletes)
    #expect(try store.undoStagedDelete(token: token).isEmpty)
    #expect(try store.page(.text).items.map(\.id) == [oldKept])
    let rawCount = try await store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM item") }
    let versionAfter = try await store.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? -1 }
    #expect(rawCount == 1)
    #expect(versionAfter == 0)
  }

  @Test("Failed undoStagedDelete write keeps memory token and bit 2 consistent until retry succeeds")
  func failedUndoKeepsTokenAndBitConsistent() async throws {
    let dir = try makeTemporaryStoreDirectory("pending-undo-fail")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try ClipStore(directory: dir)
    let base = Date(timeIntervalSince1970: 1_700_000_000)

    let id = try ingestText(store, "guarded undo clip", changeCount: 1, at: base)
    let token = try store.stageDelete([id])

    try await store.db.write { db in
      try db.execute(sql: "CREATE TRIGGER refuse_pending_undo BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
    }
    #expect(throws: (any Error).self) { _ = try store.undoStagedDelete(token: token) }
    // Token and bit 2 must still be set after the failed write.
    #expect(store.hasPendingDeletes)
    let versionDuringFail = try await store.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? 0 }
    #expect((versionDuringFail & 4) == 4)

    try await store.db.write { db in
      try db.execute(sql: "DROP TRIGGER refuse_pending_undo")
    }
    let restored = try store.undoStagedDelete(token: token)
    #expect(restored == [id])
    #expect(!store.hasPendingDeletes)
    let versionAfter = try await store.db.read { try Int.fetchOne($0, sql: "PRAGMA user_version") ?? -1 }
    #expect(versionAfter == 0)
  }
}
