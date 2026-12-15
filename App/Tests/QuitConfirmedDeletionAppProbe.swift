import AppKit
import ClipCore
import ClipCoreTestSupport
import Foundation

private enum ConfirmedDeleteError: Error { case synthetic }
@main
@MainActor
enum QuitConfirmedDeletionAppProbe {
  struct Failure: Error { let stage: String }
  nonisolated static let stepLimit: DispatchTimeInterval = .seconds(5)
  nonisolated static let holdLimit: DispatchTimeInterval = .seconds(30)
  nonisolated static let instant = Date(timeIntervalSince1970: 1_800_000_000)
  static func require(_ value: Bool, _ stage: String) throws { if !value { throw Failure(stage: stage) } }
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

    /// One awaiting caller per event.
    func value() async -> Bool {
      DispatchQueue.global().asyncAfter(deadline: .now() + QuitConfirmedDeletionAppProbe.stepLimit) {
        self.resolve(false)
      }
      return await withCheckedContinuation { continuation in
        let ready: Bool? = lock.withLock {
          if result == nil { waiter = continuation }
          return result
        }
        if let ready { continuation.resume(returning: ready) }
      }
    }
  }



  struct Counts: Equatable, Sendable {
    let rows: Int, pins: Int, eligible: Int, older: Int, blobs: Int, orphans: Int
    var text: String { "rows=\(rows) pins=\(pins) eligible=\(eligible) older=\(older) blobs=\(blobs) orphans=\(orphans)" }
    static let seed = Counts(rows: 3, pins: 1, eligible: 1, older: 1, blobs: 3, orphans: 0)
    static let zero = Counts(rows: 0, pins: 0, eligible: 0, older: 0, blobs: 0, orphans: 0)
  }
  final class State: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var refreshes = 0, errors = 0, completions = 0
    private var main = true, offMain = true
    private var snapshot: Counts?
    func add(_ event: String) { lock.withLock { events.append(event) } }
    func refresh() { lock.withLock { refreshes += 1; main = main && Thread.isMainThread; events.append("refresh") } }
    func error() { lock.withLock { errors += 1; main = main && Thread.isMainThread; events.append("error") } }
    func complete(_ outcome: ClearHistoryDispatcher.Outcome, counts: Counts?) {
      lock.withLock {
        completions += 1; main = main && Thread.isMainThread; snapshot = counts
        switch outcome {
        case .cleared(_, let ranOffMain), .failed(_, _, let ranOffMain): offMain = offMain && ranOffMain
        }
        events.append("completed")
      }
    }
    var values: (Int, Int, Int, Bool, Bool, Counts?) { lock.withLock { (refreshes, errors, completions, main, offMain, snapshot) } }
    var order: [String] { lock.withLock { events } }
  }
  final class Hold: @unchecked Sendable {
    let reached = Event(), gate = DispatchSemaphore(value: 0)
    let state: State
    private let lock = NSLock()
    private var timeout = false
    init(_ state: State) { self.state = state }
    var expired: Bool { lock.withLock { timeout } }
    func block() {
      state.add("queueHeld"); reached.resolve()
      if gate.wait(timeout: .now() + QuitConfirmedDeletionAppProbe.holdLimit) == .timedOut { lock.withLock { timeout = true } }
    }
    func release() { state.add("released"); gate.signal() }
  }
  nonisolated static func term(_ byte: UInt8) -> String { String(decoding: [UInt8](repeating: byte, count: 3), as: UTF8.self) }
  static func seed(_ store: ClipStore) throws {
    for (byte, seconds, change) in [(UInt8(97), -100.0, 1), (UInt8(98), -7200.0, 2), (UInt8(99), -50.0, 3)] {
      let text = String(repeating: term(byte), count: 4_000)
      let outcome = try store.ingest(RecordingSnapshot(changeCount: change, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: instant.addingTimeInterval(seconds)))
      if byte == 99 {
        guard case .stored(let id) = outcome else { throw Failure(stage: "seed-pin") }
        try store.pin(id)
      }
    }
    try require(try counts(store) == .seed, "seed")
  }
  nonisolated static func counts(_ store: ClipStore) throws -> Counts {
    func hits(_ byte: UInt8) throws -> Int {
      let page = try store.search(term(byte), in: .text)
      return page.pins.count + page.unpinned.items.count
    }
    let usage = try store.diskUsage()
    return Counts(rows: try store.page(.text).items.count, pins: try store.pins(.text).count,
      eligible: try hits(97), older: try hits(98), blobs: usage.blobFileCount, orphans: usage.orphanBlobCount)
  }
  static func request(_ coordinator: NormalQuitCoordinator, dispatcher: ClearHistoryDispatcher,
    bench: Bool, preference: Bool, stop: () -> Void, drain: @escaping @MainActor () async -> Void,
    clear: @escaping @Sendable () throws -> Void, error: @escaping @MainActor (any Error) -> Void,
    reply: @escaping @MainActor () -> Void) -> Bool {
    coordinator.request(isBench: bench, clearOnQuit: preference, confirmedDeletion: dispatcher,
      stop: stop, drain: drain, clear: clear, onClearFailure: error, reply: reply)
  }
  static func expected(_ command: ClearCommand?, cancelled: Bool, failed: Bool) -> Counts {
    guard let command, !cancelled, !failed else { return .seed }
    switch command {
    case .deleteLastHour: return Counts(rows: 2, pins: 1, eligible: 0, older: 1, blobs: 2, orphans: 0)
    case .clearHistory: return Counts(rows: 1, pins: 1, eligible: 0, older: 0, blobs: 1, orphans: 0)
    case .clearAll: return .zero
    }
  }
  static func scenario(_ name: String, command: ClearCommand? = nil, cancel: Bool = false,
    preference: Bool = false, bench: Bool = false, failure: Bool = false) async throws {
    let directory = try makeTemporaryStoreDirectory("quit-confirmed-deletion")
    defer { try? FileManager.default.removeItem(at: directory) }
    let result = try await drive(name, directory: directory, command: command, cancel: cancel,
      preference: preference, bench: bench, failure: failure)
    let reopened = try counts(ClipStore(directory: directory))
    try require(result.0 == reopened, "reopened")
    print("CASE \(name) reopened \(reopened.text)")
    try require(result.1, "early-permission-regression")
  }
  static func drive(_ name: String, directory: URL, command: ClearCommand?, cancel: Bool,
    preference: Bool, bench: Bool, failure: Bool) async throws -> (Counts, Bool) {
    let store = try ClipStore(directory: directory);try seed(store)
    let state = State(), done = Event(), replyEvent = Event()
    // Only this real queue is held; it is shared with the capture-drain control.
    let queueHold = Hold(state);defer { queueHold.gate.signal() }
    let queue = DispatchQueue(label: "orbit.probe.confirmed-delete")
    let capture = CaptureRetentionCoordinator(store: store, workQueue: queue)
    let failingHour: (@Sendable (Date) throws -> Void)?
    if failure { failingHour = { _ in throw ConfirmedDeleteError.synthetic } }
    else { failingHour = nil }
    let dispatcher = ClearHistoryDispatcher(store: store, workQueue: queue, confirm: { _ in !cancel },
      onRefresh: { _ in state.refresh() }, onError: { _, _ in state.error() },
      onCompleted: { outcome in state.complete(outcome, counts: try? counts(store)); done.resolve() },
      now: { instant }, deleteLastHour: failingHour)
    let actionPending = command != nil && !cancel
    if actionPending { queue.async { queueHold.block() };try require(await queueHold.reached.value(), "queue-hold") }
    if let command {
      let result = dispatcher.run(command)
      try require(result == (cancel ? .cancelled(command) : .started(command)), "dispatch-result")
      state.add(cancel ? "cancelled" : "confirmed")
    }
    try require(dispatcher.isClearing == actionPending, "initial-busy")
    let coordinator = NormalQuitCoordinator()
    var stops = 0, replies = 0, duplicateReplies = 0, quitErrors = 0
    let shouldClear = preference && !bench
    let shouldWait = !bench && (preference || actionPending)
    let pending = request(coordinator, dispatcher: dispatcher, bench: bench, preference: preference,
      stop: { stops += 1;state.add("stopped") },
      drain: { state.add("captureDrain");await capture.drain();state.add("captureDrained") },
      clear: { state.add("finalClear");try store.clearAll() }, error: { _ in quitErrors += 1 },
      reply: { replies += 1;state.add("reply");replyEvent.resolve() })
    let boundary = try counts(store), completionAtBoundary = state.values.2
    let early = shouldWait && !pending && dispatcher.isClearing
    print("BOUNDARY \(name) pending=\(pending) busy=\(dispatcher.isClearing) completions=\(completionAtBoundary) eligible=\(boundary.eligible) permissionEarly=\(early)")
    if actionPending { try require(boundary == .seed && completionAtBoundary == 0, "boundary-not-held") }
    if pending {
      let again = request(coordinator, dispatcher: dispatcher, bench: bench, preference: !preference,
        stop: { stops += 1 }, drain: {}, clear: {}, error: { _ in quitErrors += 1 }, reply: { duplicateReplies += 1 })
      try require(again && replies == 0 && duplicateReplies == 0, "repeated-request")
    }
    let responsive = Event()
    DispatchQueue.main.async { state.add("responsive");responsive.resolve() }
    try require(await responsive.value(), "main-blocked")
    if actionPending {
      try require(replies == 0 && !coordinator.didAttemptClear, "premature-clear-or-reply")
      DispatchQueue.global().async { queueHold.release() }
      try require(await done.value(), "dispatch-completion")
      await dispatcher.drain()
    }
    if pending { try require(await replyEvent.value(), "quit-reply") }
    let values = state.values
    let actionExpected = expected(command, cancelled: cancel, failed: failure)
    if actionPending {
      try require(values.0 == 1 && values.1 == (failure ? 1 : 0) && values.2 == 1 && values.3 && values.4, "dispatch-callbacks")
      try require(values.5 == actionExpected, "explicit-scope")
      try require(!dispatcher.isClearing && !queueHold.expired, "busy-or-timeout")
    } else { try require(values.0 == 0 && values.1 == 0 && values.2 == 0, "cancel-side-effect") }
    let final = try counts(store)
    try require(final == (shouldClear ? .zero : actionExpected), "final-scope")
    try require(stops == (shouldClear ? 1 : 0) && quitErrors == 0, "quit-side-effect")
    if shouldClear { try require(coordinator.didAttemptClear, "normal-clear-missing") }
    else { try require(!coordinator.didAttemptClear, "preference-off-clear") }
    if pending && actionPending {
      let events = state.order
      guard let complete = events.firstIndex(of: "completed"), let replied = events.firstIndex(of: "reply") else { throw Failure(stage: "missing-order") }
      try require(complete < replied, "reply-before-callbacks")
      if shouldClear {
        guard let cleared = events.firstIndex(of: "finalClear") else { throw Failure(stage: "missing-clear") }
        try require(complete < cleared && cleared < replied, "final-clear-order")
      }
    }
    if pending {
      try require(!request(coordinator, dispatcher: dispatcher, bench: bench, preference: preference,
        stop: { stops += 1 }, drain: {}, clear: {}, error: { _ in quitErrors += 1 }, reply: { duplicateReplies += 1 }), "completed-request-pending")
    }
    print("CASE \(name) live \(final.text) replies=\(replies) stops=\(stops) errors=\(values.1) completions=\(values.2) mainResponsive=true")
    print("ORDER \(name) \(state.order.joined(separator: ">"))")
    return (final, pending == shouldWait && replies == (shouldWait ? 1 : 0) && duplicateReplies == 0)
  }
  static func main() async {
    do {
      try await scenario("idle")
      try await scenario("cancel", command: .deleteLastHour, cancel: true)
      try await scenario("optedInIdle", preference: true)
      try await scenario("bench", command: .deleteLastHour, preference: true, bench: true)
      try await scenario("deleteLastHour", command: .deleteLastHour)
      try await scenario("clearHistory", command: .clearHistory)
      try await scenario("clearAll", command: .clearAll)
      try await scenario("failure", command: .deleteLastHour, failure: true)
      try await scenario("optedInPending", command: .deleteLastHour, preference: true)
      print("COMPLETE scenarios=9 commands=3 earlyPermission=false callbacksBeforeReply=true")
    } catch let failure as Failure { print("FAIL stage=\(failure.stage)");exit(1) }
    catch { print("FAIL stage=unexpected-error");exit(1) }
  }
}
