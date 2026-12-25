import AppKit
import ClipCore
import ClipCoreTestSupport
import Foundation

private enum QuitProbeError: Error { case clear }

/// Drives the production normal-quit coordinator without NSApp or a visible window.
@main
@MainActor
enum QuitDropShutdownAppProbe {
  struct Failure: Error { let stage: String }
  nonisolated static let stepLimit: DispatchTimeInterval = .seconds(5)
  nonisolated static let holdLimit: DispatchTimeInterval = .seconds(30)
  nonisolated static func term(_ byte: UInt8) -> String {
    String(decoding: [UInt8](repeating: byte, count: 3), as: UTF8.self)
  }
  nonisolated static func snapshot(_ byte: UInt8, count: Int, external: Bool = false) -> RecordingSnapshot {
    let text = external ? String(repeating: term(byte), count: 4_000) : term(byte)
    return RecordingSnapshot(changeCount: count, [(PasteboardTypes.plainText, .text(text))])
  }
  static func require(_ condition: Bool, _ stage: String) throws {
    if !condition { throw Failure(stage: stage) }
  }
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
      DispatchQueue.global().asyncAfter(deadline: .now() + QuitDropShutdownAppProbe.stepLimit) {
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


  final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []
    private var mainClear = false
    func add(_ step: String) { lock.withLock { steps.append(step) } }
    var order: [String] { lock.withLock { steps } }
    func clearing() { lock.withLock { mainClear = Thread.isMainThread; steps.append("clearStarted") } }
    var clearedOnMain: Bool { lock.withLock { mainClear } }
  }
  final class Hold: @unchecked Sendable {
    let reached = Event()
    private let gate = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var calls = 0
    private var timedOut = false
    private var main = false
    let name: String
    let trace: Trace
    init(_ name: String, _ trace: Trace) { self.name = name; self.trace = trace }
    var expired: Bool { lock.withLock { timedOut } }
    var onMain: Bool { lock.withLock { main } }
    var writes: Int { lock.withLock { calls } }
    func release() { trace.add(name + "Released"); gate.signal() }
    func cleanup() { gate.signal() }
    func run<T>(_ body: () throws -> T) throws -> T {
      let n = lock.withLock { calls += 1; main = main || Thread.isMainThread; return calls }
      if n == 1 {
        trace.add(name + "Held")
        reached.resolve()
        if gate.wait(timeout: .now() + QuitDropShutdownAppProbe.holdLimit) == .timedOut {
          lock.withLock { timedOut = true }
        }
      }
      let result = try body()
      trace.add(name + String(n) + "Committed")
      return result
    }
  }
  struct Counts: Equatable {
    let rows: Int, seed: Int, drop: Int, second: Int, capture: Int, blobs: Int, orphans: Int
    var text: String { "rows=\(rows) seed=\(seed) drop=\(drop) second=\(second) capture=\(capture) blobs=\(blobs) orphans=\(orphans)" }
    static let zero = Counts(rows: 0, seed: 0, drop: 0, second: 0, capture: 0, blobs: 0, orphans: 0)
  }
  static func counts(_ store: ClipStore) throws -> Counts {
    func hits(_ byte: UInt8) throws -> Int {
      let page = try store.search(term(byte), in: .text)
      return page.pins.count + page.unpinned.items.count
    }
    let usage = try store.diskUsage()
    return Counts(rows: try store.page(.text).items.count, seed: try hits(97), drop: try hits(98),
                  second: try hits(99), capture: try hits(100), blobs: usage.blobFileCount, orphans: usage.orphanBlobCount)
  }
  static func controller(_ store: ClipStore, hold: Hold) -> DropToNotchController {
    DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
      screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil },
      now: { Date(timeIntervalSince1970: 1_800_000_001) },
      workQueue: DispatchQueue(label: "orbit.probe.quit-drops"),
      ingest: { ingestor, snapshot, context in try hold.run { try ingestor.ingest(snapshot, context: context) } })
  }
  static func seed(_ store: ClipStore) throws {
    _ = try store.ingest(snapshot(97, count: 1), context: CaptureContext(frontmostAppBundleID: nil,
      now: Date(timeIntervalSince1970: 1_800_000_000)))
  }

  static func enabled(_ name: String, releaseFirst: Bool = false, queued: Bool = false, captureHeld: Bool = false) async throws {
    let directory = try makeTemporaryStoreDirectory("quit-regression")
    defer { try? FileManager.default.removeItem(at: directory) }
    let observed = try await driveEnabled(name, directory: directory, releaseFirst: releaseFirst, queued: queued, captureHeld: captureHeld)
    let reopened = try counts(ClipStore(directory: directory))
    try require(observed == .zero && reopened == .zero, "persisted-after-clear")
    print("CASE \(name) live \(observed.text)")
    print("CASE \(name) reopened \(reopened.text)")
  }

  static func driveEnabled(_ name: String, directory: URL, releaseFirst: Bool, queued: Bool, captureHeld: Bool) async throws -> Counts {
    let store = try ClipStore(directory: directory)
    try seed(store)
    let trace = Trace()
    // Use one shared trace for deterministic write/coordinator order.
    let dropHold = Hold("drop", trace)
    defer { dropHold.cleanup() }
    let drops = controller(store, hold: dropHold)
    defer { drops.stop() }
    var feedback = 0, failures = 0, replies = 0, stops = 0, duplicateReplies = 0
    drops.onSaved = { _, _ in feedback += 1 }
    drops.onSaveFailed = { _ in failures += 1 }
    trace.add("accepted")
    try require(drops.handleDrop(snapshot: snapshot(98, count: 2, external: true)), "initial-admission")
    try require(await dropHold.reached.value(), "drop-not-held")
    try require(!dropHold.onMain && drops.highlightPanel == nil && drops.cardPanel == nil, "drop-isolation")
    var expected = ["accepted", "dropHeld"]
    if queued {
      drops.stop()
      trace.add("ordinaryStop")
      try require(drops.handleDrop(snapshot: snapshot(99, count: 3, external: true)), "queued-admission")
      trace.add("queuedAccepted")
      expected += ["ordinaryStop", "queuedAccepted"]
    }
    let captureHold = Hold("capture", trace)
    defer { captureHold.cleanup() }
    let capture: CaptureRetentionCoordinator? = captureHeld ? CaptureRetentionCoordinator(store: store,
      ingest: { snapshot, polled in try captureHold.run { try store.ingest(snapshot, polled: polled) } }) : nil
    if let capture {
      trace.add("captureAccepted")
      capture.submitCapture(polled: PolledCapture(changeCount: 4, context: CaptureContext(frontmostAppBundleID: nil,
        now: Date(timeIntervalSince1970: 1_800_000_002))), snapshot: { snapshot(100, count: 4) })
      try require(await captureHold.reached.value(), "capture-not-held")
      try require(!captureHold.onMain, "capture-on-main")
      expected += ["captureAccepted", "captureHeld"]
    }
    if releaseFirst {
      dropHold.release()
      await drops.drainForQuit()
      trace.add("settled")
      try require(feedback == 1 && (try counts(store)).rows == 2, "release-first-control")
      expected += ["dropReleased", "drop1Committed", "settled"]
    }
    let coordinator = NormalQuitCoordinator()
    let entered = Event(), drained = Event(), replied = Event()
    let pending = coordinator.request(isBench: false, clearOnQuit: true,
      stop: { stops += 1; trace.add("stopped"); drops.stopForQuit() },
      drain: {
        trace.add("drainEntered"); entered.resolve()
        await drops.drainForQuit()
        trace.add("dropsDrained"); drained.resolve()
        await capture?.drain()
        trace.add("captureDrained")
      },
      clear: { trace.clearing(); try store.clearAll(); trace.add("cleared") },
      onClearFailure: { _ in failures += 1 },
      reply: { replies += 1; trace.add("replied"); replied.resolve() })
    try require(pending && stops == 1, "quit-not-pending")
    try require(!drops.handleDrop(snapshot: snapshot(101, count: 8)), "shutdown-admitted-drop")
    trace.add("admissionBlocked")
    expected += ["stopped", "admissionBlocked", "drainEntered"]
    let repeatPending = coordinator.request(isBench: false, clearOnQuit: true,
      stop: { stops += 1 }, drain: {}, clear: {}, onClearFailure: { _ in failures += 1 }, reply: { duplicateReplies += 1 })
    try require(repeatPending && stops == 1, "repeated-request")
    try require(await entered.value(), "drain-not-entered")
    if !releaseFirst {
      let responsive = Event()
      DispatchQueue.main.async { trace.add("mainResponsive"); responsive.resolve() }
      try require(await responsive.value(), "main-blocked")
      try require(replies == 0 && !coordinator.didAttemptClear, "premature-reply")
      expected += ["mainResponsive", "dropReleased", "drop1Committed"]
      if queued { expected += ["drop2Committed"] }
      DispatchQueue.global().async { dropHold.release() }
    }
    try require(await drained.value(), "drops-not-drained")
    expected += ["dropsDrained"]
    if captureHeld {
      try require(replies == 0 && !coordinator.didAttemptClear && (try counts(store)).rows == 2, "capture-not-awaited")
      expected += ["captureReleased", "capture1Committed"]
      DispatchQueue.global().async { captureHold.release() }
    }
    try require(await replied.value(), "reply-lost")
    expected += ["captureDrained", "clearStarted", "cleared", "replied"]
    try require(trace.order == expected, "exact-order")
    try require(replies == 1 && duplicateReplies == 0 && failures == 0 && stops == 1 && coordinator.didAttemptClear, "reply-or-error-count")
    try require(!trace.clearedOnMain && !dropHold.expired && !captureHold.expired, "main-clear-or-timeout")
    try require(dropHold.writes == (queued ? 2 : 1), "admitted-write-count")
    try require(feedback == (releaseFirst ? 1 : 0) && drops.state == .idle, "feedback-state")
    try require(!drops.handleDrop(snapshot: snapshot(102, count: 9)), "post-clear-admission")
    await drops.drainForQuit()
    try require(!coordinator.request(isBench: false, clearOnQuit: true, stop: {}, drain: {}, clear: {},
      onClearFailure: { _ in failures += 1 }, reply: { duplicateReplies += 1 }), "completed-request-pending")
    try require(duplicateReplies == 0, "double-reply")
    print("CASE \(name) order=\(trace.order.joined(separator: ">"))")
    print("CASE \(name) feedback=\(feedback) idle=true replies=\(replies) errors=\(failures) admitted=\(dropHold.writes) clearOffMain=\(!trace.clearedOnMain)")
    return try counts(store)
  }

  static func unchanged(_ name: String, bench: Bool) async throws {
    let directory = try makeTemporaryStoreDirectory("quit-disabled-control")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    try seed(store)
    let trace = Trace(), hold = Hold("drop", Trace())
    defer { hold.cleanup() }
    let drops = controller(store, hold: hold)
    defer { drops.stop() }
    var effects = 0, reads = 0, saved: [ItemID] = []
    drops.onSaved = { id, _ in saved.append(id) }
    func option() -> Bool { reads += 1; return bench }
    let coordinator = NormalQuitCoordinator()
    let pending = coordinator.request(isBench: bench, clearOnQuit: option(), stop: { effects += 1 },
      drain: { effects += 1 }, clear: { trace.add("unexpectedClear") }, onClearFailure: { _ in effects += 1 }, reply: { effects += 1 })
    try require(!pending && effects == 0 && reads == (bench ? 0 : 1), "disabled-or-bench-effects")
    try require(drops.handleDrop(snapshot: snapshot(98, count: 2, external: true)), "normal-drop-refused")
    try require(await hold.reached.value(), "normal-drop-not-held")
    drops.stop()
    try require(drops.handleDrop(snapshot: snapshot(99, count: 3, external: true)), "ordinary-stop-blocked-later-drop")
    DispatchQueue.global().async { hold.release() }
    await drops.drainForQuit()
    // Both drops are saved, so both are told, also the first one, which ends after the ordinary stop.
    try require(!hold.expired && saved.count == 2 && Set(saved).count == 2 && hold.writes == 2,
                "normal-feedback feedback=\(saved.count) clips=\(Set(saved).count) writes=\(hold.writes) expired=\(hold.expired)")
    drops.stop()
    let observed = try counts(store)
    let reopened = try counts(ClipStore(directory: directory))
    try require(observed.rows == 3 && observed.seed == 1 && observed.drop == 1 && observed.second == 1
      && observed.blobs == 2 && observed.orphans == 0 && reopened == observed, "disabled-persistence")
    try require(!coordinator.didAttemptClear && effects == 0 && trace.order.isEmpty, "disabled-clear")
    print("CASE \(name) \(observed.text) feedback=\(saved.count) optionReads=\(reads) sideEffects=\(effects) ordinaryCancel=1")
  }

  static func failureControl() async throws {
    let coordinator = NormalQuitCoordinator(), replied = Event()
    var replies = 0, errors = 0
    try require(coordinator.request(isBench: false, clearOnQuit: true, stop: {}, drain: {},
      clear: { throw QuitProbeError.clear }, onClearFailure: { _ in errors += 1 },
      reply: { replies += 1; replied.resolve() }), "failure-not-pending")
    try require(await replied.value(), "failure-lost-reply")
    try require(errors == 1 && replies == 1 && coordinator.didAttemptClear, "failure-handling")
    print("CASE failureControl errors=1 replies=1 deletionSuccess=false")
  }

  static func main() async {
    do {
      try await enabled("held", captureHeld: true)
      try await enabled("releaseFirst", releaseFirst: true)
      try await enabled("queued", queued: true)
      try await enabled("missingCapture")
      try await unchanged("disabled", bench: false)
      try await unchanged("bench", bench: true)
      try await failureControl()
      print("COMPLETE scenarios=7 enabled=4 controls=3 lateRows=0 repliesOnce=true")
    } catch let failure as Failure { print("FAIL stage=\(failure.stage)"); exit(1) }
    catch { print("FAIL stage=unexpected-error"); exit(1) }
  }
}
