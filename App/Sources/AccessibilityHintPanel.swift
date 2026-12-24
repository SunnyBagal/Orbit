import AppKit
import ClipCore

/// Non-activating hint shown briefly under the notch (or top centre on non-notch screens)
/// when a paste falls back to copy-only because Accessibility permission is missing
/// (SPEC story 43b, `SPEC.md:254`, `SPEC.md:418`, A020, issue 154), or when a clip's files
/// aren't there any more.
///
/// Zero idle cost: allocates no window, views, or timers until `show(...)` is called, and
/// releases the panel and timer completely once faded out or dismissed.
@MainActor
final class AccessibilityHintController {
  private var panel: NonActivatingHintPanel?
  private(set) var hideTimer: Timer?
  private var generation: UInt64 = 0
  private let defaults: UserDefaults
  private let openSettings: (URL) -> Void

  /// How often the paste hint was shown, up to `longHints`.
  static let countKey = "OrbitPasteHintsShown"
  /// The first few times the paste hint is news, with a button to press.
  static let longHints = 3
  static let longDuration: TimeInterval = 5

  init(defaults: UserDefaults = .standard, openSettings: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
    self.defaults = defaults
    self.openSettings = openSettings
  }

  func show(message: String = AccessibilityPasteHint.message, in geometry: NotchGeometry) {
    let isPasteHint = message == AccessibilityPasteHint.message
    let spoken = isPasteHint ? AccessibilityPasteHint.messageAccessibilityLabel : message
    present(title: message, accessibilityLabel: spoken, footer: settingsFooter(),
            duration: isPasteHint ? pasteHintDuration() : AccessibilityPasteHint.displayDuration, in: geometry)
  }

  private func pasteHintDuration() -> TimeInterval {
    let shown = defaults.integer(forKey: Self.countKey)
    guard shown < Self.longHints else { return AccessibilityPasteHint.displayDuration }
    defaults.set(shown + 1, forKey: Self.countKey)
    return Self.longDuration
  }

  /// A message with its explanation under it, and nothing to click.
  func show(_ notice: PasteNotice, in geometry: NotchGeometry) {
    present(title: notice.title, accessibilityLabel: "\(notice.title) \(notice.detail)",
            footer: secondaryLabel(notice.detail), duration: Self.noticeDuration, in: geometry)
  }

  /// Two short lines to read, with no warning that they are coming.
  private static let noticeDuration: TimeInterval = 2.5

  private func present(title: String, accessibilityLabel: String, footer: NSView, duration: TimeInterval,
                       in geometry: NotchGeometry) {
    dismiss()
    generation &+= 1
    let current = generation

    let titleLabel = NSTextField(labelWithString: title)
    titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
    titleLabel.textColor = .white
    titleLabel.alignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setAccessibilityLabel(accessibilityLabel)
    titleLabel.translatesAutoresizingMaskIntoConstraints = false
    var size = AccessibilityPasteHint.panelSize
    size.width = max(size.width, ceil(max(titleLabel.fittingSize.width, footer.fittingSize.width)) + 32)

    let frame = AccessibilityPasteHint.frame(underNotch: geometry.notchRect, within: geometry.screenFrame, size: size)
    let panel = makePanel(frame: frame, titleLabel: titleLabel, accessibilityLabel: accessibilityLabel, footer: footer)
    self.panel = panel
    panel.orderFrontRegardless()
    // The panel never becomes key, so VoiceOver would not read it unprompted.
    NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
      .announcement: accessibilityLabel,
      .priority: NSAccessibilityPriorityLevel.high.rawValue,
    ])

    let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.beginFadeOut(generation: current)
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    hideTimer = timer
  }

  func dismiss() {
    generation &+= 1
    hideTimer?.invalidate()
    hideTimer = nil
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
  }

  private func beginFadeOut(generation target: UInt64) {
    hideTimer?.invalidate()
    hideTimer = nil
    guard generation == target, let panel else { return }
    if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      dismiss()
      return
    }
    NSAnimationContext.runAnimationGroup({ context in
      context.duration = AccessibilityPasteHint.fadeOutDuration
      panel.animator().alphaValue = 0
    }, completionHandler: { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == target else { return }
        self.dismiss()
      }
    })
  }

  private func makePanel(frame: NSRect, titleLabel: NSTextField, accessibilityLabel: String, footer: NSView) -> NonActivatingHintPanel {
    let panel = NonActivatingHintPanel(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true
    )
    panel.isOpaque = false
    panel.hasShadow = true
    panel.backgroundColor = .clear
    panel.level = .statusBar
    panel.collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle,
    ]
    panel.hidesOnDeactivate = false
    panel.isMovable = false
    panel.setAccessibilityLabel(accessibilityLabel)

    let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
    container.wantsLayer = true
    container.layer?.backgroundColor = NSColor(srgbRed: 24 / 255, green: 26 / 255, blue: 31 / 255, alpha: 0.96).cgColor
    container.layer?.cornerRadius = 14
    container.layer?.cornerCurve = .continuous
    container.layer?.borderWidth = 1
    container.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

    let stack = NSStackView(views: [titleLabel, footer])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 4
    stack.translatesAutoresizingMaskIntoConstraints = false

    container.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 12),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
    ])

    panel.contentView = container
    return panel
  }

  private func secondaryLabel(_ text: String) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: 11, weight: .regular)
    label.textColor = NSColor.white.withAlphaComponent(0.82)
    label.translatesAutoresizingMaskIntoConstraints = false
    return label
  }

  private func settingsFooter() -> NSView {
    let explanationLabel = secondaryLabel(AccessibilityPasteHint.explanation)
    let settingsButton = FirstClickHintButton(
      title: AccessibilityPasteHint.settingsButtonTitle,
      target: self,
      action: #selector(openAccessibilitySettings)
    )
    settingsButton.isBordered = false
    settingsButton.font = .systemFont(ofSize: 11, weight: .semibold)
    settingsButton.contentTintColor = NSColor(srgbRed: 124 / 255, green: 192 / 255, blue: 255 / 255, alpha: 1)
    settingsButton.attributedTitle = NSAttributedString(
      string: AccessibilityPasteHint.settingsButtonTitle,
      attributes: [
        .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 124 / 255, green: 192 / 255, blue: 255 / 255, alpha: 1),
        .underlineStyle: NSUnderlineStyle.single.rawValue,
      ]
    )
    settingsButton.setAccessibilityLabel(AccessibilityPasteHint.settingsButtonAccessibilityLabel)
    settingsButton.translatesAutoresizingMaskIntoConstraints = false

    let footer = NSStackView(views: [explanationLabel, settingsButton])
    footer.orientation = .horizontal
    footer.alignment = .firstBaseline
    footer.spacing = 4
    footer.translatesAutoresizingMaskIntoConstraints = false
    return footer
  }

  @objc private func openAccessibilitySettings() {
    openSettings(AccessibilityPasteHint.accessibilitySettingsURL)
    dismiss()
  }
}

private final class NonActivatingHintPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}

private final class FirstClickHintButton: NSButton {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
