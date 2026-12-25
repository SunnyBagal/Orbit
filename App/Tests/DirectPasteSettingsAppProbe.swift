import AppKit
import ClipCore
import KeyboardShortcuts

/// Standalone probe for the Direct Paste card. Trust and System Settings are injected; the window
/// is never ordered front.
@main @MainActor
enum DirectPasteSettingsAppProbe {
  private struct Failure: Error { let message: String }

  private final class Access {
    var isTrusted = false
    var reads = 0
    var opened: [URL] = []
  }

  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    do {
      try verify()
      print("Direct Paste settings probe passed")
    } catch {
      print("Direct Paste settings probe failed: \(error)")
      exit(1)
    }
  }

  private static func verify() throws {
    let identifier = "orbit-direct-paste-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: identifier) else {
      throw Failure(message: "Could not create disposable preferences")
    }
    defer { defaults.removePersistentDomain(forName: identifier) }
    let shortcutName = KeyboardShortcuts.Name(identifier)
    defer { KeyboardShortcuts.reset(shortcutName) }

    let access = Access()
    weak var released: OrbitSettingsViewController?
    try autoreleasepool {
      released = try exercise(AppSettings(defaults: defaults, shortcutName: shortcutName), access)
    }
    try require(released == nil, "Controller did not deallocate")
    let reads = access.reads
    postActive()
    try require(access.reads == reads, "A released controller still read the permission")
  }

  private static func exercise(_ settings: AppSettings, _ access: Access) throws -> OrbitSettingsViewController {
    OrbitSettingsViewController.lastSelectedTab = .general
    let controller = OrbitSettingsViewController(
      settings: settings,
      onRevealFolder: { _ in },
      directPaste: DirectPasteAccess(
        isTrusted: { access.reads += 1; return access.isTrusted },
        openSettings: { access.opened.append($0) }
      )
    )
    let window = NSWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 640),
      styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    defer {
      window.contentViewController = nil
      window.contentView = nil
    }
    controller.view.layoutSubtreeIfNeeded()
    try require(!window.isVisible, "The probe window became visible")

    let on = "On. Soltro pastes for you."
    let off = "Off. Soltro copies, and you press ⌘V."
    var card = try directPasteCard(controller)
    let texts = find(NSTextField.self, in: card).map(\.stringValue).joined(separator: "\n")
    try require(access.opened.isEmpty, "Opening Settings opened System Settings")
    try require(texts.contains("Optional.") && texts.contains("That is all it uses the permission for.") &&
                texts.contains("then press ⌘V yourself"), "The card does not explain both paths")
    try require(find(NSSwitch.self, in: card).isEmpty && find(NSButton.self, in: card).isEmpty,
                "The card has a switch or checkbox")

    try require(status(card, off), "Untrusted state is not shown as Off")
    let recorder = find(KeyboardShortcuts.RecorderCocoa.self, in: controller.view).first
    try require(recorder != nil, "No shortcut recorder")
    access.isTrusted = true
    try require(status(card, off), "Status changed before the app became active")
    postActive()
    try require(status(card, on), "Granted permission is not shown as On")
    access.isTrusted = false
    postActive()
    try require(status(card, off), "Revoked permission is not shown as Off")
    try require(find(KeyboardShortcuts.RecorderCocoa.self, in: controller.view).first === recorder,
                "The status update rebuilt the tab")

    guard let button = find(OrbitPillButton.self, in: card).first else {
      throw Failure(message: "No settings button")
    }
    try require(button.accessibilityRole() == .button && button.acceptsFirstResponder &&
                button.accessibilityLabel() == AccessibilityPasteHint.settingsButtonTitle,
                "Button accessibility is wrong")
    _ = button.accessibilityPerformPress()
    for (characters, code) in [(" ", UInt16(49)), ("\r", UInt16(36))] {
      guard let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: characters,
        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
      ) else { throw Failure(message: "Could not synthesize a key event") }
      button.keyDown(with: event)
    }
    try require(access.opened == Array(repeating: AccessibilityPasteHint.accessibilitySettingsURL, count: 3),
                "Press, Space and Return did not each open the Accessibility pane once")

    for width in [334, 540, 640, 820] as [CGFloat] {
      for trusted in [false, true] {
        access.isTrusted = trusted
        window.setContentSize(NSSize(width: width, height: 640))
        controller.view.setFrameSize(NSSize(width: width, height: 640))
        controller.view.layoutSubtreeIfNeeded()
        controller.refresh()
        card = try directPasteCard(controller)
        try require(status(card, trusted ? on : off), "Wrong status at width \(width)")
        try checkLayout(card, width)
        try checkOverlap(card.superview?.subviews ?? [], "Cards overlap at width \(width)")
      }
    }

    // Other tabs neither read the permission nor lose an entry being typed.
    guard let filters = find(OrbitPillButton.self, in: controller.view)
      .first(where: { $0.accessibilityLabel() == "Filters" }) else { throw Failure(message: "No Filters tab") }
    _ = filters.accessibilityPerformPress()
    let fields = find(NSTextField.self, in: controller.view).filter(\.isEditable)
    fields.first?.stringValue = "half typed"
    let reads = access.reads
    access.isTrusted.toggle()
    postActive()
    let after = find(NSTextField.self, in: controller.view).filter(\.isEditable)
    try require(!fields.isEmpty && access.reads == reads && after.first?.stringValue == "half typed" &&
                after.elementsEqual(fields, by: ===), "Becoming active disturbed another tab")
    try require(!window.isVisible, "The probe window became visible")
    return controller
  }

  private static func checkLayout(_ view: NSView, _ width: CGFloat) throws {
    try checkOverlap(view.subviews, "Views overlap at width \(width)")
    for child in view.subviews {
      try require(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(child.frame),
                  "A view leaves its superview at width \(width)")
      if let label = child as? NSTextField {
        let fit = label.sizeThatFits(NSSize(width: label.frame.width, height: .greatestFiniteMagnitude))
        try require(label.frame.height + 0.5 >= fit.height, "A label is clipped at width \(width)")
      } else if let button = child as? OrbitPillButton {
        try require(button.frame.width + 0.5 >= button.fittingWidth, "The button is clipped at width \(width)")
      } else {
        try checkLayout(child, width)
      }
    }
  }

  private static func checkOverlap(_ views: [NSView], _ message: String) throws {
    for (index, first) in views.enumerated() {
      for second in views.dropFirst(index + 1) {
        let shared = first.frame.intersection(second.frame)
        try require(shared.width <= 0.5 || shared.height <= 0.5, message)
      }
    }
  }

  private static func directPasteCard(_ controller: OrbitSettingsViewController) throws -> NSView {
    let heading = find(NSTextField.self, in: controller.view).first { $0.stringValue == "Direct Paste" }
    guard let card = heading?.superview else { throw Failure(message: "No Direct Paste card") }
    return card
  }

  private static func status(_ card: NSView, _ text: String) -> Bool {
    find(NSTextField.self, in: card).contains {
      $0.stringValue == text && $0.accessibilityLabel() == "Accessibility permission: " + text
    }
  }

  private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
    view.subviews.flatMap { child in ((child as? T).map { [$0] } ?? []) + find(type, in: child) }
  }

  private static func postActive() {
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
  }

  private static func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message: message) }
  }
}
