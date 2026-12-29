import AppKit
import ClipCore
import Dispatch
import Foundation

private final class PasteboardTimingBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var timings: [PasteboardReadTiming] = []

  func append(_ timing: PasteboardReadTiming) {
    lock.withLock { timings.append(timing) }
  }

  func drain() -> [PasteboardReadTiming] {
    lock.withLock {
      defer { timings.removeAll() }
      return timings
    }
  }
}

/// Adapts the live `NSPasteboard` to ClipCore's snapshot protocol.
/// The type list is captured up front; data is read only when ClipCore asks.
final class LivePasteboardItem: PasteboardItemSnapshot, @unchecked Sendable {
  private let item: NSPasteboardItem
  private let timings: PasteboardTimingBuffer?
  let types: [String]

  fileprivate init(_ item: NSPasteboardItem, timings: PasteboardTimingBuffer?) {
    self.item = item
    self.timings = timings
    self.types = item.types.map(\.rawValue)
  }

  func data(forType type: String) -> Data? {
    let start = DispatchTime.now().uptimeNanoseconds
    let data = item.data(forType: NSPasteboard.PasteboardType(type))
    let elapsedNs = DispatchTime.now().uptimeNanoseconds &- start
    timings?.append(PasteboardReadTiming(type: type, durationMilliseconds: Double(elapsedNs) / 1_000_000))
    return data
  }
}

/// A snapshot that records how long each type read took (UTI and ms, never content).
protocol TimedPasteboardSnapshot: PasteboardSnapshot {
  func drainReadTimings() -> [PasteboardReadTiming]
}

final class LivePasteboardSnapshot: PasteboardSnapshot, TimedPasteboardSnapshot, @unchecked Sendable {
  let changeCount: Int
  let items: [any PasteboardItemSnapshot]
  private let pasteboard: NSPasteboard
  private let timings = PasteboardTimingBuffer()
  /// Checked by ClipCore after the lazy data reads.
  var currentChangeCount: Int { pasteboard.changeCount }

  /// The types and the change count, for a look that reads nothing.
  @MainActor static func look(at pasteboard: NSPasteboard) -> (types: Set<String>, changeCount: Int) {
    let types = (pasteboard.pasteboardItems ?? []).flatMap(\.types)
    return (Set(types.map(\.rawValue)), pasteboard.changeCount)
  }

  @MainActor init(_ pasteboard: NSPasteboard) {
    self.pasteboard = pasteboard
    let buffer = self.timings
    items = (pasteboard.pasteboardItems ?? []).map { LivePasteboardItem($0, timings: buffer) }
    // Read after the items: if the pasteboard changed while they were listed, the count
    // is newer than the poll that asked for this snapshot, so capture drops it.
    changeCount = pasteboard.changeCount
  }

  /// Returns and clears recorded per-type read durations (UTI and ms only, never content).
  func drainReadTimings() -> [PasteboardReadTiming] {
    timings.drain()
  }
}

/// A copy that a look saw marked as secret. The types are all that is needed to take it back, so it doesn't
/// matter if another copy is on the pasteboard by the time the capture queue gets there.
final class MarkedCopy: PasteboardSnapshot, PasteboardItemSnapshot, Sendable {
  let changeCount: Int
  let types: [String]
  var items: [any PasteboardItemSnapshot] { [self] }

  init(changeCount: Int, types: Set<String>) {
    self.changeCount = changeCount
    self.types = Array(types)
  }

  func data(forType type: String) -> Data? { nil }
}

/// A copy whose app was asked for more and didn't answer in time. Nothing of the answer is used.
final class UnansweredCopy: PasteboardSnapshot, Sendable {
  let changeCount: Int
  var items: [any PasteboardItemSnapshot] { [] }

  init(changeCount: Int) { self.changeCount = changeCount }
}

/// Bounds the sealed snapshots waiting on the capture queue: how many and how many bytes.
/// Past either limit a poll falls back to a live read at capture time, as before sealing.
final class SealedSnapshotBudget: @unchecked Sendable {
  static let maxQueued = 8
  static let maxQueuedBytes = 32_000_000
  /// One snapshot stops sealing further types once it holds this much.
  static let maxSnapshotBytes = 8_000_000

  private let lock = NSLock()
  private var queued = 0
  private var bytes = 0

  func reserve() -> Bool {
    lock.withLock {
      guard queued < Self.maxQueued, bytes < Self.maxQueuedBytes else { return false }
      queued += 1
      return true
    }
  }

  /// Whether a snapshot of `count` bytes keeps the queue within `maxQueuedBytes`.
  func fits(_ count: Int) -> Bool { lock.withLock { bytes + count <= Self.maxQueuedBytes } }

  /// Bytes held by sealed snapshots waiting on the capture queue.
  var queuedBytes: Int { lock.withLock { bytes } }

  func add(bytes count: Int) { lock.withLock { bytes += count } }

  func release(bytes count: Int) {
    lock.withLock {
      queued -= 1
      bytes -= count
    }
  }
}

/// One pasteboard item with its text, file URLs and other kept types read already.
/// Images and anything not sealed are still read from the live item when asked.
private final class SealedPasteboardItem: PasteboardItemSnapshot, @unchecked Sendable {
  let types: [String]
  private let sealed: [String: Data]
  private let live: any PasteboardItemSnapshot

  init(live: any PasteboardItemSnapshot, sealed: [String: Data]) {
    self.live = live
    self.sealed = sealed
    types = live.types
  }

  func data(forType type: String) -> Data? {
    if let data = sealed[type] { return data }
    return live.data(forType: type)
  }
}

/// The pasteboard as one poll saw it, read at that moment, off the main thread. Capture can
/// run seconds later behind a long rewrite; the copy still stores in poll order, once.
///
/// A read that straddles a change still drops: `currentChangeCount` follows the live
/// pasteboard, so a snapshot whose reads may have mixed two copies (or that left an image
/// to read later) is stored only if the pasteboard is still at the polled count.
final class SealedPasteboardSnapshot: PasteboardSnapshot, TimedPasteboardSnapshot, @unchecked Sendable {
  let changeCount: Int
  let items: [any PasteboardItemSnapshot]
  private let live: LivePasteboardSnapshot
  private let followsLive: Bool
  private let budget: SealedSnapshotBudget
  private let sealedBytes: Int

  var currentChangeCount: Int { followsLive ? live.currentChangeCount : changeCount }

  private init(changeCount: Int, items: [any PasteboardItemSnapshot], live: LivePasteboardSnapshot,
               followsLive: Bool, budget: SealedSnapshotBudget, sealedBytes: Int) {
    self.changeCount = changeCount
    self.items = items
    self.live = live
    self.followsLive = followsLive
    self.budget = budget
    self.sealedBytes = sealedBytes
  }

  deinit { budget.release(bytes: sealedBytes) }

  func drainReadTimings() -> [PasteboardReadTiming] { live.drainReadTimings() }

  /// Reads what capture would keep now, or returns the plain live snapshot when capture would
  /// skip this copy anyway, the queue is over its budget, or nothing needs sealing.
  /// `onSkip` runs in the first case only.
  @MainActor static func take(
    _ pasteboard: NSPasteboard, polledChangeCount: Int, settings: Settings, frontmostApp: String?,
    budget: SealedSnapshotBudget, onSkip: () -> Void = {}
  ) -> any PasteboardSnapshot {
    take(LivePasteboardSnapshot(pasteboard), polledChangeCount: polledChangeCount, settings: settings,
         frontmostApp: frontmostApp, budget: budget, onSkip: onSkip)
  }

  /// The same with a copy that the main thread has listed, on the thread that reads it.
  static func take(
    _ live: LivePasteboardSnapshot, polledChangeCount: Int, settings: Settings, frontmostApp: String?,
    budget: SealedSnapshotBudget, onSkip: () -> Void = {}
  ) -> any PasteboardSnapshot {
    // A newer copy: this poll's app says nothing about it, so its own poll reads it.
    guard live.changeCount == polledChangeCount else { return live }
    let types = live.allTypes
    guard SealedCapture.mayRead(types: types, settings: settings) else { onSkip(); return live }
    guard budget.reserve() else { return live }

    // The source marker names the app; a denied source or frontmost app means nothing is read.
    var sealedByItem: [[String: Data]] = Array(repeating: [:], count: live.items.count)
    var total = 0
    var sourceApp: String?
    for (index, item) in live.items.enumerated() where item.types.contains(PasteboardTypes.source) {
      let data = item.data(forType: PasteboardTypes.source) ?? Data()
      sealedByItem[index][PasteboardTypes.source] = data
      total += data.count
      guard let app = String(data: data, encoding: .utf8), !app.isEmpty else { continue }
      guard settings.permitsCapture(from: app) else { budget.release(bytes: 0); onSkip(); return live }
      if sourceApp == nil { sourceApp = app }
    }
    if sourceApp == nil, !settings.permitsCapture(from: frontmostApp) { budget.release(bytes: 0); onSkip(); return live }

    for (index, item) in live.items.enumerated() {
      var seen: Set<String> = []
      for type in item.types where seen.insert(type).inserted {
        guard SealedCapture.isSealable(type, allTypes: types) else { continue }
        let data = item.data(forType: type) ?? Data()
        // A type that would pass either limit is dropped, not truncated: this poll reads live.
        guard total + data.count <= SealedSnapshotBudget.maxSnapshotBytes,
              budget.fits(total + data.count) else {
          budget.release(bytes: 0)
          return live
        }
        sealedByItem[index][type] = data
        total += data.count
      }
    }
    budget.add(bytes: total)
    let sealedItems: [any PasteboardItemSnapshot] = zip(live.items, sealedByItem).map {
      SealedPasteboardItem(live: $0, sealed: $1)
    }
    // Follow the live count while anything is still read later (an image, or types left
    // unsealed by the size limit) or the reads ran across a change.
    let unsealedLeft = live.items.enumerated().contains { index, item in
      item.types.contains { type in
        SealedCapture.isSealable(type, allTypes: types) && sealedByItem[index][type] == nil
      }
    }
    let followsLive = SealedCapture.offersImage(types: types) || unsealedLeft
      || live.currentChangeCount != polledChangeCount
    return SealedPasteboardSnapshot(
      changeCount: polledChangeCount, items: sealedItems, live: live,
      followsLive: followsLive, budget: budget, sealedBytes: total)
  }
}

/// The sealed snapshot of one poll, handed from `sealQueue` to the capture queue.
final class SealedSnapshotFuture: @unchecked Sendable {
  private let ready = DispatchSemaphore(value: 0), lock = NSLock()
  private var snapshot: (any PasteboardSnapshot)?

  /// The first one counts.
  func set(_ snapshot: any PasteboardSnapshot) {
    let isFirst = lock.withLock {
      defer { self.snapshot = self.snapshot ?? snapshot }
      return self.snapshot == nil
    }
    if isFirst { ready.signal() }
  }

  /// `snapshot` counts if the read isn't finished by then. Not a wait with a time limit: on a queue of low
  /// priority like the capture queue's, macOS ends a wait of 0.1 s only after 0.24 s.
  func set(_ snapshot: any PasteboardSnapshot, after seconds: TimeInterval) {
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInteractive))
    timer.schedule(deadline: .now() + seconds, leeway: .nanoseconds(0))
    timer.setEventHandler { [self] in
      set(snapshot)
      timer.cancel()
    }
    timer.activate()
  }

  /// Waits for the read to finish, which does not depend on the capture queue's backlog.
  var value: any PasteboardSnapshot {
    ready.wait()
    return lock.withLock { snapshot! }
  }
}
