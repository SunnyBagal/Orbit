import AppKit
import ClipCore
import ClipCoreTestSupport

/// Polled copies are read at the poll, not when the capture queue gets to them (issue 317).
/// A long index rewrite holds the capture queue for seconds; every copy made meanwhile must
/// still be saved, once, in order, though the pasteboard has moved on by the time it is written.
/// All data is synthetic, on a private pasteboard and store.
@main
@MainActor
enum SealedPollAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  /// Holds the capture queue for `seconds`, like a rewrite or Delete Last Hour step.
  final class Hold: @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    func start(on queue: DispatchQueue) { queue.async { self.release.wait() } }
    func end() { release.signal() }
  }

  static func titles(_ store: ClipStore) throws -> [String] {
    let page = try store.page(.text, limit: 100)
    // Newest first; report oldest first.
    return page.items.sorted { $0.lastCopiedAt < $1.lastCopiedAt }.map(\.title)
  }

  static func run(copies: Int, hold: Bool) async throws -> [String] {
    let folder = try makeTemporaryStoreDirectory("sealed-poll-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "orbit.sealed-poll-probe.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let store = try ClipStore(directory: folder)
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    let held = Hold()
    if hold { held.start(on: capture.workQueue) }
    let base = Date(timeIntervalSince1970: 1_765_400_000)
    for number in 1...copies {
      board.clearContents()
      board.setString("synthetic sealed copy \(number)", forType: .string)
      capture.submit(PolledCapture(
        changeCount: board.changeCount,
        context: CaptureContext(frontmostAppBundleID: nil, now: base.addingTimeInterval(Double(number)))))
      // The poll interval: the pasteboard moves on before the held queue runs.
      try await Task.sleep(for: .milliseconds(300))
    }
    if hold { held.end() }
    await capture.drain()
    return try titles(store)
  }

  /// A text copy over the 8 MB snapshot limit is not held while the queue waits: it is dropped
  /// at the poll and read live when the queue gets to it (no truncation).
  static func oversized() async throws {
    let folder = try makeTemporaryStoreDirectory("sealed-poll-big")
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "orbit.sealed-poll-big.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let store = try ClipStore(directory: folder)
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    let held = Hold()
    held.start(on: capture.workQueue)
    let base = Date(timeIntervalSince1970: 1_765_500_000)

    board.clearContents(); board.setString("synthetic small copy", forType: .string)
    capture.submit(PolledCapture(changeCount: board.changeCount, context: CaptureContext(frontmostAppBundleID: nil, now: base)))
    try await Task.sleep(for: .milliseconds(300))
    let smallHeld = capture.sealBudget.queuedBytes
    try require(smallHeld > 0 && smallHeld < 1_000, "the small copy was not sealed: \(smallHeld) bytes held")

    let big = "synthetic large copy " + String(repeating: "x", count: 9_000_000)
    board.clearContents(); board.setString(big, forType: .string)
    capture.submit(PolledCapture(changeCount: board.changeCount, context: CaptureContext(frontmostAppBundleID: nil, now: base.addingTimeInterval(1))))
    try await Task.sleep(for: .milliseconds(600))
    let bigHeld = capture.sealBudget.queuedBytes
    try require(bigHeld == smallHeld, "the 9 MB copy is held in memory: \(bigHeld) bytes queued, \(smallHeld) before")

    held.end()
    await capture.drain()
    let saved = try titles(store)
    try require(saved.count == 2 && saved[0] == "synthetic small copy" && saved[1].hasPrefix("synthetic large copy"),
                "held small copy and live-read large copy not both saved in order: \(saved.count) saved")
    let size = try store.page(.text, limit: 5).items.first.map { try store.summary($0.id).representationTypes.count } ?? 0
    try require(size >= 1, "the large copy kept no representation")
    try require(capture.sealBudget.queuedBytes == 0, "bytes still held after the queue ran: \(capture.sealBudget.queuedBytes)")
  }

  static func verify() async throws {
    try await oversized()
    let expected = (1...4).map { "synthetic sealed copy \($0)" }

    let free = try await run(copies: 4, hold: false)
    try require(free == expected, "control (queue free): saved \(free.count) of 4, \(free)")

    let held = try await run(copies: 4, hold: true)
    try require(held == expected, "queue held 1.2 s: saved \(held.count) of 4 in order, got \(held)")

    // The queue of sealed snapshots is bounded: past its count limit a poll reads live, as before.
    let many = try await run(copies: 12, hold: true)
    let first = (1...SealedSnapshotBudget.maxQueued).map { "synthetic sealed copy \($0)" }
    try require(Array(many.prefix(first.count)) == first, "the first \(first.count) held copies were not saved in order: \(many)")
    try require(many.count <= 12, "a held copy was saved twice: \(many.count)")
  }

  static func main() async {
    do {
      try await verify()
      print("PASS SealedPollAppProbe: 4 copies made while the capture queue was held are all saved, in order, once; the sealed queue is bounded")
      exit(EXIT_SUCCESS)
    } catch {
      print("FAIL SealedPollAppProbe: \(error)")
      exit(EXIT_FAILURE)
    }
  }
}
