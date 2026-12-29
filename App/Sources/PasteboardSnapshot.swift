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

/// Reads the data of one copy. `NSPasteboard(name:)` gives the same object to every thread, and two threads that use
/// it at once can end Orbit, even if one only asks for the `changeCount`. So that object stays on the main thread,
/// which makes a reference of its own for each copy, and the thread that reads the copy gets only that.
/// For one thread at a time.
final class PasteboardData: @unchecked Sendable {
  private let board: Pasteboard?
  /// The reference couldn't be made or used, which says nothing about the copy.
  private(set) var hasFailed: Bool

  /// Asks no app for anything, so the main thread doesn't wait for one.
  @MainActor init(_ pasteboard: NSPasteboard) {
    board = Self.isSetUp() ? Self.create(pasteboard.name) : nil
    hasFailed = board == nil
  }

  /// Gives nothing, whatever is asked.
  init() { (board, hasFailed) = (nil, true) }

  /// Whether no other copy came. A format that an app adds to this one doesn't count. If the question itself fails,
  /// nobody knows, which isn't the same as another copy: see `hasFailed`.
  var isCurrent: Bool {
    guard let board else { return false }
    let status = Int(Self.countItems(board))
    if status != Int(noErr), status != badPasteboardSyncErr { hasFailed = true }
    return status == Int(noErr)
  }

  /// `types`: what `NSPasteboard` lists for the item. `nil`: its app didn't give it, another copy came, or it failed.
  func data(_ type: String, at index: Int, types: [String]) -> Data? {
    guard let board, types.contains(type) else { return nil }
    var item: PasteboardItemID?, data: CFData?
    var status = PasteboardGetItemIdentifier(board, index + 1, &item)
    if status == noErr, let item { status = PasteboardCopyItemFlavorData(board, item, type as CFString, &data) }
    switch Int(status) {
    case Int(noErr) where item != nil: return data as Data?
    case badPasteboardSyncErr: return nil
    case badPasteboardFlavorErr:
      // `NSPasteboard` lists a UTF-8 text for one in UTF-16. Carbon would make it with other line ends.
      let external = "public.utf16-external-plain-text", isExternal = types.contains(external)
      guard type == PasteboardTypes.plainText,
            let bytes = self.data(isExternal ? external : Self.utf16Text, at: index, types: types) else { return nil }
      return String(data: bytes, encoding: isExternal ? .utf16 : .utf16LittleEndian).map { Data($0.utf8) }
    default:
      hasFailed = true
      return nil
    }
  }

  private static let utf16Text = "public.utf16-plain-text"
  /// Only a probe replaces this.
  @MainActor static var create: (NSPasteboard.Name) -> Pasteboard? = {
    var board: Pasteboard?
    guard PasteboardCreate($0.rawValue as CFString, &board) == noErr, let board else { return nil }
    _ = PasteboardSynchronize(board)
    return board
  }
  /// Only a probe replaces this, while nothing is read.
  nonisolated(unsafe) static var countItems: @Sendable (Pasteboard) -> OSStatus = {
    var count = 0
    return PasteboardGetItemCount($0, &count)
  }
  @MainActor private static var isReady = false

  /// The first use sets up tables for the whole process, which two threads at once can't do. So the main thread does
  /// it, on a clipboard of its own, before another thread gets a reference. If it fails, the next copy tries again.
  @MainActor @discardableResult static func isSetUp() -> Bool {
    if isReady { return true }
    let own = NSPasteboard.withUniqueName()
    defer { own.releaseGlobally() }
    own.clearContents()
    own.setString("-", forType: .string)
    var item: PasteboardItemID?, types: CFArray?, data: CFData?
    guard let board = create(own.name), PasteboardGetItemIdentifier(board, 1, &item) == noErr, let item else { return false }
    isReady = PasteboardCopyItemFlavors(board, item, &types) == noErr
      && PasteboardCopyItemFlavorData(board, item, utf16Text as CFString, &data) == noErr
    return isReady
  }
}

/// Adapts an item that `NSPasteboard` listed to ClipCore's snapshot protocol.
/// The type list is captured up front; data is read only when ClipCore asks.
final class LivePasteboardItem: PasteboardItemSnapshot, @unchecked Sendable {
  private let index: Int
  private let source: PasteboardData
  private let timings: PasteboardTimingBuffer?
  let types: [String]

  fileprivate init(_ types: [String], at index: Int, from source: PasteboardData, timings: PasteboardTimingBuffer?) {
    self.index = index
    self.source = source
    self.timings = timings
    self.types = types
  }

  func data(forType type: String) -> Data? {
    let start = DispatchTime.now().uptimeNanoseconds
    let data = source.data(type, at: index, types: types)
    let elapsedNs = DispatchTime.now().uptimeNanoseconds &- start
    timings?.append(PasteboardReadTiming(type: type, durationMilliseconds: Double(elapsedNs) / 1_000_000))
    return data
  }
}

/// A snapshot that records how long each type read took (UTI and ms, never content).
protocol TimedPasteboardSnapshot: PasteboardSnapshot {
  func drainReadTimings() -> [PasteboardReadTiming]
  /// It couldn't be read, which says nothing about the copy: see `UnreadCopy`.
  var hasFailed: Bool { get }
}

/// A copy that couldn't be read. It isn't taken for an empty one, and the main thread lists it anew at the next look.
struct UnreadCopy: Error {}

final class LivePasteboardSnapshot: PasteboardSnapshot, TimedPasteboardSnapshot, @unchecked Sendable {
  let changeCount: Int
  let items: [any PasteboardItemSnapshot]
  var hasFailed: Bool { source.hasFailed }
  private let source: PasteboardData
  private let timings = PasteboardTimingBuffer()
  /// Checked by ClipCore after the lazy data reads: another count if another copy came, or if this one couldn't be
  /// read, so that it isn't saved with less than it has.
  var currentChangeCount: Int { !hasFailed && source.isCurrent ? changeCount : changeCount + 1 }

  /// The types and the change count, for a look that reads nothing.
  @MainActor static func look(at pasteboard: NSPasteboard) -> (types: Set<String>, changeCount: Int) {
    let types = (pasteboard.pasteboardItems ?? []).flatMap(\.types)
    return (Set(types.map(\.rawValue)), pasteboard.changeCount)
  }

  @MainActor init(_ pasteboard: NSPasteboard) {
    let first = pasteboard.changeCount
    let listed = (pasteboard.pasteboardItems ?? []).map { $0.types.map(\.rawValue) }
    // After the list, as a reference doesn't see a format that another app adds later.
    let made = PasteboardData(pasteboard), timings = self.timings
    // Read after the items: if the pasteboard changed while they were listed, the count
    // is newer than the poll that asked for this snapshot, so capture drops it.
    changeCount = pasteboard.changeCount
    // Another copy came between the list and the reference to it. These types say nothing about that one, which can
    // be secret, so nothing of it is read.
    let source = changeCount == first ? made : PasteboardData()
    self.source = source
    items = listed.enumerated().map { LivePasteboardItem($1, at: $0, from: source, timings: timings) }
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
  var hasFailed: Bool { live.hasFailed }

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
