import ClipCoreTestSupport
import Foundation
import GRDB
import Testing
@testable import ClipCore

/// A copy joined an older clip and turned out to be secret. The clip gives everything of it back, or stays
/// hidden until it can, also after a restart.
@Suite("An older clip gives a secret copy back")
struct WithdrawnCopyTests {
  private static let start = Date(timeIntervalSince1970: 1_800_000_000)
  private static let html = (PasteboardTypes.html, Provider.bytes(Synthetic.html("synthetic")))
  private static let mark = (PasteboardTypes.concealed, Provider.text(""))
  private static func small(_ seed: UInt64) -> (String, Provider) { ("com.example.small", .bytes(Synthetic.bytes(count: 600, seed: seed))) }
  private static func large(_ seed: UInt64) -> (String, Provider) { ("com.example.large", .bytes(Synthetic.bytes(count: 80_000, seed: seed))) }

  private let store: ClipStore
  init() throws { store = try ClipStore(directory: makeTemporaryStoreDirectory("withdrawn")) }

  @discardableResult
  private func look(_ n: Int, _ more: [(String, Provider)] = [], completing: ItemID? = nil, in other: ClipStore? = nil) throws -> IngestOutcome? {
    let context = CaptureContext(frontmostAppBundleID: "com.example.\(n)", now: Self.start + Double(n))
    return try (other ?? store).ingest(RecordingSnapshot(changeCount: n, more + [Self.html]), polled: PolledCapture(changeCount: n, context: context),
                                       completing: completing, halfWasOlder: completing != nil)
  }
  private func refuse() throws {
    try store.db.write { try $0.execute(sql: "CREATE TRIGGER refuse BEFORE UPDATE ON item BEGIN SELECT RAISE(ABORT, 'refused'); END") }
  }
  private func allow(_ store: ClipStore) throws { try store.db.write { try $0.execute(sql: "DROP TRIGGER refuse") } }
  private func notes() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: store.directory.path).filter { $0.hasPrefix(".withdraw-") }
  }
  private func expectHidden(_ clip: ItemID, in store: ClipStore) throws {
    #expect(try store.page(.text).items.allSatisfy { $0.id != clip })
    #expect(try store.search("synthetic", in: .text).unpinned.items.allSatisfy { $0.id != clip })
    #expect(throws: ClipCoreError.self) { try store.writePlan(for: clip, mode: .normal) }
    #expect(store.isHidden(clip))
  }

  @Test("Its own private formats come back, each with its data and in its place")
  func formats() throws {
    let old = try #require(try look(1, [Self.large(1), Self.small(2)])?.itemID)
    let before = try store.summary(old), plan = try store.writePlan(for: old, mode: .normal, remember: false)
    #expect(try look(2, [Self.small(3), Self.large(4)]) == .merged(old))
    #expect(try store.writePlan(for: old, mode: .normal, remember: false) != plan, "control: the copy's formats are there")
    #expect(try look(2, [Self.small(3), Self.large(4), Self.mark], completing: old) == .skipped(.concealed))
    #expect(try store.summary(old) == before)
    #expect(try store.writePlan(for: old, mode: .normal, remember: false) == plan)
    #expect(try store.diskUsage().blobFileCount == 1 && store.diskUsage().orphanBlobCount == 0)
  }

  @Test("After the last look large ones aren't kept: then no private format is left")
  func afterLastLook() throws {
    let old = try #require(try look(1, [Self.large(1)])?.itemID), before = try store.summary(old)
    #expect(try look(2, [Self.large(4)]) == .merged(old))
    store.endLook()
    #expect(try look(2, [Self.large(4), Self.mark], completing: old) == .skipped(.concealed))
    let now = try store.summary(old)
    #expect(now.representationTypes == [PasteboardTypes.html] && now.lastCopiedAt == before.lastCopiedAt && now.numberOfCopies == 1)
    #expect(try store.diskUsage().blobFileCount == 0)
  }

  @Test("Refused: hidden everywhere, noted by ID only, tried again after a newer copy")
  func refused() throws {
    let old = try #require(try look(1, [Self.small(1)])?.itemID), before = try store.summary(old)
    try look(2, [Self.small(2)])
    try refuse()
    #expect(try look(2, [Self.small(2), Self.mark], completing: old) == .skipped(.concealed))
    try expectHidden(old, in: store)
    #expect(store.hasUnfinishedRemovals)
    #expect(try notes() == [".withdraw-" + old.rawValue])
    let note = store.directory.appendingPathComponent(".withdraw-" + old.rawValue)
    #expect(try Data(contentsOf: note).isEmpty)
    #expect(try FileManager.default.attributesOfItem(atPath: note.path)[.posixPermissions] as? Int == 0o600)
    let newer = RecordingSnapshot(changeCount: 3, [(PasteboardTypes.plainText, .text("newer"))])
    #expect(try store.ingest(newer, polled: PolledCapture(changeCount: 3, context: CaptureContext(now: Self.start + 3)))?.itemID != nil)
    try expectHidden(old, in: store)
    try allow(store)
    store.finishRemovals()
    #expect(try store.summary(old) == before)
    #expect(try !store.hasUnfinishedRemovals && notes().isEmpty)
  }

  @Test("Refused, also after a restart: hidden, then without any private format")
  func restart() throws {
    let old = try #require(try look(1, [Self.small(1)])?.itemID)
    try look(2, [Self.small(2), Self.large(3)])
    try refuse()
    try look(2, [Self.small(2), Self.large(3), Self.mark], completing: old)
    let next = try ClipStore(directory: store.directory)
    try expectHidden(old, in: next)
    #expect(try notes().count == 1)
    try allow(next)
    next.finishRemovals()
    let now = try next.summary(old)
    #expect(now.representationTypes == [PasteboardTypes.html] && now.numberOfCopies == 1)
    #expect(try next.diskUsage().blobFileCount == 0 && notes().isEmpty && !next.hasUnfinishedRemovals)
  }

  @Test("Orbit ends before the mark comes: the copy is kept like any other, and nothing of the older formats is left behind")
  func crash() throws {
    let old = try #require(try look(1, [Self.large(1)])?.itemID)
    try look(2, [Self.large(2)])
    let next = try ClipStore(directory: store.directory)
    #expect(try next.summary(old).numberOfCopies == 2)
    #expect(try next.diskUsage().blobFileCount == 1 && next.diskUsage().orphanBlobCount == 0 && notes().isEmpty)
    // A late mark can't be told from another copy's any more, so it takes nothing back.
    #expect(try look(2, [Self.large(2), Self.mark], completing: old, in: next) == .skipped(.concealed))
    #expect(try next.summary(old).numberOfCopies == 2)
  }

  @Test("It stands where it stood for the limits, also after a restart", arguments: [false, true])
  func place(restarts: Bool) throws {
    func text(_ n: Int, _ offset: TimeInterval) throws -> ItemID {
      try #require(try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic \(n)"))]),
                                    context: CaptureContext(now: Self.start + offset)).itemID)
    }
    let future = try text(0, 86_400), first = try #require(try look(1)?.itemID)
    _ = try text(2, 2)
    _ = try text(3, 3)
    try look(4)
    try look(4, [Self.mark], completing: first)
    let last = try restarts ? ClipStore(directory: store.directory) : store
    try last.update { $0.historyLimit = 2 }
    #expect(try last.enforceLimits(now: Self.start + 5) == [future, first])
  }
}
