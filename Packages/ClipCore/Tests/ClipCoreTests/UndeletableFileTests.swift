import ClipCoreTestSupport
import Foundation
import Testing
@testable import ClipCore

/// A deleted clip's file that the system doesn't let Orbit remove. It must neither keep the history shut nor use it
/// up. All content is made up.
@Suite("A file that can't be removed")
struct UndeletableFileTests {
  private let store: ClipStore, clock = Clock(), file: URL
  private let stuckText = "stuck " + String(repeating: "synthetic ", count: 300_000)
  private static let small = 40

  /// One large clip, then one that is deleted while its file is locked, then forty small ones.
  init() throws {
    store = try freshStore()
    _ = try store.copyText("large " + String(repeating: "synthetic ", count: 300_000), clock: clock)
    let before = Set(filesUnder(store.directory))
    let stuck = try #require(try store.copyText(stuckText, clock: clock).itemID)
    file = try #require(filesUnder(store.directory).first { !before.contains($0) && $0.lastPathComponent.count == 64 })
    for n in 0..<Self.small { _ = try store.copyText("synthetic small \(n)", clock: clock) }
    try lock(true)
    try store.delete(stuck)
    try #require(FileManager.default.fileExists(atPath: file.path), "the file isn't locked, so this checks nothing")
  }

  private func lock(_ on: Bool) throws { try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: file.path) }

  /// Uses a budget of 2 MB, smaller than either large file, and returns the clips that are left.
  private func leftWithinBudget(_ store: ClipStore) throws -> Int {
    var settings = store.settings
    settings.diskBudgetBytes = 2_000_000
    store.update(settings: settings)
    _ = try store.evict(now: clock.now)
    return try store.allItems(.text).count
  }

  @Test("the history opens, other leftovers go, and a clear still says that something is left")
  func launch() throws {
    defer { try? lock(false) }
    let orphans = ["0", "f"].map { file.deletingLastPathComponent().appendingPathComponent(String(repeating: $0, count: 64)) }
    for orphan in orphans { try Data("synthetic".utf8).write(to: orphan) }
    let next = try ClipStore(directory: store.directory)
    #expect(try next.allItems(.text).count == Self.small + 1)
    #expect(orphans.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "the files that can go are gone")
    #expect(throws: (any Error).self) { try next.clearAll() }
    #expect(try next.allItems(.text).isEmpty)
    try lock(false)
    _ = try ClipStore(directory: store.directory)
    #expect(!FileManager.default.fileExists(atPath: file.path), "it goes once it can")
  }

  @Test("the budget spends no clips on it, also after a restart", arguments: [false, true])
  func budget(_ restarts: Bool) throws {
    defer { try? lock(false) }
    let used = restarts ? try ClipStore(directory: store.directory) : store
    #expect(try leftWithinBudget(used) == Self.small, "the large clip goes, the small ones stay")
  }

  @Test("control: once the same text is copied again, its file counts")
  func copiedAgain() throws {
    defer { try? lock(false) }
    _ = try store.copyText(stuckText, clock: clock)
    #expect(try leftWithinBudget(store) == 0)
  }
}
