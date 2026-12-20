import AppKit
import ClipCore
import ClipCoreTestSupport
import Foundation

/// Order of clipboard captures, drops and confirmed clears through the app's own wiring
/// (`HistoryWriters`): what was submitted before the yes is finished before the clear starts,
/// and what comes after it runs after. Each scenario holds a real ingest, confirms, then releases.
///
/// Offscreen: no app delegate, alert, panel, event monitor or polling (`start()` is never called).
/// Stores are temporary, text is generated, and captures read a private named pasteboard.
/// Output is fixed names, counts and booleans.
@main
@MainActor
enum HistoryOrderingAppProbe {
  enum Writer: String, Sendable { case clipboard, drop }

  static let x = "syntheticxray"
  static let z = "syntheticzulu"
  nonisolated static let stepLimit: TimeInterval = 10
  /// Longer than every bounded step before a release, so it expires only on a broken run.
  nonisolated static let holdLimit: TimeInterval = 60
  static var scenarios = 0
  static var failed = 0

  static func body(_ token: String) -> String { String(repeating: token + " ", count: 1_500) }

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

  /// Runs just before each real ingest, on the writer's queue. Holds the first one from `held`.
  final class Hook: @unchecked Sendable {
    let reached = Event()
    private let held: Writer?
    private let store: ClipStore
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var didHold = false
    private var didExpire = false
    private var ranOnMain = false
    private var later: [Int] = []

    init(holding held: Writer?, store: ClipStore) { self.held = held; self.store = store }

    var expired: Bool { lock.withLock { didExpire } }
    var onMain: Bool { lock.withLock { ranOnMain } }
    /// Matches for `x` already stored when each ingest after the held one began.
    var storedBeforeLaterIngests: [Int] { lock.withLock { later } }
    func release() { gate.signal() }

    func beforeIngest(_ writer: Writer) {
      let main = Thread.isMainThread
      let (hold, counts): (Bool, Bool) = lock.withLock {
        ranOnMain = ranOnMain || main
        if !didHold, writer == held { didHold = true; return (true, false) }
        return (false, didHold)
      }
      if hold {
        reached.resolve()
        if gate.wait(timeout: .now() + holdLimit) == .timedOut { lock.withLock { didExpire = true } }
      } else if counts {
        let hits = (try? HistoryOrderingAppProbe.hits(store, "syntheticxray")) ?? -1
        lock.withLock { later.append(hits) }
      }
    }
  }

  struct State: Equatable, CustomStringConvertible {
    var pinned = 0, older = 0, recent = 0, x = 0, xCopies = 0, z = 0, rows = 0, pins = 0, blobs = 0, orphans = 0
    var description: String {
      "pinned=\(pinned) older=\(older) recent=\(recent) x=\(x) xCopies=\(xCopies) z=\(z) rows=\(rows) pins=\(pins) blobs=\(blobs) orphans=\(orphans)"
    }
  }

  nonisolated static func matches(_ store: ClipStore, _ token: String) throws -> [ItemSummary] {
    let result = try store.search(token, in: .text)
    return result.pins + result.unpinned.items
  }
  nonisolated static func hits(_ store: ClipStore, _ token: String) throws -> Int { try matches(store, token).count }

  static func state(_ store: ClipStore) throws -> State {
    let usage = try store.diskUsage()
    let copies = try matches(store, x)
    return State(
      pinned: try hits(store, "syntheticpinned"), older: try hits(store, "syntheticolder"),
      recent: try hits(store, "syntheticrecent"), x: copies.count, xCopies: copies.map(\.numberOfCopies).reduce(0, +),
      z: try hits(store, z), rows: try store.page(.text, limit: 50).items.count, pins: try store.pins(.text).count,
      blobs: usage.blobFileCount, orphans: usage.orphanBlobCount)
  }

  /// The seeds a command leaves, with nothing else stored.
  static func seedsLeft(by command: ClearCommand?) -> State {
    switch command {
    case nil: State(pinned: 1, older: 1, recent: 1, rows: 3, pins: 1)
    case .clearHistory: State(pinned: 1, rows: 1, pins: 1)
    case .clearAll: State()
    case .deleteLastHour: State(pinned: 1, older: 1, rows: 2, pins: 1)
    }
  }

  /// One app instance's writers, built by the production wiring over a private store and board.
  @MainActor
  final class Instance {
    let store: ClipStore
    let hook: Hook
    let board = NSPasteboard(name: NSPasteboard.Name("orbit.probe.ordering.\(UUID().uuidString)"))
    private(set) var writers: HistoryWriters!
    var answer = true
    var duringPrompt: (() -> Void)?
    var confirms = 0
    var refreshed: [ClearCommand] = []
    var errors = 0
    var events: [String] = []
    var captureSaves = 0
    var privacyRejections = 0
    let refresh = Event()

    init(directory: URL, holding held: Writer?) throws {
      let store = try ClipStore(directory: directory)
      self.store = store
      let hook = Hook(holding: held, store: store)
      self.hook = hook
      let now = Date()
      for (index, seed) in [("syntheticpinned", -60.0), ("syntheticolder", -7_200), ("syntheticrecent", -30)].enumerated() {
        let outcome = try store.ingest(
          RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text(seed.0))]),
          context: CaptureContext(frontmostAppBundleID: nil, now: now.addingTimeInterval(seed.1)))
        if index == 0, case .stored(let id) = outcome { try store.pin(id) }
      }

      var environment = LaunchEnvironment()
      let board = board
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
      writers = HistoryWriters(
        environment: environment, store: store, isBench: false,
        confirm: { [unowned self] _ in
          confirms += 1
          duringPrompt?()
          return answer
        },
        onRefresh: { command in
          MainActor.assumeIsolated {
            self.refreshed.append(command)
            self.events.append("refresh")
            self.refresh.resolve()
          }
        },
        onError: { _, _ in MainActor.assumeIsolated { self.errors += 1 } })
      writers.capture.onSaved = { [unowned self] in captureSaves += 1 }
      // As the app does: a saved drop asks for a retention pass.
      writers.drops!.onSaved = { [unowned self] _, _ in writers.capture.scheduleRetention() }
      writers.drops!.onPrivacyFiltered = { [unowned self] in privacyRejections += 1 }
    }

    func copy(_ text: String) {
      board.clearContents()
      board.setString(text, forType: .string)
      writers.capture.submit(PolledCapture(
        changeCount: board.changeCount, context: CaptureContext(frontmostAppBundleID: nil, now: Date())))
    }

    @discardableResult
    func drop(_ text: String, extraTypes: [(String, Provider)] = []) -> Bool {
      writers.drops!.handleDrop(snapshot: RecordingSnapshot(
        changeCount: 100, [(PasteboardTypes.plainText, .text(text))] + extraTypes))
    }

    func submit(_ writer: Writer, _ text: String) -> Bool {
      switch writer {
      case .clipboard: copy(text); return true
      case .drop: return drop(text)
      }
    }

    /// Everything queued so far has run and its main-thread callbacks are done. Not a product API:
    /// it also covers separate queues, so a disconnected build settles the same way.
    func settle() async -> Bool {
      for queue in [writers.capture.workQueue, writers.drops!.workQueue] {
        let done = Event()
        queue.async { DispatchQueue.main.async { done.resolve() } }
        guard await done.value() else { return false }
      }
      let drained = Event()
      let (clears, capture) = (writers.clears, writers.capture)
      Task { await clears.drain(); await capture.drain(); drained.resolve() }
      return await drained.value()
    }

    func tearDown() {
      hook.release()
      writers.drops?.stop()
      board.releaseGlobally()
    }
  }

  struct Checks {
    var problems: [String] = []
    mutating func require(_ value: Bool, _ name: String) { if !value { problems.append(name) } }
  }

  /// Builds an instance, runs the scenario, then compares the store live and after reopening.
  static func scenario(_ name: String, holding held: Writer?, expect: State,
                       _ run: (Instance, inout Checks) async throws -> Void) async {
    scenarios += 1
    var checks = Checks()
    var live = State()
    do {
      let directory = try makeTemporaryStoreDirectory("history-ordering")
      defer { try? FileManager.default.removeItem(at: directory) }
      do {
        let instance = try Instance(directory: directory, holding: held)
        defer { instance.tearDown() }
        checks.require(try state(instance.store) == seedsLeft(by: nil), "seeds")
        try await run(instance, &checks)
        checks.require(!instance.hook.expired, "hold-expired")
        checks.require(!instance.hook.onMain, "ingest-on-main")
        checks.require(instance.errors == 0, "unexpected-error")
        checks.require(instance.writers.drops!.cardPanel == nil && instance.writers.drops!.highlightPanel == nil, "panel-created")
        live = try state(instance.store)
        checks.require(live == expect, "live-state")
      }
      checks.require(try state(try ClipStore(directory: directory)) == live, "reopened-state")
    } catch { checks.problems.append("threw") }
    if checks.problems.isEmpty {
      print("ok \(name)")
    } else {
      failed += 1
      print("FAIL \(name): \(checks.problems.joined(separator: ",")) | got \(live) | want \(expect)")
    }
  }

  /// Confirms while the held write is stuck, then checks that the main thread stayed free and that
  /// the clear neither finished nor touched a row before the release.
  static func confirmWhileHeld(_ command: ClearCommand, _ i: Instance, _ checks: inout Checks) async throws {
    let started = ContinuousClock.now
    let result = i.writers.clears.run(command)
    checks.require(ContinuousClock.now - started < .milliseconds(500), "run-blocked-main")
    checks.require(result == .started(command), "not-started")
    checks.require(i.writers.clears.isClearing, "not-busy")
    checks.require(await i.hook.reached.value(), "hold-not-reached")
    checks.require(!(await i.refresh.value(within: 0.4)), "clear-overtook-earlier-write")
    checks.require(try state(i.store) == seedsLeft(by: nil), "rows-changed-before-release")
  }

  static func confirmed(_ command: ClearCommand, holding held: Writer, duringPrompt: Bool, recopy: Bool) async {
    var expect = seedsLeft(by: command)
    if recopy { expect.x = 1; expect.xCopies = 1; expect.rows += 1; expect.blobs = 1 }
    let name = "\(command.rawValue) held=\(held.rawValue) submitted=\(duringPrompt ? "in-prompt" : "before") recopy=\(recopy)"
    await scenario(name, holding: held, expect: expect) { i, checks in
      let text = body(x)
      var accepted = false
      if duringPrompt {
        i.duringPrompt = { accepted = i.submit(held, text) }
      } else {
        accepted = i.submit(held, text)
        checks.require(await i.hook.reached.value(), "hold-not-reached")
      }
      let gate = i.writers.capture.gate
      if held == .clipboard, !duringPrompt {
        checks.require(gate.capturesInFlight == 1, "gate-not-waiting")
        checks.require(gate.returnPressed(userHasMoved: false) { i.events.append("return") } == .waiting, "return-ran-early")
      }
      try await confirmWhileHeld(command, i, &checks)
      checks.require(accepted, "write-refused")
      if recopy {
        // The same content again, after the yes, from the other source.
        checks.require(i.submit(held == .clipboard ? .drop : .clipboard, text), "recopy-refused")
      }
      i.hook.release()
      checks.require(await i.settle(), "not-settled")
      checks.require(i.hook.storedBeforeLaterIngests == (recopy ? [0] : []), "recopy-ran-before-clear")
      checks.require(i.confirms == 1 && i.refreshed == [command], "not-dispatched-once")
      checks.require(!i.writers.clears.isClearing, "still-busy")
      checks.require(gate.capturesInFlight == 0, "gate-still-waiting")
      if held == .clipboard, !duringPrompt { checks.require(i.events == ["return", "refresh"], "return-order") }
    }
  }

  static func cancelled(_ command: ClearCommand, holding held: Writer) async {
    var expect = seedsLeft(by: nil)
    expect.x = 1; expect.xCopies = 2; expect.rows += 1; expect.blobs = 1
    await scenario("cancel \(command.rawValue) held=\(held.rawValue)", holding: held, expect: expect) { i, checks in
      i.answer = false
      checks.require(i.submit(held, body(x)), "write-refused")
      checks.require(await i.hook.reached.value(), "hold-not-reached")
      checks.require(i.writers.clears.run(command) == .cancelled(command), "not-cancelled")
      checks.require(!i.writers.clears.isClearing, "busy-after-cancel")
      checks.require(i.submit(held == .clipboard ? .drop : .clipboard, body(x)), "recopy-refused")
      i.hook.release()
      checks.require(await i.settle(), "not-settled")
      checks.require(i.confirms == 1 && i.refreshed.isEmpty, "cancel-had-effects")
    }
  }

  /// Both copies come from the clipboard: the first is stored, a drop holds the queue, then the yes.
  static func clipboardRecopy(_ command: ClearCommand) async {
    var expect = seedsLeft(by: command)
    expect.x = 1; expect.xCopies = 1; expect.rows += 1; expect.blobs = 1
    await scenario("\(command.rawValue) clipboard recopy behind a held drop", holding: .drop, expect: expect) { i, checks in
      i.copy(body(x))
      checks.require(await i.settle(), "first-not-settled")
      checks.require(try hits(i.store, x) == 1, "first-not-stored")
      checks.require(i.drop(body(z)), "drop-refused")
      checks.require(await i.hook.reached.value(), "hold-not-reached")
      let before = try state(i.store)
      checks.require(i.writers.clears.run(command) == .started(command), "not-started")
      i.copy(body(x))
      checks.require(!(await i.refresh.value(within: 0.4)), "clear-overtook-earlier-write")
      checks.require(try state(i.store) == before, "rows-changed-before-release")
      i.hook.release()
      checks.require(await i.settle(), "not-settled")
      checks.require(i.hook.storedBeforeLaterIngests == [0], "recopy-ran-before-clear")
      checks.require(i.refreshed == [command], "not-dispatched-once")
    }
  }

  static func main() async {
    for command in ClearCommand.allCases {
      for held in [Writer.clipboard, .drop] {
        for duringPrompt in [false, true] {
          for recopy in [false, true] {
            await confirmed(command, holding: held, duringPrompt: duringPrompt, recopy: recopy)
          }
        }
        await cancelled(command, holding: held)
      }
      await clipboardRecopy(command)
    }

    var newest = seedsLeft(by: .clearHistory)
    newest.z = 1; newest.rows += 1; newest.blobs = 1
    await scenario("a capture whose pasteboard changed is still dropped", holding: .clipboard, expect: newest) { i, checks in
      i.copy(body(x))
      checks.require(await i.hook.reached.value(), "hold-not-reached")
      checks.require(i.writers.clears.run(.clearHistory) == .started(.clearHistory), "not-started")
      i.copy(body(z))
      i.hook.release()
      checks.require(await i.settle(), "not-settled")
      // x is sealed at its poll, so it is saved and then removed by the Clear History; z is saved after it.
      checks.require(i.captureSaves == 2, "sealed-copy-saved-then-cleared")
      checks.require(i.refreshed == [.clearHistory], "not-dispatched-once")
    }

    await scenario("a concealed drop after the yes is still refused", holding: .clipboard,
                   expect: seedsLeft(by: .clearHistory)) { i, checks in
      i.copy(body(x))
      checks.require(await i.hook.reached.value(), "hold-not-reached")
      checks.require(i.writers.clears.run(.clearHistory) == .started(.clearHistory), "not-started")
      checks.require(i.drop(body(z), extraTypes: [(PasteboardTypes.concealed, .text("1"))]), "drop-refused")
      i.hook.release()
      checks.require(await i.settle(), "not-settled")
      checks.require(i.privacyRejections == 1, "not-filtered")
    }

    var kept = seedsLeft(by: nil)
    kept.x = 1; kept.xCopies = 1; kept.rows += 1; kept.blobs = 1
    await scenario("a second app instance is not held up", holding: .clipboard, expect: kept) { i, checks in
      i.copy(body(x))
      checks.require(await i.hook.reached.value(), "hold-not-reached")
      let directory = try makeTemporaryStoreDirectory("history-ordering-second")
      defer { try? FileManager.default.removeItem(at: directory) }
      let other = try Instance(directory: directory, holding: nil)
      defer { other.tearDown() }
      checks.require(other.writers.clears.run(.clearAll) == .started(.clearAll), "not-started")
      checks.require(await other.refresh.value(), "second-instance-blocked")
      checks.require(try state(other.store) == State(), "second-instance-not-cleared")
      i.hook.release()
      checks.require(await i.settle(), "not-settled")
    }

    print("COMPLETE scenarios=\(scenarios) passed=\(scenarios - failed) failed=\(failed)")
    if failed != 0 { exit(1) }
  }
}
