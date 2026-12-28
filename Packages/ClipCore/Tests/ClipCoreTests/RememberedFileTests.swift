import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// Files that couldn't be removed are remembered, so that the disk budget leaves them out: only as long as they are
/// there and no clip uses them, and only for the budget. All content is made up.
@Suite("Files that couldn't be removed are remembered")
struct RememberedFileTests {
  private let store: ClipStore, clock = Clock(), file: URL, small: [ItemID]
  private let stuckText = "stuck " + String(repeating: "synthetic ", count: 300_000)

  /// Twenty small clips, a budget of 2 MB, and the locked file of a deleted clip of 3 MB.
  init() throws {
    var settings = Settings()
    settings.diskBudgetBytes = 2_000_000
    let store = try freshStore(settings), clock = clock
    let stuck = try #require(try store.copyText(stuckText, clock: clock).itemID)
    file = try #require(filesUnder(store.directory).first { $0.lastPathComponent.count == 64 })
    small = try (0..<20).map { try #require(try store.copyText("synthetic small \($0)", clock: clock).itemID) }
    self.store = store
    try lock(true)
    try store.delete(stuck)
    try #require(isThere && store.blobs.stuckBytes() > 2_900_000)
  }

  private var isThere: Bool { FileManager.default.fileExists(atPath: file.path) }
  private func lock(_ on: Bool) throws { try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: file.path) }
  private func left() throws -> Int {
    _ = try store.evict(now: clock.now)
    return try store.allItems(.text).count
  }

  @Test("it counts again as soon as a clip uses it")
  func usedAgain() throws {
    defer { try? lock(false) }
    #expect(try left() == 20)
    _ = try store.copyText(stuckText, clock: clock)
    #expect(store.blobs.stuckBytes() == 0)
    #expect(try left() == 0, "3 MB of a clip are over 2 MB")
  }

  @Test("the next removal tries it again, also one of a clip without a file", arguments: [false, true])
  func triedAgain(_ withUndo: Bool) throws {
    try lock(false)
    if withUndo { try store.commitStagedDelete(token: try store.stageDelete([small[0]])) } else { try store.delete(small[0]) }
    #expect(!isThere)
    #expect(store.blobs.stuckToRetry.isEmpty)
  }

  @Test("one that is gone by itself is forgotten")
  func forgotten() throws {
    try lock(false)
    try FileManager.default.removeItem(at: file)
    #expect(store.blobs.stuckToRetry.count == 1)
    #expect(store.blobs.stuckBytes() == 0)
    #expect(store.blobs.stuckToRetry.isEmpty)
  }

  @Test("the used space that is shown still has it")
  func shownSpace() throws {
    defer { try? lock(false) }
    #expect(try left() == 20)
    #expect(try store.libraryStorageBytes() > 2_900_000)
    #expect(try store.diskUsage().blobBytes > 2_900_000)
    #expect(try store.libraryStats().storageBytes > 2_900_000)
  }
}
