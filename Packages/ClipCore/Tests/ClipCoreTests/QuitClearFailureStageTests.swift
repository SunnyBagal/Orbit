@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

@Suite("Quit clear distinguishes an index-only failure", .serialized)
struct QuitClearFailureStageTests {
  enum Stage: String, CaseIterable, Sendable { case rewrite, transaction, sweep, rewriteAndSweep }

  private func clearForQuit(_ store: ClipStore) throws {
    #if T65_BASELINE
    // de2c446 uses the ordinary clear at quit. Same assertions, legacy entry point only.
    try store.clearAll()
    #else
    try store.clearAllForQuit()
    #endif
  }

  @Test("Only a rewrite failure after successful deletion and sweep is recoverable",
        arguments: Stage.allCases)
  func failureStage(_ stage: Stage) throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    let result = try store.ingest(RecordingSnapshot(changeCount: 1,
      [(PasteboardTypes.plainText, .text(String(repeating: "s", count: 6_000)))]),
      context: CaptureContext(frontmostAppBundleID: nil))
    guard case .stored = result else { Issue.record("fixture ingest failed"); return }
    #expect(try store.diskUsage().blobFileCount == 1)
    let veto = QuitStageVeto(transaction: stage == .transaction,
      rewrite: stage == .rewrite || stage == .rewriteAndSweep)
    store.db.add(transactionObserver: veto, extent: .observerLifetime)
    let blobs = directory.appendingPathComponent("blobs")
    let blocksSweep = stage == .sweep || stage == .rewriteAndSweep
    if blocksSweep { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blobs.path) }
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobs.path) }
    var caught: (any Error)?
    do { try clearForQuit(store) } catch { caught = error }
    let error = try #require(caught, "the selected stage must fail")
    #expect((String(describing: type(of: error)) == "ClearSearchRewriteFailure") == (stage == .rewrite))
    #expect(StorageFailure(error) == (blocksSweep ? .noPermission : .diskFull))
    #expect(try store.page(.text, limit: 10).items.count == (stage == .transaction ? 1 : 0))
    #expect(try store.isSearchRebuildPending() == (stage == .rewrite || stage == .rewriteAndSweep))
    #expect(veto.refused == (stage == .sweep ? 0 : 1))
    #expect(try store.diskUsage().orphanBlobCount == (blocksSweep ? 1 : 0))
  }

  @Test("Ordinary clears retain their original error type and category")
  func ordinaryClearUnchanged() throws {
    let directory = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    _ = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("ttt"))]),
      context: CaptureContext(frontmostAppBundleID: nil))
    let veto = QuitStageVeto(transaction: false, rewrite: true)
    store.db.add(transactionObserver: veto, extent: .observerLifetime)
    do { try store.clearAll(); Issue.record("rewrite must fail") }
    catch {
      #expect(error is DatabaseError)
      #expect(StorageFailure(error) == .diskFull)
    }
  }
}

private final class QuitStageVeto: TransactionObserver, @unchecked Sendable {
  private let lock = NSLock()
  private let transaction: Bool, rewrite: Bool
  private var item = false, index = false, count = 0
  var refused: Int { lock.withLock { count } }
  init(transaction: Bool, rewrite: Bool) { self.transaction = transaction; self.rewrite = rewrite }
  func observes(eventsOfKind kind: DatabaseEventKind) -> Bool {
    lock.withLock {
      if kind.tableName == "item" { item = true }
      else if kind.tableName.hasPrefix("item_fts") { index = true }
    }
    return true
  }
  func databaseDidChange(with event: DatabaseEvent) {}
  func databaseWillCommit() throws {
    let refuse = lock.withLock {
      guard count == 0, (transaction && item) || (rewrite && index && !item) else { return false }
      count += 1; return true
    }
    if refuse { throw DatabaseError(resultCode: .SQLITE_FULL, message: "synthetic veto") }
  }
  func databaseDidCommit(_ db: Database) { reset() }
  func databaseDidRollback(_ db: Database) { reset() }
  private func reset() { lock.withLock { item = false; index = false } }
}
