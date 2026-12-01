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

  init(_ pasteboard: NSPasteboard) {
    changeCount = pasteboard.changeCount
    items = (pasteboard.pasteboardItems ?? []).map(LivePasteboardItem.init)
  }
}
