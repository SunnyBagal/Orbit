import AppKit
import ClipCore
import ClipCoreTestSupport
import Foundation

/// A normal quit while a confirmed clear waits behind a write on the shared production queue.
/// The real `HistoryWriters` and `NormalQuitCoordinator` are driven with the closures
/// `applicationShouldTerminate` passes; the preference and the reply are injected.
///
/// Offscreen: no app delegate, termination, alert, panel, event monitor or polling (`start()` is
/// never called). Stores are temporary, text is generated, and captures read a private named
/// pasteboard. Output is fixed names, counts and booleans.
@main
@MainActor
enum QuitOrderedDeletionAppProbe {
  enum Writer: String, Sendable { case clipboard, drop }

  nonisolated static let x = "syntheticxray"
  nonisolated static let stepLimit: TimeInterval = 10
  /// Longer than every bounded step before a release, so it expires only on a broken run.
  nonisolated static let holdLimit: TimeInterval = 60
  static var scenarios = 0
  static var failed = 0

  /// First resolution wins; `value` is false when the limit passes first.
  final class Event: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    func resolve(_ value: Bool = true) {
      let pending: CheckedContinuation<Bool, Never>? = lock.withLock {
        guard result == nil else { return nil }
        result = value
        defer { waiter = nil }
        return waiter
      }
      pending?.resume(returning: value)
    }

    func value(within limit: TimeInterval = stepLimit) async -> Bool {
      DispatchQueue.global().asyncAfter(deadline: .now() + limit) { self.resolve(false) }
      return await withCheckedContinuation { continuation in
        let ready: Bool? = lock.withLock {
          if result == nil { waiter = continuation }
          return result
        }
        if let ready { continuation.resume(returning: ready) }
      }
    }
  }

  /// Runs before each real ingest, on the shared queue. Holds the first; records each priority.
  final class Hook: @unchecked Sendable {
    let reached = Event()
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var calls: [(Writer, qos_class_t)] = []
    private var didExpire = false

    var expired: Bool { lock.withLock { didExpire } }
    var ingests: Int { lock.withLock { calls.count } }
    var prioritiesMatch: Bool {
      lock.withLock { calls.allSatisfy { $0.1 == ($0.0 == .clipboard ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED) } }
    }
    func release() { gate.signal() }

    func beforeIngest(_ writer: Writer) {
      let first = lock.withLock { calls.append((writer, qos_class_self())); return calls.count == 1 }
      guard first else { return }
      reached.resolve()
      if gate.wait(timeout: .now() + holdLimit) == .timedOut { lock.withLock { didExpire = true } }
    }
  }

  struct State: Equatable, CustomStringConvertible {
    var pinned = 0, older = 0, recent = 0, x = 0, xCopies = 0, rows = 0, pins = 0, blobs = 0, orphans = 0
    var description: String {
      "pinned=\(pinned) older=\(older) recent=\(recent) x=\(x) xCopies=\(xCopies) rows=\(rows) pins=\(pins) blobs=\(blobs) orphans=\(orphans)"
    }
    var seedsOnly: State { State(pinned: pinned, older: older, recent: recent, pins: pins) }
  }

  static func state(_ store: ClipStore) throws -> State {
    func found(_ token: String) throws -> [ItemSummary] {
      let result = try store.search(token, in: .text)
      return result.pins + result.unpinned.items
    }
    let usage = try store.diskUsage()
    let copies = try found(x)
    return State(
      pinned: try found("syntheticpinned").count, older: try found("syntheticolder").count,
      recent: try found("syntheticrecent").count, x: copies.count,
      xCopies: copies.map(\.numberOfCopies).reduce(0, +), rows: try store.page(.text, limit: 50).items.count,
      pins: try store.pins(.text).count, blobs: usage.blobFileCount, orphans: usage.orphanBlobCount)
  }

  static func seedsLeft(by command: ClearCommand?) -> State {
    switch command {
    case nil: State(pinned: 1, older: 1, recent: 1, rows: 3, pins: 1)
    case .clearHistory: State(pinned: 1, rows: 1, pins: 1)
    case .clearAll: State()
    case .deleteLastHour: State(pinned: 1, older: 1, rows: 2, pins: 1)
    }
  }

  static func quit(_ command: ClearCommand, clearOnQuit: Bool, held: Writer, recopy: Bool) async {
    scenarios += 1
    var problems: [String] = []
    func require(_ value: Bool, _ name: String) { if !value { problems.append(name) } }
    var expect = clearOnQuit ? State() : seedsLeft(by: command)
    if recopy, !clearOnQuit { expect.x = 1; expect.xCopies = 1; expect.rows += 1; expect.blobs = 1 }
    var live = State()
    var events: [String] = []
    do {
      let directory = try makeTemporaryStoreDirectory("quit-ordered-deletion")
      defer { try? FileManager.default.removeItem(at: directory) }
      do {
        let store = try ClipStore(directory: directory)
        let now = Date()
        for (index, seed) in [("syntheticpinned", -60.0), ("syntheticolder", -7_200), ("syntheticrecent", -30)].enumerated() {
          let outcome = try store.ingest(
            RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text(seed.0))]),
            context: CaptureContext(frontmostAppBundleID: nil, now: now.addingTimeInterval(seed.1)))
          if index == 0, case .stored(let id) = outcome { try store.pin(id) }
        }

        let hook = Hook()
        let board = NSPasteboard(name: NSPasteboard.Name("orbit.probe.quit-order.\(UUID().uuidString)"))
        defer { hook.release(); board.releaseGlobally() }
        var environment = LaunchEnvironment()
        environment.makeCapture = { store, _ in
          // Not capturing at start, so the defaults are never read or written.
          CaptureService(store: store, captureCurrentOnStart: false,
                         defaults: UserDefaults(suiteName: board.name.rawValue)!, pasteboard: board,
                         beforeIngest: { hook.beforeIngest(.clipboard) })
        }
        environment.makeDrops = { store in
          DropToNotchController(
            store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
            isMouseButtonDown: { false }, frontmostAppBundleID: { nil },
            ingest: { ingestor, snapshot, context in
              hook.beforeIngest(.drop)
              return try ingestor.ingest(snapshot, context: context)
            })
        }
        var refreshed: [ClearCommand] = []
        var atRefresh: State?
        var errors = 0
        let writers = HistoryWriters(
          environment: environment, store: store, isBench: false, confirm: { _ in true },
          onRefresh: { command in
            MainActor.assumeIsolated {
              refreshed.append(command); events.append("refresh"); atRefresh = try? state(store)
            }
          },
          onError: { _, _ in MainActor.assumeIsolated { errors += 1 } })
        let capture = writers.capture, drops = writers.drops!
        defer { drops.stop() }
        drops.onSaved = { _, _ in capture.scheduleRetention() }

        func submit(_ writer: Writer, _ token: String) -> Bool {
          let text = String(repeating: token + " ", count: 1_500)
          guard writer == .clipboard else {
            return drops.handleDrop(snapshot: RecordingSnapshot(changeCount: 100, [(PasteboardTypes.plainText, .text(text))]))
          }
          board.clearContents()
          board.setString(text, forType: .string)
          capture.submit(PolledCapture(
            changeCount: board.changeCount, context: CaptureContext(frontmostAppBundleID: nil, now: Date())))
          return true
        }

        // An admitted write holds the queue, the user confirms, perhaps copies again, then quits.
        require(submit(held, x), "write-refused")
        require(await hook.reached.value(), "hold-not-reached")
        require(writers.clears.run(command) == .started(command), "not-started")
        if recopy { require(submit(held == .clipboard ? .drop : .clipboard, x), "recopy-refused") }

        let coordinator = NormalQuitCoordinator()
        let replied = Event()
        var replies = 0, extraReplies = 0, stops = 0, quitErrors = 0
        let finalClear = FinalClear()
        let pending = coordinator.request(
          isBench: false, clearOnQuit: clearOnQuit, confirmedDeletion: writers.clears,
          stop: { stops += 1; capture.stop(); drops.stopForQuit() },
          drain: { await drops.drainForQuit(); await capture.drain() },
          clear: { finalClear.ran(); try store.clearAll() },
          onClearFailure: { _ in quitErrors += 1 },
          reply: { replies += 1; events.append("reply"); replied.resolve() })
        require(pending, "early-termination")
        require(coordinator.request(
          isBench: false, clearOnQuit: !clearOnQuit, confirmedDeletion: writers.clears, stop: { stops += 1 }, drain: {},
          clear: {}, onClearFailure: { _ in quitErrors += 1 }, reply: { extraReplies += 1 }), "repeat-not-pending")
        if clearOnQuit { require(!submit(.drop, "syntheticlate"), "drop-admitted-after-quit") }

        // Bounded look before the release: main runs, and nothing has moved.
        _ = await Event().value(within: 0.3)
        require(replies == 0 && refreshed.isEmpty && finalClear.count == 0, "acted-before-release")
        require(writers.clears.isClearing && !coordinator.didAttemptClear, "not-waiting")
        require(try state(store) == seedsLeft(by: nil), "rows-changed-before-release")
        hook.release()
        require(await replied.value(), "reply-lost")

        live = try state(store)
        require(live == expect, "state-at-reply")
        require(refreshed == [command] && events == ["refresh", "reply"], "callbacks-not-before-reply")
        require(atRefresh?.seedsOnly == seedsLeft(by: command).seedsOnly, "wrong-scope")
        require(stops == (clearOnQuit ? 1 : 0) && finalClear.count == (clearOnQuit ? 1 : 0), "preference-not-kept")
        require(coordinator.didAttemptClear == clearOnQuit, "attempt-flag")
        require(hook.ingests == (recopy ? 2 : 1), "ingest-count")
        require(hook.prioritiesMatch, "priority")

        // Nothing is left to commit after the reply.
        let settled = Event()
        capture.workQueue.async { DispatchQueue.main.async { settled.resolve() } }
        require(await settled.value(), "not-settled")
        require(try state(store) == live, "late-commit")
        require(replies == 1 && extraReplies == 0, "not-one-reply")
        require(errors == 0 && quitErrors == 0 && !hook.expired, "error-or-timeout")
        require(drops.cardPanel == nil && drops.highlightPanel == nil, "panel-created")
      }
      require(try state(try ClipStore(directory: directory)) == live, "reopened-state")
    } catch { problems.append("threw") }
    let name = "\(command.rawValue) clearOnQuit=\(clearOnQuit) held=\(held.rawValue) recopy=\(recopy)"
    if problems.isEmpty {
      print("ok \(name)")
    } else {
      failed += 1
      print("FAIL \(name): \(problems.joined(separator: ",")) | got \(live) | want \(expect)")
    }
  }

  final class FinalClear: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func ran() { lock.withLock { calls += 1 } }
  }

  static func main() async {
    for command in ClearCommand.allCases {
      for clearOnQuit in [false, true] {
        for held in [Writer.clipboard, .drop] {
          for recopy in [false, true] {
            await quit(command, clearOnQuit: clearOnQuit, held: held, recopy: recopy)
          }
        }
      }
    }
    print("COMPLETE scenarios=\(scenarios) passed=\(scenarios - failed) failed=\(failed)")
    if failed != 0 { exit(1) }
  }
}
