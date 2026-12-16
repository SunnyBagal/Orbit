import AppKit
import ApplicationServices
import ClipCore

/// One short explanation of what Orbit keeps and why Accessibility is optional, so launch
/// never has to call the macOS prompt. Shows once, never prompts, and is non-activating so the
/// user's app stays the paste destination. Allocates nothing until shown and releases the panel
/// when closed.
@MainActor
final class AccessibilityWelcome: NSObject, NSWindowDelegate {
  static let live = AccessibilityWelcome()
  static let shownKey = "OrbitAccessibilityExplained"
  /// Heading, three body paragraphs, then the footnote.
  static let texts = [
    "Orbit keeps what you copy",
    "Text, images and links to files you copy go into a history stored on this Mac. You can pause this or ignore apps at any time.",
    "Pasting straight into your app is optional. Orbit does it by pressing ⌘V for you, and macOS requires Accessibility permission for that.",
    "Without it, choosing a clip copies it, and you press ⌘V yourself.",
    "If Orbit isn’t in the Accessibility list, click + and choose it from Applications.",
  ]
  private static let textWidth: CGFloat = 340

  private(set) var panel: NSPanel?
  private let defaults: UserDefaults
  private let isTrusted: () -> Bool
  private let openSettings: (URL) -> Void
  /// Never makes the panel key: it appears by itself, even at login. Clicking it still focuses it.
  private let present: (NSPanel) -> Void

  init(defaults: UserDefaults = .standard,
       isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
       openSettings: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
       present: @escaping (NSPanel) -> Void = { $0.orderFrontRegardless() }) {
    self.defaults = defaults
    self.isTrusted = isTrusted
    self.openSettings = openSettings
    self.present = present
  }

  func showIfNeeded() {
    guard panel == nil, !defaults.bool(forKey: Self.shownKey), !isTrusted() else { return }
    let panel = makePanel()
    self.panel = panel
    present(panel)
    NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
      .announcement: Self.texts[0],
      .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
    defaults.set(true, forKey: Self.shownKey)
  }

  func dismiss() {
    panel?.delegate = nil
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
  }

  func windowWillClose(_ notification: Notification) {
    panel = nil
  }

  private func makePanel() -> NSPanel {
    let panel = WelcomePanel(
      contentRect: .zero,
      styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered,
      defer: true
    )
    panel.title = "Orbit"
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.autorecalculatesKeyViewLoop = true
    panel.delegate = self

    let labels = Self.texts.map { text in
      let label = NSTextField(wrappingLabelWithString: text)
      label.isSelectable = false
      label.preferredMaxLayoutWidth = Self.textWidth
      return label
    }
    labels[0].font = .systemFont(ofSize: 15, weight: .semibold)
    labels[labels.count - 1].font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    labels[labels.count - 1].textColor = .secondaryLabelColor

    // No Return button: the panel can appear while the user types, and Settings must be a choice.
    let manualButton = NSButton(title: "Paste Manually", target: self, action: #selector(pasteManually))
    let settingsButton = NSButton(title: AccessibilityPasteHint.settingsButtonTitle,
                                  target: self, action: #selector(openAccessibilitySettings))
    settingsButton.setAccessibilityLabel(AccessibilityPasteHint.settingsButtonAccessibilityLabel)
    let buttons = NSStackView()
    buttons.addView(manualButton, in: .trailing)
    buttons.addView(settingsButton, in: .trailing)

    let stack = NSStackView(views: labels + [buttons])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 10
    stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
    NSLayoutConstraint.activate(
      (labels + [buttons]).map { $0.widthAnchor.constraint(equalToConstant: Self.textWidth) })

    panel.contentView = stack
    panel.setContentSize(stack.fittingSize)
    panel.center()
    return panel
  }

  @objc private func pasteManually() {
    dismiss()
  }

  @objc private func openAccessibilitySettings() {
    openSettings(AccessibilityPasteHint.accessibilitySettingsURL)
    dismiss()
  }
}

private final class WelcomePanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  /// Esc: paste manually.
  override func cancelOperation(_ sender: Any?) { close() }
}
