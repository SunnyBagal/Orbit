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

final class LivePasteboardSnapshot: PasteboardSnapshot, @unchecked Sendable {
  let changeCount: Int
  let items: [any PasteboardItemSnapshot]
  private let pasteboard: NSPasteboard
  private let timings = PasteboardTimingBuffer()
  /// Checked by ClipCore after the lazy data reads.
  var currentChangeCount: Int { pasteboard.changeCount }

  init(_ pasteboard: NSPasteboard) {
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
