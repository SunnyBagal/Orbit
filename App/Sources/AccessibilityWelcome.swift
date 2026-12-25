import AppKit
import ApplicationServices
import ClipCore
import KeyboardShortcuts

/// One short welcome: what Orbit keeps, how to open it, that it looks for agents, and why
/// Accessibility is optional, so launch never has to call the macOS prompt. Shows once, never
/// prompts, and is non-activating so the user's app stays the paste destination. Allocates nothing
/// until shown and releases the panel when closed.
@MainActor
final class AccessibilityWelcome: NSObject, NSWindowDelegate {
  static let live = AccessibilityWelcome()
  static let shownKey = "OrbitAccessibilityExplained"

  /// What is true on this Mac when the welcome appears.
  struct Facts {
    /// The shortcut that is set, such as "⌃⌘V", or nil when there is none.
    var shortcut: String?
    /// The welcome's screen has a notch, and resting the pointer on it opens Orbit.
    var opensFromNotch: Bool
    var looksForAgents: Bool

    @MainActor static func live(_ defaults: UserDefaults) -> Facts {
      // `center()` puts the panel on the first screen.
      let hasNotch = (NSScreen.screens.first?.safeAreaInsets.top ?? 0) > 0
      return Facts(shortcut: KeyboardShortcuts.getShortcut(for: Hotkey.name)?.description,
                   opensFromNotch: hasNotch && HoverPreferences(defaults: defaults).isEnabled(hasNotch: true),
                   looksForAgents: OrbitWorkspace.shared.showsRunningAgents)
    }

    var howToOpen: String {
      switch (shortcut, opensFromNotch) {
      case (let keys?, true): "To open Soltro, press \(keys) or point at the notch."
      case (let keys?, false): "To open Soltro, press \(keys)."
      case (nil, true): "To open Soltro, point at the notch."
      case (nil, false): "To open Soltro, click its icon in the menu bar."
      }
    }
  }

  static let title = "Soltro keeps what you copy"
  static let history = "Text, images and file links stay in a history on this Mac. You can pause it any time."
  static let agents = "Soltro also looks for running coding agents. Turn that off in Settings, General, Agents."
  static let paste = "Soltro can press ⌘V for you if you allow it under Accessibility. That’s optional: without it, you press ⌘V yourself."
  static let footnote = "Soltro isn’t in that list? Click + and choose it from Applications. Settings, General lists all it’s used for."

  /// VoiceOver reads "⌃" as an arrowhead, so it gets the names of the keys.
  static func spoken(_ text: String) -> String {
    [("⌃", "Control-"), ("⌥", "Option-"), ("⇧", "Shift-"), ("⌘", "Command-")]
      .reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
  }
  private static let textWidth: CGFloat = 340

  private(set) var panel: NSPanel?
  private let defaults: UserDefaults
  private let isTrusted: () -> Bool
  private let facts: @MainActor () -> Facts
  private let openSettings: (URL) -> Void
  /// Never makes the panel key: it appears by itself, even at login. Clicking it still focuses it.
  private let present: (NSPanel) -> Void

  init(defaults: UserDefaults = .standard,
       isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
       facts: (@MainActor () -> Facts)? = nil,
       openSettings: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
       present: @escaping (NSPanel) -> Void = { $0.orderFrontRegardless() }) {
    self.defaults = defaults
    self.isTrusted = isTrusted
    self.facts = facts ?? { Facts.live(defaults) }
    self.openSettings = openSettings
    self.present = present
  }

  /// Someone who already gave Accessibility sees it only as a new user, not after an update.
  func showIfNeeded() {
    guard panel == nil, !defaults.bool(forKey: Self.shownKey) else { return }
    let trusted = isTrusted()
    guard !trusted || defaults.bool(forKey: AppSettings.newUserKey) else { return }
    let panel = makePanel(facts(), offersPaste: !trusted)
    self.panel = panel
    present(panel)
    NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
      .announcement: Self.title,
      .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
    defaults.set(true, forKey: Self.shownKey)
    defaults.removeObject(forKey: AppSettings.newUserKey)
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

  private func makePanel(_ facts: Facts, offersPaste: Bool) -> NSPanel {
    let panel = WelcomePanel(
      contentRect: .zero,
      styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered,
      defer: true
    )
    panel.title = "Soltro"
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.autorecalculatesKeyViewLoop = true
    panel.delegate = self

    func label(_ text: String, _ font: NSFont = .preferredFont(forTextStyle: .body)) -> NSTextField {
      let label = NSTextField(wrappingLabelWithString: text)
      label.isSelectable = false
      label.preferredMaxLayoutWidth = Self.textWidth
      label.font = font
      label.cell?.setAccessibilityValue(Self.spoken(text)) // VoiceOver reads the cell.
      return label
    }
    let titleSize = NSFont.preferredFont(forTextStyle: .title3).pointSize
    var labels = [label(Self.title, .systemFont(ofSize: titleSize, weight: .semibold)),
                  label(facts.howToOpen), label(Self.history)]
    if facts.looksForAgents { labels.append(label(Self.agents)) }

    // No Return button: the panel can appear while the user types, and Settings must be a choice.
    var choices = [NSButton(title: offersPaste ? "Paste Manually" : "OK", target: self, action: #selector(close))]
    if offersPaste {
      let footnote = label(Self.footnote, .preferredFont(forTextStyle: .subheadline))
      footnote.textColor = .secondaryLabelColor
      labels += [label(Self.paste), footnote]
      let settings = NSButton(title: AccessibilityPasteHint.settingsButtonTitle,
                              target: self, action: #selector(openAccessibilitySettings))
      settings.setAccessibilityLabel(AccessibilityPasteHint.settingsButtonAccessibilityLabel)
      choices.append(settings)
    }
    let buttons = NSStackView()
    choices.forEach { buttons.addView($0, in: .trailing) }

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

  @objc private func close() {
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
  /// Esc only closes it.
  override func cancelOperation(_ sender: Any?) { close() }
}
