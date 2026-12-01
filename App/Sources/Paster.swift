import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ClipCore
import os

/// Own writes and auto-paste (SPEC: Pasteboard writes, Paste, DD-14, DD-25).
@MainActor
enum Paster {
  private static let log = Logger(subsystem: "com.sunnybagal.orbit", category: "paste")

  enum Result { case pasted, copiedOnlyNoAccessibility, failed }

  /// Writes `id` to the pasteboard and, unless `mode` is copy-only, posts ⌘V into the
  /// frontmost app. The panels never activate Orbit, so there's no focus-return delay.
  @discardableResult
  static func paste(_ id: ItemID, mode: WriteMode, store: ClipStore) -> Result {
    let plan: WritePlan
    do { plan = try store.writePlan(for: id, mode: mode) } catch {
      log.error("write plan failed: \(String(describing: type(of: error)), privacy: .public)")
      return .failed
    }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    let items: [NSPasteboardItem] = plan.items.map { entries in
      let item = NSPasteboardItem()
      for (type, value) in entries {
        if case .data(let data) = value { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
      }
      return item
    }
    pasteboard.writeObjects(items)
    // Backup own-write guard for apps that strip private types (Q5).
    try? store.recordOwnWrite(itemID: id, changeCount: pasteboard.changeCount)

    guard mode != .copyOnly else { return .pasted }
    guard AXIsProcessTrusted() else {
      log.notice("accessibility not granted: copied only")
      return .copiedOnlyNoAccessibility
    }
    postCommandV()
    return .pasted
  }

  /// ⌘V via CGEvent: combined session state, left-⌘ bit, local keyboard suppressed
  /// during the post. QWERTY-under-⌘ layouts (copy-exactly #12) come in a later slice.
  static func postCommandV() {
    let source = CGEventSource(stateID: .combinedSessionState)
    source?.setLocalEventsFilterDuringSuppressionState(
      [.permitLocalMouseEvents, .permitSystemDefinedEvents], state: .eventSuppressionStateSuppressionInterval)
    let flags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x000008)
    let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
    let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
    down?.flags = flags
    up?.flags = flags
    down?.post(tap: .cgSessionEventTap)
    up?.post(tap: .cgSessionEventTap)
  }

  /// Asks macOS to show the Accessibility prompt (first run / missing permission).
  static func requestAccessibilityIfNeeded() {
    let key = "AXTrustedCheckOptionPrompt" as CFString
    _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
  }
}
