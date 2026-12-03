import AppKit
import ClipCore

@MainActor
final class HistoryContextMenu: NSObject, NSMenuDelegate {
  enum Action: Equatable { case paste(WriteMode), togglePin, preview, delete }

  private struct Choice {
    let id: ItemID
    let action: Action
  }

  private(set) var isTracking = false
  var onTracking: ((Bool) -> Void)?
  var onAction: ((ItemID, Action) -> Void)?

  func menu(for id: ItemID, pinned: Bool, plainTextByDefault: Bool = false) -> NSMenu {
    let menu = NSMenu()
    menu.delegate = self
    let items: [(String, Action)] = [
      ("Paste", .paste(plainTextByDefault ? .plainText : .normal)), ("Paste as Plain Text", .paste(.plainText)),
      (pinned ? "Unpin" : "Pin", .togglePin), ("Preview", .preview), ("Delete", .delete),
    ]
    for (title, action) in items {
      let item = menu.addItem(withTitle: title, action: #selector(choose(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = Choice(id: id, action: action)
    }
    return menu
  }

  func menuWillOpen(_ menu: NSMenu) {
    isTracking = true
    onTracking?(true)
  }

  func menuDidClose(_ menu: NSMenu) {
    isTracking = false
    onTracking?(false)
  }

  @objc private func choose(_ sender: NSMenuItem) {
    guard let choice = sender.representedObject as? Choice else { return }
    onAction?(choice.id, choice.action)
  }
}
