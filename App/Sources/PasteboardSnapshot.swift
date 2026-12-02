import AppKit
import ClipCore

/// Adapts the live `NSPasteboard` to ClipCore's snapshot protocol.
/// The type list is captured up front; data is read only when ClipCore asks.
final class LivePasteboardItem: PasteboardItemSnapshot, @unchecked Sendable {
  private let item: NSPasteboardItem
  let types: [String]

  init(_ item: NSPasteboardItem) {
    self.item = item
    self.types = item.types.map(\.rawValue)
  }

  func data(forType type: String) -> Data? {
    item.data(forType: NSPasteboard.PasteboardType(type))
  }
}

final class LivePasteboardSnapshot: PasteboardSnapshot, @unchecked Sendable {
  let changeCount: Int
  let items: [any PasteboardItemSnapshot]
  private let pasteboard: NSPasteboard
  /// Checked by ClipCore after the lazy data reads.
  var currentChangeCount: Int { pasteboard.changeCount }

  init(_ pasteboard: NSPasteboard) {
    self.pasteboard = pasteboard
    items = (pasteboard.pasteboardItems ?? []).map(LivePasteboardItem.init)
    // Read after the items: if the pasteboard changed while they were listed, the count
    // is newer than the poll that asked for this snapshot, so capture drops it.
    changeCount = pasteboard.changeCount
  }
}
