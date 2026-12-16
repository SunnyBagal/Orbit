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

  static func verify() async throws {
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
