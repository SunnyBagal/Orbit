import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// A clip that was just deleted still takes a place in the history while Undo is on offer. A copy made
/// in that time must not push another clip out for it: that one would be gone for good.
@Suite("Limits wait for Undo")
struct LimitsWaitForUndoTests {
  /// A running capture on a history that is exactly full. `ids[0]` is the oldest.
  private struct Full {
    let store: ClipStore, clock = Clock(), coordinator: CaptureRetentionCoordinator
    var ids: [ItemID] = []

    init(_ limit: Int, label: String = #function) async throws {
      var settings = Settings()
      settings.historyLimit = limit
      store = try freshStore(settings, label: label)
      let clock = self.clock
      coordinator = CaptureRetentionCoordinator(store: store, now: { clock.now }, deliver: { DispatchQueue.global().async(execute: $0) })
      for index in 0..<limit { ids.append(try #require(try store.copyText("synthetic \(index)", clock: clock).itemID)) }
      await pass()
    }
    /// What follows a copy in the app.
    func pass() async {
      coordinator.scheduleRetention(at: clock.now)
      await coordinator.drain()
    }
    func copy() async throws -> ItemID {
      let id = try #require(try store.copyText("synthetic new \(clock.changeCount)", clock: clock).itemID)
      await pass()
      return id
    }
    func left() throws -> Set<ItemID> { Set(try store.allItems(.text).map(\.id)) }
    /// The limits run by themselves once Undo is over.
    func settle(_ done: () throws -> Bool) async throws {
      for _ in 0..<500 where try !done() { try await Task.sleep(for: .milliseconds(20)) }
      try await Task.sleep(for: .milliseconds(700))
      await coordinator.drain()
    }
  }

  @Test("A delete and a copy cost one clip, not two")
  func deleteThenCopy() async throws {
    let full = try await Full(100)
    defer { try? FileManager.default.removeItem(at: full.store.directory) }
    let token = try full.store.stageDelete([full.ids[60]], asked: true)
    let new = try await full.copy()
    #expect(try full.left().contains(full.ids[0]), "the oldest clip stays while Undo is on offer")
    try full.store.commitStagedDelete(token: token)
    try await full.settle { true }
    #expect(try full.left() == Set(full.ids).subtracting([full.ids[60]]).union([new]))
  }

  @Test("After Undo the oldest clip goes, by itself")
  func undoThenOldest() async throws {
    let full = try await Full(100)
    defer { try? FileManager.default.removeItem(at: full.store.directory) }
    let token = try full.store.stageDelete([full.ids[60]], asked: true)
    let new = try await full.copy()
    #expect(try full.store.undoStagedDelete(token: token) == [full.ids[60]])
    #expect(try full.left().count == 101)
    try await full.settle { try full.left().count == 100 }
    #expect(try full.left() == Set(full.ids.dropFirst()).union([new]))
  }

  @Test("Undo brings back the oldest clip too, after a copy")
  func undoOfTheOldest() async throws {
    let full = try await Full(20)
    defer { try? FileManager.default.removeItem(at: full.store.directory) }
    let token = try full.store.stageDelete([full.ids[0]], asked: true)
    _ = try await full.copy()
    #expect(try full.store.undoStagedDelete(token: token) == [full.ids[0]])
  }

  @Test("The disk budget waits as well")
  func budget() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock()
    var ids: [ItemID] = []
    for index in 0..<10 {
      ids.append(try #require(try store.copy([
        (T.plainText, .text("synthetic large \(index)")),
        ("com.example.blob", .bytes(Synthetic.bytes(count: 400_000, seed: UInt64(index) + 1))),
      ], clock: clock).0.itemID))
    }
    // Ten clips are over it, nine are not.
    try store.update { $0.diskBudgetBytes = 4_000_000 }
    let coordinator = CaptureRetentionCoordinator(store: store, now: { clock.now }, deliver: { DispatchQueue.global().async(execute: $0) })
    let token = try store.stageDelete([ids[5]], asked: true)
    coordinator.scheduleRetention(at: clock.now)
    await coordinator.drain()
    try store.commitStagedDelete(token: token)
    try await Task.sleep(for: .milliseconds(1_200))
    await coordinator.drain()
    #expect(try Set(store.allItems(.text).map(\.id)) == Set(ids).subtracting([ids[5]]))
    #expect(try store.diskUsage().totalBytes <= 4_000_000)
  }

  @Test("Clips that are hidden for longer don't hold the limits up", arguments: ["Undo failed", "delete refused"])
  func longWait(_ why: String) async throws {
    let full = try await Full(20)
    defer { try? FileManager.default.removeItem(at: full.store.directory) }
    let token = try full.store.stageDelete([full.ids[10]], asked: true)
    if why == "Undo failed" { full.store.keepStaged(token: token) { _ in } } else { full.store.finishLater(token: token) {} }
    _ = try await full.copy()
    #expect(try !full.left().contains(full.ids[0]))
  }
}
