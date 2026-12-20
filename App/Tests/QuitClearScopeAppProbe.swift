import ClipCore
import ClipCoreTestSupport
import Foundation

/// The first answer to a quit request fixes whether that quit clears history. A setting changed while the
/// quit waits applies to the next one. Drives the real `NormalQuitCoordinator` and dispatcher over generated
/// stores, with the delegate's closures. No app object, window, pasteboard, preferences or termination.
@main
@MainActor
enum QuitClearScopeAppProbe {
  struct Failure: Error { let stage: String }
  struct Synthetic: Error {}
  nonisolated static let instant = Date(timeIntervalSince1970: 1_800_000_000)
  static func require(_ value: Bool, _ stage: String) throws { if !value { throw Failure(stage: stage) } }

  /// Pinned, older and last-hour rows, and their payload files.
  struct Counts: Equatable {
    var recent = 0, older = 0, pinned = 0, files = 0
    static let seed = Counts(recent: 1, older: 1, pinned: 1, files: 3)
    static let hourDeleted = Counts(older: 1, pinned: 1, files: 2)
    static let empty = Counts()
  }
  static func term(_ byte: UInt8) -> String { String(decoding: [UInt8](repeating: byte, count: 3), as: UTF8.self) }
  static func counts(_ store: ClipStore) throws -> Counts {
    func hits(_ byte: UInt8) throws -> Int {
      let page = try store.search(term(byte), in: .text)
      return page.pins.count + page.unpinned.items.count
    }
    return Counts(recent: try hits(97), older: try hits(98), pinned: try hits(99), files: try store.diskUsage().blobFileCount)
  }
  static func seed(_ store: ClipStore) throws {
    for (byte, seconds) in [(UInt8(97), -100.0), (98, -7_200), (99, -50)] {
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: Int(byte), [(PasteboardTypes.plainText, .text(String(repeating: term(byte), count: 4_000)))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: instant.addingTimeInterval(seconds)))
      guard case .stored(let id) = outcome else { throw Failure(stage: "seed") }
      if byte == 99 { try store.pin(id) }
    }
    try require(try counts(store) == .seed, "seed")
  }

  /// `changes` are the setting's values at later requests and at termination. Nil `first` skips the request.
  static func scenario(_ name: String, first: Bool?, changes: [Bool], hour: Bool = false, bench: Bool = false,
                       clearFails: Bool = false, expect: Counts, attempts: Int) async throws {
    let directory = try makeTemporaryStoreDirectory("quit-clear-scope")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    try seed(store)
    let queue = DispatchQueue(label: "orbit.probe.quit-clear-scope"), hold = DispatchSemaphore(value: 0)
    defer { hold.signal() }
    let dispatcher = ClearHistoryDispatcher(store: store, workQueue: queue, confirm: { _ in true },
      onRefresh: { _ in }, onError: { _, _ in }, now: { instant })
    let coordinator = NormalQuitCoordinator()
    let tried = LockedCount()
    let clear: @Sendable () throws -> Void = {
      tried.increment()
      if clearFails { throw Synthetic() }
      try store.clearAll()
    }
    var setting = first ?? changes[0], replies = 0, failures = 0, stops = 0
    if hour {
      queue.async { hold.wait() }
      try require(dispatcher.run(.deleteLastHour) == .started(.deleteLastHour), "dispatch")
    }
    func ask(_ reply: @escaping @MainActor () -> Void) -> Bool {
      coordinator.request(isBench: bench, clearOnQuit: setting, confirmedDeletion: dispatcher, stop: { stops += 1 },
        drain: {}, clear: clear, onClearFailure: { _ in failures += 1 }, reply: reply)
    }
    if let first {
      var resume: CheckedContinuation<Void, Never>?
      let pending = ask { replies += 1; resume?.resume(); resume = nil }
      let waits = !bench && (first || hour)
      try require(pending == waits, "permission")
      for value in changes {
        setting = value
        if waits { try require(ask { replies += 100 }, "repeated-request") }
      }
      if waits {
        let early = try replies != 0 || (hour && counts(store) != .seed)
        await withCheckedContinuation { resume = $0; hold.signal() }
        try require(!early && replies == 1, "not-one-reply")
        try require(stops == (first ? 1 : 0), "stops")
      }
    } else { setting = changes.last! }
    // What `applicationWillTerminate` does.
    if coordinator.needsFallbackClear(isBench: bench, clearOnQuit: setting) {
      do { try clear() } catch { failures += 1 }
    }
    let live = try counts(store), reopened = try counts(ClipStore(directory: directory))
    print("CASE \(name) recent=\(reopened.recent) older=\(reopened.older) pinned=\(reopened.pinned) files=\(reopened.files) replies=\(replies) attempts=\(tried.value) failures=\(failures)")
    try require(live == expect && reopened == expect, "scope")
    try require(tried.value == attempts && failures == (clearFails ? attempts : 0), "attempts")
  }
  final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
  }

  static func main() async {
    var passed = 0, failed = 0
    func check(_ name: String, first: Bool?, changes: [Bool], hour: Bool = false, bench: Bool = false,
               clearFails: Bool = false, expect: Counts, attempts: Int) async {
      do {
        try await scenario(name, first: first, changes: changes, hour: hour, bench: bench,
                           clearFails: clearFails, expect: expect, attempts: attempts)
        passed += 1
      } catch { failed += 1; print("FAIL \(name) stage=\((error as? Failure)?.stage ?? "unexpected-error")") }
    }
    await check("turnedOn", first: false, changes: [true], hour: true, expect: .hourDeleted, attempts: 0)
    await check("turnedOff", first: true, changes: [false], hour: true, expect: .empty, attempts: 1)
    await check("unchangedOff", first: false, changes: [false], hour: true, expect: .hourDeleted, attempts: 0)
    await check("unchangedOn", first: true, changes: [true], hour: true, expect: .empty, attempts: 1)
    await check("repeatedFromOff", first: false, changes: [true, false, true], hour: true, expect: .hourDeleted, attempts: 0)
    await check("repeatedFromOn", first: true, changes: [false, true, false], hour: true, expect: .empty, attempts: 1)
    await check("failedClearNotRetried", first: true, changes: [true], clearFails: true, expect: .seed, attempts: 1)
    await check("idleThenOn", first: false, changes: [true], expect: .seed, attempts: 0)
    await check("neverAskedOn", first: nil, changes: [true], expect: .empty, attempts: 1)
    await check("neverAskedOff", first: nil, changes: [false], expect: .seed, attempts: 0)
    await check("benchAsked", first: true, changes: [true], bench: true, expect: .seed, attempts: 0)
    await check("benchNeverAsked", first: nil, changes: [true], bench: true, expect: .seed, attempts: 0)
    print("COMPLETE scenarios=\(passed + failed) passed=\(passed) failed=\(failed)")
    if failed != 0 { exit(1) }
  }
}
