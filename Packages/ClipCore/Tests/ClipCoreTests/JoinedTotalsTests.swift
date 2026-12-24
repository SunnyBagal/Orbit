import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The running totals after a clip joins another, or is completed by a second look, equal a recount.
@Suite("Totals after joined and completed clips")
struct JoinedTotalsTests {
  private func snapshot(_ text: String, _ n: Int, more: Bool = false) -> RecordingSnapshot {
    var reps: [(String, Provider)] = [(PasteboardTypes.plainText, .text(text))]
    if more { reps.append((PasteboardTypes.fileURL, .bytes(Synthetic.fileURL("/tmp/orbit-synthetic/joined.pdf")))) }
    return RecordingSnapshot(changeCount: n, reps)
  }
  private func context(_ n: Int, _ app: String) -> CaptureContext {
    CaptureContext(frontmostAppBundleID: app, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
  }
  private func expectRecount(_ store: ClipStore, _ step: String) throws {
    let known = try store.libraryCategoryCounts(), stats = try store.libraryStats()
    let fresh = try store.db.read { try LibraryTally().count($0, excluding: store.pendingDeleteSnapshot().ids) }
    #expect(known == fresh.categories, "\(step): categories")
    #expect(stats.totalCopies == fresh.copies, "\(step): copies")
    #expect(Dictionary(uniqueKeysWithValues: stats.topApps.map { ($0.bundleID, $0.count) }) == fresh.apps, "\(step): apps")
    let kept = store.blobs.totalBytes()
    store.blobs.forgetTotalBytes()
    #expect(kept == store.blobs.totalBytes(), "\(step): bytes")
  }

  @Test("Joined by Undo")
  func joined() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("joined-totals"))
    let text = String(repeating: "synthetic ", count: 20_000)
    let first = try #require(try store.ingest(snapshot(text, 1), context: context(1, "com.example.one")).itemID)
    _ = try store.ingest(snapshot("git status --short", 2), context: context(2, "com.example.two"))
    try expectRecount(store, "before")
    let token = try store.stageDelete([first])
    try expectRecount(store, "staged")
    _ = try store.ingest(snapshot(text, 3), context: context(3, "com.example.two"))
    try expectRecount(store, "copied again")
    var joined = 0
    _ = try store.undoStagedDelete(token: token) { joined = $0.count }
    #expect(joined == 1)
    try expectRecount(store, "joined")
  }

  @Test("Completed by the second look")
  func completed() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("completed-totals"))
    let polled = PolledCapture(changeCount: 7, context: context(7, "com.example.one"))
    let clip = try #require(try store.ingest(snapshot("synthetic half", 7), polled: polled)?.itemID)
    try expectRecount(store, "half")
    let again = try store.ingest(snapshot("synthetic half", 7, more: true), polled: polled, completing: clip)
    #expect(again?.itemID == clip)
    try expectRecount(store, "completed")
    #expect(try store.libraryCategoryCounts() == [.files: 1])
    try store.delete(clip)
    try expectRecount(store, "deleted")
  }
}
