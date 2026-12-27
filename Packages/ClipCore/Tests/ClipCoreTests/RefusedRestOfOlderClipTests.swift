import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// The first half of a copy equals an older clip and joins it. Then the rest says that the copy isn't to be
/// saved: the older clip stays, without anything of that copy.
@Suite("The rest of a copy is refused, and its first half joined an older clip")
struct RefusedRestOfOlderClipTests {
  enum Rest: CaseIterable { case text, mark }
  private static let html = (PasteboardTypes.html, Provider.bytes(Synthetic.html("synthetic")))
  /// One is stored in the database, the other in a file of its own.
  private static let small = ("com.example.small", Provider.bytes(Synthetic.bytes(count: 600, seed: 3)))
  private static let large = ("com.example.large", Provider.bytes(Synthetic.bytes(count: BlobStore.inlineLimit + 1, seed: 4)))

  private let store: ClipStore
  init() throws {
    store = try ClipStore(directory: makeTemporaryStoreDirectory("refused-rest"))
    try store.update { $0.regexRules = ["secret-[0-9]+"] }
  }

  private func look(_ n: Int, _ more: [(String, Provider)] = [], app: String = "com.example.new", completing: ItemID? = nil) throws -> IngestOutcome? {
    let context = CaptureContext(frontmostAppBundleID: app, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))
    return try store.ingest(RecordingSnapshot(changeCount: n, [Self.html] + more), polled: PolledCapture(changeCount: n, context: context),
                            completing: completing, halfWasOlder: completing != nil)
  }
  private func refuse(_ n: Int, _ rest: Rest, _ clip: ItemID) throws {
    let more: (String, Provider) = rest == .text ? (PasteboardTypes.plainText, .text("synthetic secret-12")) : (PasteboardTypes.concealed, .text(""))
    #expect(try look(n, [Self.small, Self.large, more], completing: clip) == .skipped(rest == .text ? .regexMatch : .concealed))
  }

  @Test("The older clip is as it was: no private format, no later time, no copy more", arguments: Rest.allCases)
  func asItWas(rest: Rest) throws {
    let old = try #require(try look(1, app: "com.example.old")?.itemID), before = try store.summary(old)
    #expect(try look(2, [Self.small, Self.large]) == .merged(old))
    #expect(try store.summary(old).representationTypes.contains("com.example.small"))
    try refuse(2, rest, old)
    #expect(try store.summary(old) == before)
    #expect(try store.diskUsage().blobFileCount == 0)
  }

  @Test("Copied again in between: only the refused copy is taken back")
  func copiedBetween() throws {
    let old = try #require(try look(1)?.itemID)
    #expect(try look(2, [Self.small]) == .merged(old))
    #expect(try look(3, [Self.small]) == .merged(old))
    try refuse(2, .text, old)
    let now = try store.summary(old)
    #expect(now.numberOfCopies == 2 && now.representationTypes.contains("com.example.small"))
    #expect(now.lastCopiedAt == Date(timeIntervalSince1970: 1_800_000_003))
  }

  /// The app looks at the newest copy only, so nobody asks for this one again after the newer copy.
  @Test("The store refuses to give the copy back, then a newer copy comes: it is given back once the store works")
  func refusedByStore() throws {
    let old = try #require(try look(1)?.itemID), before = try store.summary(old)
    #expect(try look(2, [Self.small]) == .merged(old))
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE UPDATE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END") }
    _ = try? look(2, [Self.small, (PasteboardTypes.concealed, .text(""))], completing: old)
    let types = try store.db.read { try String.fetchAll($0, sql: "SELECT type FROM representation WHERE itemId = ?", arguments: [old.rawValue]) }
    #expect(types.contains("com.example.small"), "control: it was refused")
    let newer = RecordingSnapshot(changeCount: 3, [(PasteboardTypes.plainText, .text("newer"))])
    let context = CaptureContext(now: Date(timeIntervalSince1970: 1_800_000_003))
    #expect(try store.ingest(newer, polled: PolledCapture(changeCount: 3, context: context))?.itemID != nil)
    try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") }
    store.finishRemovals()
    #expect(try store.summary(old) == before)
  }

  @Test("Paused in between: the first half stays where it joined")
  func paused() throws {
    let old = try #require(try look(1)?.itemID)
    #expect(try look(2, [Self.small]) == .merged(old))
    let before = try store.summary(old)
    try store.update { $0.paused = true }
    #expect(try look(2, [Self.small, (PasteboardTypes.rtf, .bytes(Synthetic.rtf("synthetic")))], completing: old) == .skipped(.paused))
    #expect(try store.summary(old) == before)
  }
}
