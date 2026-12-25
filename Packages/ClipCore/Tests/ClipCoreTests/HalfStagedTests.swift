import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The person deletes a new clip in the Library while Orbit has read only the first half of its copy.
@Suite("A new half staged for delete between two looks")
struct HalfStagedTests {
  private let folder: URL, store: ClipStore
  init() throws {
    folder = try makeTemporaryStoreDirectory("half-staged-new")
    store = try ClipStore(directory: folder)
  }

  /// `n` is the copy, so a second look has the same one.
  private func look(_ n: Int, whole: Bool = false, completing: ItemID? = nil) throws -> ItemID? {
    let context = CaptureContext(frontmostAppBundleID: "com.example.new", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    // The picture is a file on disk.
    let more = whole ? [(PasteboardTypes.rtf, Provider.bytes(Synthetic.rtf("synthetic rich"))),
                        ("com.example.blob", Provider.bytes(Synthetic.bytes(count: 200_000, seed: 3)))] : []
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic text"))] + more)
    return try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: context), completing: completing)?.itemID
  }
  private func count(_ sql: String) throws -> Int { try store.db.read { try Int.fetchOne($0, sql: sql) ?? -1 } }
  private func holdsWhole(_ id: ItemID) throws -> Bool {
    try count("SELECT COUNT(*) FROM representation WHERE itemId = '\(id.rawValue)' AND type = '\(PasteboardTypes.rtf)'") == 1
  }

  @Test("Undo after the second look brings the whole copy back")
  func undoWorks() throws {
    let half = try #require(try look(1)), token = try store.stageDelete([half], asked: true)
    #expect(try look(1, whole: true, completing: half) == nil)
    #expect(try store.page(.text).items.isEmpty, "still hidden")
    #expect(try store.undoStagedDelete(token: token) == [half])
    #expect(try store.page(.text).items.map(\.id) == [half])
    #expect(try holdsWhole(half) && store.summary(half).numberOfCopies == 1)
    #expect(try store.diskUsage().orphanBlobCount == 0)
  }

  @Test("After an Undo that failed, the next copy brings the whole of it back")
  func undoFailedFirst() throws {
    let half = try #require(try look(1)), token = try store.stageDelete([half], asked: true)
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'synthetic'); END") }
    #expect(throws: (any Error).self) { try store.undoStagedDelete(token: token) }
    store.keepStaged(token: token, triesOnCopy: true) { _ in }
    _ = try look(1, whole: true, completing: half)
    try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") }
    #expect(try look(2) != half, "the next copy, here equal to the half, is a clip of its own")
    #expect(try store.page(.text).items.count == 2)
    #expect(try holdsWhole(half))
  }

  @Test("The whole copy equals an older clip: Undo makes one clip of them, and without it the older one stays as it was", arguments: [true, false])
  func equalsOlder(undoes: Bool) throws {
    let older = try #require(try look(1, whole: true)), before = try store.summary(older)
    let half = try #require(try look(2))
    #expect(half != older)
    let token = try store.stageDelete([half], asked: true)
    _ = try look(2, whole: true, completing: half)
    if undoes {
      _ = try store.undoStagedDelete(token: token)
      let left = try store.page(.text).items
      #expect(left.count == 1 && left.first?.numberOfCopies == 2)
    } else {
      try store.commitStagedDelete(token: token)
      #expect(try store.summary(older) == before)
    }
  }

  @Test("Privacy: without Undo nothing of it stays, also after a crash", arguments: [true, false])
  func noUndo(crash: Bool) throws {
    let half = try #require(try look(1)), token = try store.stageDelete([half], asked: true)
    #expect(try look(1, whole: true, completing: half) == nil)
    if !crash { try store.commitStagedDelete(token: token) }
    let after = try ClipStore(directory: folder)
    #expect(try after.page(.text).items.isEmpty)
    for table in ["item", "representation"] {
      #expect(try after.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(table)") } == 0)
    }
    if !crash { _ = try after.rebuildSearchIndexIfPending() }
    #expect(try after.diskUsage().blobFileCount == 0)
    #expect(try after.search("synthetic", in: .text).unpinned.items.isEmpty)
  }

  @Test("Control: a half that is really deleted stays gone, and its copy isn't stored")
  func reallyDeleted() throws {
    let half = try #require(try look(1))
    try store.delete(half, asked: store.stagedSoFar)
    #expect(try look(1, whole: true, completing: half) == nil)
    #expect(try count("SELECT COUNT(*) FROM item") == 0)
  }
}
