@testable import ClipCore
import ClipCoreTestSupport
import Foundation
import GRDB
import Testing

/// A clip deleted in the Library whose Undo failed is wanted back. Then it turns out to be secret, and the
/// store refuses that delete too. From then on nobody may see it, whatever else is deleted or copied.
@Suite("A secret among the clips whose Undo failed")
struct SecretAfterFailedUndoTests {
  /// Where the secret showed when the store told that the clips are back.
  private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ places: [String]) { lock.withLock { all += places } }
    var places: [String] { lock.withLock { all } }
  }
  private let start = Date(timeIntervalSince1970: 1_700_000_000)
  private let folder: URL, store: ClipStore
  init() throws {
    folder = try makeTemporaryStoreDirectory("secret-after-undo")
    store = try ClipStore(directory: folder)
  }

  private func add(_ name: String, _ n: Int, at seconds: Double? = nil) throws -> ItemID {
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic " + name))]),
      context: CaptureContext(frontmostAppBundleID: nil, now: start.addingTimeInterval(seconds ?? Double(n))))
    guard case .stored(let id) = outcome else { throw ClipCoreError.notImplemented("expected .stored") }
    return id
  }

  /// The places that show the clip.
  private static func places(of id: ItemID, in store: ClipStore) throws -> [String] {
    var places: [String] = []
    if try store.page(.text).items.contains(where: { $0.id == id }) { places.append("page") }
    if try store.libraryPage(filter: LibraryFilter()).items.contains(where: { $0.id == id }) { places.append("Library") }
    if try store.search("synthetic", in: .text).unpinned.items.contains(where: { $0.id == id }) { places.append("search") }
    if (try? store.summary(id)) != nil { places.append("summary") }
    return places
  }
  private func isStored(_ id: ItemID, in store: ClipStore) throws -> Bool {
    try store.db.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM item WHERE id = ?)", arguments: [id.rawValue]) ?? false }
  }

  /// `clips` were deleted in the Library, Undo is refused, and `secret` turns out to be secret while the
  /// store still refuses. Afterwards the store works again.
  private func turnsSecret(_ secret: ItemID, among clips: [ItemID], _ seen: Seen, meanwhile: () throws -> Void = {}) throws {
    let token = try store.stageDelete(clips, asked: true)
    // Undo and the delete of the secret both take the clip off this list.
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'synthetic'); END") }
    #expect(throws: (any Error).self) { try store.undoStagedDelete(token: token) }
    store.keepStaged(token: token, triesOnCopy: true) { [store] _ in seen.add((try? Self.places(of: secret, in: store)) ?? ["unreadable"]) }
    store.removeSecret(secret)
    #expect(try store.hasUnfinishedRemovals && isStored(secret, in: store), "control: the delete was refused")
    #expect(try Self.places(of: secret, in: store) == [], "control: hidden while the store refuses")
    try meanwhile()
    try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") }
  }

  private enum Other: CaseIterable { case one, several, askedBefore, lastHour, unpinned, copy }

  private func run(_ other: Other, on recent: [ItemID]) throws {
    switch other {
    case .one: try store.delete(recent[0])
    case .several: try store.delete(recent)
    case .askedBefore: try store.delete(recent, asked: store.stagedSoFar)
    case .lastHour: try store.deleteLastHour(endingAt: start.addingTimeInterval(7_260))
    case .unpinned: try store.clearHistory()
    case .copy: _ = try add("next", 20, at: 7_220)
    }
  }

  @Test("Privacy: another delete or copy that works never shows it, and the next try deletes it", arguments: Other.allCases)
  private func staysHidden(_ other: Other) throws {
    let secret = try add("secret", 1), recent = try (10...11).map { try add("recent \($0)", $0, at: 7_200) }, seen = Seen()
    try turnsSecret(secret, among: [secret], seen)
    try run(other, on: recent)
    #expect(seen.places == [], "while the store tells that clips are back")
    #expect(try Self.places(of: secret, in: store) == [], "after it")
    store.finishRemovals()
    #expect(try !isStored(secret, in: store) && !store.hasUnfinishedRemovals)
    #expect(try Self.places(of: secret, in: store) == [])
  }

  @Test("Privacy: Orbit crashes after the other delete or copy: the next start deletes it", arguments: Other.allCases)
  private func goesOverRestart(_ other: Other) throws {
    let secret = try add("secret", 1), recent = try (10...11).map { try add("recent \($0)", $0, at: 7_200) }
    try turnsSecret(secret, among: [secret], Seen())
    try run(other, on: recent)
    let next = try ClipStore(directory: folder)
    #expect(try Self.places(of: secret, in: next) == [])
    #expect(try !isStored(secret, in: next))
  }

  @Test("Of several clips whose Undo failed only the secret one goes, the others come back")
  func othersComeBack() throws {
    let secret = try add("secret", 1), wanted = try add("wanted", 2), recent = try add("recent", 10, at: 7_200), seen = Seen()
    try turnsSecret(secret, among: [secret, wanted], seen)
    try store.delete(recent)
    #expect(seen.places == [])
    #expect(try store.page(.text).items.map(\.id) == [wanted])
    store.finishRemovals()
    #expect(try store.page(.text).items.map(\.id) == [wanted])
    #expect(try !isStored(secret, in: store))
  }

  @Test("The same text copied again without a mark is a clip of its own and stays")
  func sameTextStays() throws {
    let secret = try add("same", 1), recent = try add("recent", 10, at: 7_200)
    var again: ItemID?
    try turnsSecret(secret, among: [secret], Seen()) { again = try add("same", 12, at: 7_210) }
    try store.delete(recent)
    store.finishRemovals()
    let kept = try #require(again)
    #expect(kept != secret)
    #expect(try store.page(.text).items.map(\.id) == [kept])
    #expect(try !isStored(secret, in: store))
  }
}
