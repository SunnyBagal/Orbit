@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// Only fresh disposable stores; generated terms never leave bound SQL or ingest.
/// A zero marker count is a narrow detector result, never proof of secure erasure.
@Suite("Production index deletion markers", .serialized)
struct ProductionIndexMarkerTests {
  private enum FixtureError: Error { case unexpectedIngest, missingAggregate }
  private struct Counts {
    let removedHits: Int
    let keptHits: Int
    let absentHits: Int
    let removedSegments: Int
    let keptSegments: Int
    let absentSegments: Int
    let items: Int
    let pins: Int
  }

  private func term(_ byte: UInt8) -> String {
    String(decoding: [UInt8](repeating: byte, count: 3), as: UTF8.self)
  }

  private func ingest(_ store: ClipStore, term: String, change: Int) throws -> ItemID {
    let snapshot = RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(term))])
    let result = try store.ingest(snapshot, context: CaptureContext(
      frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(change))))
    guard case .stored(let id) = result else { throw FixtureError.unexpectedIngest }
    return id
  }

  private func hits(_ store: ClipStore, _ query: String) throws -> Int {
    let page = try store.search(query, in: .text)
    return page.pins.count + page.unpinned.items.count
  }

  private func counts(_ store: ClipStore) throws -> Counts {
    let removedHits = try hits(store, term(97))
    let keptHits = try hits(store, term(109))
    let absentHits = try hits(store, term(122))
    // DatabaseQueue is this synthetic store's own serialized writer, not a new reader.
    return try store.db.writeWithoutTransaction { db in
      func scalar(_ sql: String, _ args: StatementArguments = []) throws -> Int {
        guard let n = try Int.fetchOne(db, sql: sql, arguments: args) else {
          throw FixtureError.missingAggregate
        }
        return n
      }
      func marker(_ byte: UInt8) throws -> Int {
        try scalar("SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST(? AS BLOB)) > 0", [term(byte)])
      }
      return Counts(removedHits: removedHits, keptHits: keptHits, absentHits: absentHits,
                    removedSegments: try marker(97), keptSegments: try marker(109),
                    absentSegments: try marker(122), items: try scalar("SELECT count(*) FROM item"),
                    pins: try scalar("SELECT count(*) FROM item WHERE pinOrder IS NOT NULL"))
    }
  }

  private func configuration(_ store: ClipStore, mode: String, stage: String) throws {
    try store.db.writeWithoutTransaction { db in
      let version = try String.fetchOne(db, sql: "SELECT sqlite_version()") ?? "unknown"
      let main = try Int.fetchOne(db, sql: "PRAGMA secure_delete") ?? -1
      let index = try Int.fetchOne(db, sql: "SELECT v FROM item_fts_config WHERE k='secure-delete'") ?? -1
      let schema = try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE name='item_fts'") ?? ""
      let contentless = schema.contains("content=''")
      let deleteEnabled = schema.contains("contentless_delete=1")
      let trigram = schema.contains("trigram")
      let diacritics = schema.contains("remove_diacritics 1")
      print("T24 config mode=\(mode) stage=\(stage) sqlite=\(version) main_secure=\(main) fts_secure=\(index) contentless=\(contentless) contentless_delete=\(deleteEnabled) trigram=\(trigram) remove_diacritics=\(diacritics)")
      try #require(main == 1 && index == 1, "Effective writer and index settings must be enabled")
      try #require(contentless && deleteEnabled && trigram, "Baseline contentless trigram schema must be present")
    }
  }

  private func report(_ c: Counts, mode: String, stage: String) {
    print("T24 counts mode=\(mode) stage=\(stage) removed_hits=\(c.removedHits) kept_hits=\(c.keptHits) absent_hits=\(c.absentHits) removed_segments=\(c.removedSegments) kept_segments=\(c.keptSegments) absent_segments=\(c.absentSegments) items=\(c.items) pins=\(c.pins)")
  }

  private func run(clearHistory: Bool) throws {
    let mode = clearHistory ? "clear_history" : "single_delete"
    let directory = try makeTemporaryStoreDirectory("ProductionIndexMarker")
    defer { try? FileManager.default.removeItem(at: directory) }
    let after: Counts
    weak var first: ClipStore?
    do {
      let store = try ClipStore(directory: directory)
      first = store
      try #require(try store.db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM item") } == 0)
      // Each real ingest returns only after its own write transaction commits.
      let removed = try ingest(store, term: term(97), change: 1)
      let kept = try ingest(store, term: term(109), change: 2)
      let distinctEntries = removed != kept
      try #require(distinctEntries, "Generated disjoint entries must remain distinct")
      if clearHistory { try store.pin(kept) }
      try configuration(store, mode: mode, stage: "before")
      let before = try counts(store)
      report(before, mode: mode, stage: "before")
      try #require(before.items == 2 && before.removedHits == 1 && before.keptHits == 1 && before.absentHits == 0)
      try #require(before.removedSegments > 0 && before.keptSegments > 0 && before.absentSegments == 0,
                   "Detector must distinguish both inserted terms from a never-inserted control")
      if clearHistory {
        try store.clearHistory()
      } else {
        // T56b re-scope (owner decision 2026-12-15, item 3): a single delete's rewrite is
        // batched, so its term removal is required after the batch settles, not at commit.
        try store.delete(removed)
        try #require(try store.isSearchRebuildPending(), "A single delete must persist the pending rewrite")
        try #require(try store.rebuildSearchIndexIfPending(), "The batch must rewrite once")
        try #require(try !store.isSearchRebuildPending())
      }
      after = try counts(store)
      report(after, mode: mode, stage: clearHistory ? "committed" : "settled")
      try #require(after.items == 1 && after.removedHits == 0 && after.keptHits == 1 && after.absentHits == 0)
      try #require(after.keptSegments > 0 && after.absentSegments == 0)
      try #require(after.pins == (clearHistory ? 1 : 0))
    }
    let firstClosed = first == nil
    try #require(firstClosed, "Original store must close before reopening")
    let reopened = try ClipStore(directory: directory)
    try configuration(reopened, mode: mode, stage: "reopened")
    let final = try counts(reopened)
    report(final, mode: mode, stage: "reopened")
    try #require(final.items == 1 && final.removedHits == 0 && final.keptHits == 1 && final.absentHits == 0)
    try #require(final.keptSegments > 0 && final.absentSegments == 0)
    try #require(final.pins == (clearHistory ? 1 : 0))
    print("T24 controls mode=\(mode) all_pass=1")
    // Keep the desired regression red if the marker survives logical deletion.
    #expect(after.removedSegments == 0, "Committed deletion should remove the detected term from index segments")
    #expect(final.removedSegments == 0, "The deleted term should remain absent from index segments after reopen")
  }

  private func safelyRun(clearHistory: Bool) {
    do { try run(clearHistory: clearHistory) }
    catch let error as DatabaseError {
      print("T24 database_error_code=\(error.resultCode.rawValue)")
      Issue.record("Synthetic database operation failed; SQL and arguments suppressed")
    } catch {
      Issue.record("Synthetic fixture control failed; error details suppressed")
    }
  }

  @Test("Single delete removes committed search terms and detected index markers")
  func singleDelete() { safelyRun(clearHistory: false) }

  @Test("Clear History removes unpinned markers and preserves the pinned control")
  func clearHistoryPinnedSurvivor() { safelyRun(clearHistory: true) }
}
