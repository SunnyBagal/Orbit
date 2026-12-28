import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// One file that can't be removed must not make every later copy list all files again. A look at the folder is seen by
/// a file that Orbit doesn't know of: only a new listing counts it. All content is made up.
@Suite("What a file that can't be removed costs later")
struct StuckFileCostTests {
  private let store: ClipStore, clock = Clock(), file: URL
  private static let strangerBytes = 1_000, stuckText = "stuck " + String(repeating: "synthetic ", count: 300_000)

  /// Twenty small clips, a budget of 2 MB, and the locked file of a deleted clip of 3 MB.
  init() throws {
    var settings = Settings()
    settings.diskBudgetBytes = 2_000_000
    let store = try freshStore(settings), clock = clock
    let stuck = try #require(try store.copyText(Self.stuckText, clock: clock).itemID)
    file = try #require(filesUnder(store.directory).first { $0.lastPathComponent.count == 64 })
    for n in 0..<20 { _ = try store.copyText("synthetic small \(n)", clock: clock) }
    self.store = store
    try lock(true)
    try store.delete(stuck)
    try #require(isThere && store.blobs.stuckToRetry.count == 1)
  }

  private var isThere: Bool { FileManager.default.fileExists(atPath: file.path) }
  private func lock(_ on: Bool) throws { try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: file.path) }

  /// Whether `work` made Orbit list the files again.
  private func listsFiles(_ work: () throws -> Void) throws -> Bool {
    let known = store.blobs.totalBytes()
    let stranger = file.deletingLastPathComponent().appendingPathComponent(String(repeating: "a", count: 64))
    try Data(count: Self.strangerBytes).write(to: stranger)
    try #require(store.blobs.totalBytes() == known, "the total wasn't known, so this checks nothing")
    try work()
    return store.blobs.totalBytes() != known
  }

  @Test("a copy and its pass over the limits don't list the files")
  func copy() throws {
    defer { try? lock(false) }
    let lists = try listsFiles {
      for n in 0..<3 {
        _ = try store.copyText("synthetic later \(n)", clock: clock)
        _ = try store.evict(now: clock.now)
      }
    }
    #expect(!lists)
    #expect(try store.allItems(.text).count == 23)
  }

  @Test("a delete tries it again, and failing doesn't list the files either")
  func deleteThatFails() throws {
    defer { try? lock(false) }
    let small = try #require(try store.allItems(.text).first)
    let lists = try listsFiles { try store.delete(small.id) }
    #expect(!lists)
    #expect(isThere && store.blobs.stuckToRetry.count == 1)
  }

  @Test("control: a listing is seen")
  func control() throws {
    defer { try? lock(false) }
    let lists = try listsFiles { store.blobs.forgetTotalBytes() }
    #expect(lists)
  }

  @Test("no copy and no limit tries it again, a clear does")
  func whenTried() throws {
    defer { try? lock(false) }
    try lock(false)
    _ = try store.copyText("synthetic later", clock: clock)
    var settings = store.settings
    settings.historyLimit = 5
    store.update(settings: settings)
    _ = try store.evict(now: clock.now)
    #expect(try store.allItems(.text).count == 5)
    #expect(isThere)
    try store.clearAll()
    #expect(!isThere)
  }

  /// Before any pass over the limits: the next one to look at the file is a delete, or a copy of the same text.
  @Test("gone by itself, then a delete or the same copy again: the known size is right", arguments: [false, true])
  func goneBeforeNextUse(_ isCopiedAgain: Bool) throws {
    defer { try? lock(false) }
    let small = try #require(try store.allItems(.text).first), known = store.blobs.totalBytes()
    #expect(known > 2_900_000, "control: the total is known, with the file")
    try lock(false)
    try FileManager.default.removeItem(at: file)
    if isCopiedAgain { _ = try store.copyText(Self.stuckText, clock: clock) } else { try store.delete(small.id) }
    let kept = store.blobs.totalBytes()
    store.blobs.forgetTotalBytes()
    #expect(kept == store.blobs.totalBytes())
    #expect(isThere == isCopiedAgain)
  }

  @Test("once it is gone by itself, the space shown is without it")
  func goneByItself() throws {
    defer { try? lock(false) }
    // Far from full: a pass that finds too much lists the files anyway.
    var settings = store.settings
    settings.diskBudgetBytes = 100_000_000
    store.update(settings: settings)
    #expect(try store.libraryStorageBytes() > 2_900_000)
    try lock(false)
    try FileManager.default.removeItem(at: file)
    _ = try store.evict(now: clock.now)
    #expect(try store.libraryStorageBytes() < 2_900_000)
    #expect(try store.allItems(.text).count == 20)
  }
}
