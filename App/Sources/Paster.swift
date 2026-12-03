import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ClipCore
import ImageIO
import os

/// Own writes and auto-paste (SPEC: Pasteboard writes, Paste, DD-14, DD-25).
@MainActor
enum Paster {
  private static let log = Logger(subsystem: "com.sunnybagal.orbit", category: "paste")

  enum Result: Equatable {
    case pasted
    case copiedOnly
    case copiedOnlyWithHint(String)
    case failed
  }

  static func writeMode(flags: NSEvent.ModifierFlags, plainTextByDefault: Bool) -> WriteMode {
    if flags.contains(.command) { return .copyOnly }
    if flags.contains(.shift) != plainTextByDefault { return .plainText }
    return .normal
  }

  /// Writes `id` to the pasteboard and resolves whether to post ⌘V through `PasteDecision`
  /// (SPEC: F044). The panels never activate Orbit, so there's no focus-return delay.
  @discardableResult
  static func paste(
    _ id: ItemID,
    mode: WriteMode,
    store: ClipStore,
    decision: PasteDecision = PasteDecision { AXIsProcessTrusted() }
  ) -> Result {
    let items: [NSPasteboardItem]
    do {
      items = try pasteboardItems(for: store.writePlan(for: id, mode: mode))
    } catch {
      log.error("write plan failed: \(String(describing: type(of: error)), privacy: .public)")
      return .failed
    }
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    guard pasteboard.writeObjects(items) else { return .failed }
    // Backup own-write guard for apps that strip private types (Q5).
    try? store.recordOwnWrite(itemID: id, changeCount: pasteboard.changeCount)

    switch decision.resolve(mode: mode) {
    case .postCommandV:
      postCommandV()
      return .pasted
    case .copyOnly:
      return .copiedOnly
    case .copyOnlyWithHint(let hint):
      log.notice("accessibility not granted: copied only")
      return .copiedOnlyWithHint(hint)
    }
  }

  private enum PlanError: Error { case invalidRepresentation }

  static func pasteboardItems(for plan: WritePlan) throws -> [NSPasteboardItem] {
    try plan.items.map { entries in
      let item = NSPasteboardItem()
      var deferred: [String: Data] = [:]
      for (type, value) in entries {
        switch value {
        case .data(let data):
          guard item.setData(data, forType: NSPasteboard.PasteboardType(type)) else {
            throw PlanError.invalidRepresentation
          }
        case .lazyImageConversion(let fromType):
          guard (type == PasteboardTypes.png || type == PasteboardTypes.tiff),
                case .data(let original) = entries[fromType] else {
            throw PlanError.invalidRepresentation
          }
          deferred[type] = original
        }
      }
      if !deferred.isEmpty {
        let provider = LazyImageProvider(sources: deferred)
        let types = deferred.keys.sorted().map { NSPasteboard.PasteboardType($0) }
        guard item.setDataProvider(provider, forTypes: types) else { throw PlanError.invalidRepresentation }
      }
      return item
    }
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

/// Uses the bytes retained by the plan, with no read from the pasteboard.
/// AppKit calls this only when a receiving app requests a promised format.
private final class LazyImageProvider: NSObject, NSPasteboardItemDataProvider {
  private let sources: [String: Data]

  init(sources: [String: Data]) { self.sources = sources }

  func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                  provideDataForType type: NSPasteboard.PasteboardType) {
    guard let original = sources[type.rawValue] else { return }
    autoreleasepool {
      let options = [kCGImageSourceShouldCache: false] as CFDictionary
      guard let source = CGImageSourceCreateWithData(original as CFData, options) else { return }
      let output = NSMutableData()
      guard let destination = CGImageDestinationCreateWithData(output, type.rawValue as CFString, 1, nil)
      else { return }
      CGImageDestinationAddImageFromSource(destination, source, 0, nil)
      guard CGImageDestinationFinalize(destination) else { return }
      item.setData(output as Data, forType: type)
    }
  }
}
