import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// A copy is marked as secret late, and its clip is taken back, while the delete of another clip can still be
/// undone. The limits wait for that Undo only: not for the clip that is taken back, also if the store refuses that.
@Suite("Limits, Undo and a late mark")
struct LimitsAndLateMarkTests {
  private static let mark = (PasteboardTypes.concealed, Provider.text(""))
  private static let size = 20

  private let store: ClipStore, coordinator: CaptureRetentionCoordinator
  /// The history is exactly full. `ids[0]` is the oldest.
  private var ids: [ItemID] = []

  init() async throws {
    var settings = Settings()
    settings.historyLimit = Self.size
    store = try freshStore(settings, label: "limits-late-mark")
    coordinator = CaptureRetentionCoordinator(store: store, now: { Self.date(1_000) }, deliver: { DispatchQueue.global().async(execute: $0) })
    for n in 0..<Self.size { ids.append(try #require(try look(n + 1, "synthetic \(n)")?.itemID)) }
    await pass()
    try #require(try left() == Set(ids))
  }

  private static func date(_ n: Int) -> Date { Date(timeIntervalSince1970: 1_800_000_000 + Double(n)) }

  /// `n` is the copy, so a later look has the same one.
  private func look(_ n: Int, _ text: String, _ more: [(String, Provider)] = [], completing: ItemID? = nil, wasOlder: Bool = false) throws -> IngestOutcome? {
    let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text(text))] + more)
    return try store.ingest(snapshot, polled: PolledCapture(changeCount: n, context: CaptureContext(now: Self.date(n))),
                            completing: completing, halfWasOlder: wasOlder)
  }
  /// What follows a copy in the app.
  private func pass() async {
    coordinator.scheduleRetention(at: Self.date(1_000))
    await coordinator.drain()
  }
  private func left() throws -> Set<ItemID> { Set(try store.allItems(.text).map(\.id)) }
  /// The limits run by themselves once Undo is over. False if they don't within 5 s.
  private func limitsRan(_ done: () throws -> Bool) async throws -> Bool {
    for _ in 0..<250 {
      if try done() { return true }
      try await Task.sleep(for: .milliseconds(20))
    }
    return false
  }
  /// From now on the store refuses to touch this clip, and no other.
  private func refuse(_ id: ItemID) throws {
    try store.db.write { try $0.execute(sql: """
      CREATE TRIGGER refuseDelete BEFORE DELETE ON item WHEN OLD.id = '\(id.rawValue)' BEGIN SELECT RAISE(ABORT, 'refused'); END;
      CREATE TRIGGER refuseUpdate BEFORE UPDATE ON item WHEN OLD.id = '\(id.rawValue)' BEGIN SELECT RAISE(ABORT, 'refused'); END;
      """) }
  }
  private func accept() throws {
    try store.db.write { try $0.execute(sql: "DROP TRIGGER refuseDelete; DROP TRIGGER refuseUpdate") }
  }
  /// A secret copy that became a clip of its own, and its mark, as the app handles them.
  private func secret(refused: Bool) async throws -> ItemID {
    let id = try #require(try look(100, "synthetic secret")?.itemID)
    await pass()
    if refused { try refuse(id) }
    try #require(try look(100, "synthetic secret", [Self.mark], completing: id) == .skipped(.concealed))
    store.removeSecret(id)
    await pass()
    return id
  }

  @Test("A new clip goes during Undo: no other clip is lost for it")
  func newClip() async throws {
    let token = try store.stageDelete([ids[10]], asked: true)
    _ = try await secret(refused: false)
    #expect(try left() == Set(ids).subtracting([ids[10]]), "the secret is gone, and the oldest clip is still there")
    #expect(try store.undoStagedDelete(token: token) == [ids[10]])
    try await Task.sleep(for: .milliseconds(1_200)) // two looks for the end of Undo
    await coordinator.drain()
    #expect(try left() == Set(ids))
  }

  @Test("The store refuses to delete the new clip: the limits wait for Undo, and no longer")
  func newClipRefused() async throws {
    let token = try store.stageDelete([ids[10]], asked: true)
    let id = try await secret(refused: true)
    #expect(try left() == Set(ids).subtracting([ids[10]]), "hidden, and the limits wait")
    #expect(store.hasUnfinishedRemovals, "control: the delete was refused")
    #expect(try store.undoStagedDelete(token: token) == [ids[10]])
    // The hidden clip still takes a place.
    #expect(try await limitsRan { try left() == Set(ids.dropFirst()) })
    try accept()
    store.finishRemovals()
    #expect(!store.hasUnfinishedRemovals)
    #expect(throws: ClipCoreError.self) { try store.summary(id) }
    #expect(try left() == Set(ids.dropFirst()))
  }

  @Test("An older clip gives the copy back during Undo: it is the oldest again, and goes first")
  func olderClip() async throws {
    let token = try store.stageDelete([ids[10]], asked: true)
    try #require(try look(100, "synthetic 0") == .merged(ids[0]))
    await pass()
    try #require(try look(100, "synthetic 0", [Self.mark], completing: ids[0], wasOlder: true) == .skipped(.concealed))
    let new = try #require(try look(101, "synthetic new")?.itemID)
    await pass()
    #expect(try left() == Set(ids).subtracting([ids[10]]).union([new]), "the limits wait")
    #expect(try store.summary(ids[0]).numberOfCopies == 1)
    #expect(try store.undoStagedDelete(token: token) == [ids[10]])
    #expect(try await limitsRan { try left() == Set(ids.dropFirst()).union([new]) })
  }

  @Test("The store refuses to give the copy back: the limits wait for Undo, and no longer")
  func olderClipRefused() async throws {
    let token = try store.stageDelete([ids[10]], asked: true), older = ids[15]
    try #require(try look(100, "synthetic 15") == .merged(older))
    try refuse(older)
    try #require(try look(100, "synthetic 15", [Self.mark], completing: older, wasOlder: true) == .skipped(.concealed))
    let new = try #require(try look(101, "synthetic new")?.itemID)
    await pass()
    #expect(try left() == Set(ids).subtracting([ids[10], older]).union([new]), "hidden, and the limits wait")
    #expect(store.hasUnfinishedRemovals, "control: giving it back was refused")
    #expect(try store.undoStagedDelete(token: token) == [ids[10]])
    #expect(try await limitsRan { try left() == Set(ids.dropFirst()).subtracting([older]).union([new]) })
    try accept()
    store.finishRemovals()
    #expect(try left() == Set(ids.dropFirst()).union([new]), "the older clip is back")
    #expect(try store.summary(older).numberOfCopies == 1)
  }
}
