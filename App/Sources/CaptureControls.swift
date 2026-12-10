import AppKit
import ClipCore

/// AppKit status-menu wiring and visible paused indicator (status item symbol + static notch mark)
/// backed by `CapturePauseController` (SPEC stories 9–10, A024, issue 122).
///
/// Zero idle CPU: no animation and no polling timers — only `CapturePauseController`'s own
/// single-shot end timer for timed pauses.
@MainActor
final class CaptureControls: NSObject {
  let controller: CapturePauseController

  private weak var statusItem: NSStatusItem?
  private var pauseMenuItem: NSMenuItem?
  private var durationItems: [PauseDuration: NSMenuItem] = [:]
  private var resumeMenuItem: NSMenuItem?
  private var pauseStatusMenuItem: NSMenuItem?
  private var ignoreNextMenuItem: NSMenuItem?
  private var indicatorWindows: [NSPanel] = []
  /// While Orbit's panels are open they cover the notch indicator's spot, so the search bar
  /// shows the paused state instead and the notch mark stays hidden.
  private var panelsOpen = false
  /// Called with the new paused state whenever it changes.
  var onPausedChange: ((Bool) -> Void)?
  nonisolated(unsafe) private var notificationObservers: [(NotificationCenter, NSObjectProtocol)] = []

  init(controller: CapturePauseController, statusItem: NSStatusItem?) {
    self.controller = controller
    self.statusItem = statusItem
    super.init()

    controller.onStateChange = { [weak self] _ in
      MainActor.assumeIsolated { self?.syncIndicators() }
    }
    let defaultCenter = NotificationCenter.default
    let screenToken = defaultCenter.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.rebuildNotchIndicators() }
    }
    let workspaceCenter = NSWorkspace.shared.notificationCenter
    let wakeToken = workspaceCenter.addObserver(
      forName: NSWorkspace.didWakeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.controller.syncClock() }
    }
    notificationObservers = [(defaultCenter, screenToken), (workspaceCenter, wakeToken)]
    syncIndicators()
  }

  deinit {
    for (center, token) in notificationObservers {
      center.removeObserver(token)
    }
  }

  /// Inserts Pause Capture (submenu), Resume Capture (visible while paused), and Ignore Next Copy
  /// into `menu` immediately before `anchorItem`.
  func insertMenuItems(into menu: NSMenu, before anchorItem: NSMenuItem) {
    var index = menu.index(of: anchorItem)
    guard index >= 0 else { return }

    menu.insertItem(.separator(), at: index)
    index += 1

    let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    statusLine.isEnabled = false
    statusLine.isHidden = true
    menu.insertItem(statusLine, at: index)
    pauseStatusMenuItem = statusLine
    index += 1

    let resumeItem = NSMenuItem(title: "Resume Capture", action: #selector(resumeCapture), keyEquivalent: "")
    resumeItem.target = self
    resumeItem.isHidden = true
    menu.insertItem(resumeItem, at: index)
    resumeMenuItem = resumeItem
    index += 1

    let pauseItem = NSMenuItem(title: "Pause Capture", action: nil, keyEquivalent: "")
    let submenu = NSMenu(title: "Pause Capture")
    for duration in PauseDuration.allCases {
      let option = NSMenuItem(title: duration.menuTitle, action: #selector(choosePauseDuration(_:)), keyEquivalent: "")
      option.target = self
      option.representedObject = duration.rawValue
      submenu.addItem(option)
      durationItems[duration] = option
    }
    pauseItem.submenu = submenu
    menu.insertItem(pauseItem, at: index)
    pauseMenuItem = pauseItem
    index += 1

    let ignoreNextItem = NSMenuItem(title: "Ignore Next Copy", action: #selector(toggleIgnoreNext), keyEquivalent: "")
    ignoreNextItem.target = self
    menu.insertItem(ignoreNextItem, at: index)
    ignoreNextMenuItem = ignoreNextItem

    updateMenu()
  }

  /// Refreshes menu item states and visibility right before the status bar menu opens.
  func updateMenu() {
    controller.syncClock()
    let paused = controller.isPaused
    resumeMenuItem?.isHidden = !paused

    if let remaining = controller.formattedTimeRemaining() {
      pauseStatusMenuItem?.title = "Paused (\(remaining))"
      pauseStatusMenuItem?.isHidden = false
    } else if paused {
      pauseStatusMenuItem?.title = "Paused (Until Resumed)"
      pauseStatusMenuItem?.isHidden = false
    } else {
      pauseStatusMenuItem?.isHidden = true
    }

    for (duration, item) in durationItems {
      switch (controller.state, duration) {
      case (.pausedIndefinitely, .untilResumed):
        item.state = .on
      default:
        item.state = .off
      }
    }

    ignoreNextMenuItem?.state = controller.isIgnoringNextCopy ? .on : .off
  }

  @objc private func choosePauseDuration(_ sender: NSMenuItem) {
    guard let raw = sender.representedObject as? String,
          let duration = PauseDuration(rawValue: raw) else { return }
    controller.pause(duration)
  }

  @objc private func resumeCapture() {
    controller.resume()
  }

  @objc private func toggleIgnoreNext() {
    controller.toggleIgnoreNextCopy()
  }

  /// Hides the notch mark while the panels are open and restores it when they close.
  func setPanelsOpen(_ open: Bool) {
    guard panelsOpen != open else { return }
    panelsOpen = open
    rebuildNotchIndicators()
  }

  private func syncIndicators() {
    let paused = controller.isPaused
    onPausedChange?(paused)
    if let button = statusItem?.button {
      let description = paused ? "Orbit (Paused)" : "Orbit"
      button.image = paused
        ? NSImage(systemSymbolName: "pause.circle", accessibilityDescription: description)
        : BrandIcons.menuBar(accessibilityDescription: description)
          ?? NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: description)
      button.toolTip = paused ? "Orbit — Capture Paused" : "Orbit"
    }
    rebuildNotchIndicators()
  }

  /// After a Space change: an indicator the window server pinned to another Space is rebuilt
  /// (a fresh `.canJoinAllSpaces` window joins every Space again).
  func repairSpaces() {
    guard indicatorWindows.contains(where: { $0.isVisible && !$0.isOnActiveSpace }) else { return }
    rebuildNotchIndicators()
  }

  private func rebuildNotchIndicators() {
    indicatorWindows.forEach { $0.orderOut(nil) }
    indicatorWindows.removeAll()
    guard controller.isPaused, !panelsOpen else { return }

    indicatorWindows = NSScreen.screens.map { screen in
      let panel = Self.makeNotchIndicator(for: screen)
      panel.orderFrontRegardless()
      return panel
    }
  }

  private static func makeNotchIndicator(for screen: NSScreen) -> NSPanel {
    let geometry = NotchGeometry(screen: screen)
    let size = NSSize(width: 68, height: 18)
    // Placed immediately below the notch edge so the hardware camera housing never obscures it.
    let frame = NSRect(
      x: round(geometry.notchRect.midX - size.width / 2),
      y: round(geometry.notchRect.minY - size.height - 2),
      width: size.width,
      height: size.height
    )
    let panel = PausedIndicatorPanel(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true
    )
    panel.isOpaque = false
    panel.hasShadow = false
    panel.backgroundColor = .clear
    panel.ignoresMouseEvents = true
    panel.level = .statusBar
    panel.collectionBehavior = OrbitPanel.persistentSpaces
    panel.hidesOnDeactivate = false
    panel.isMovable = false

    let pill = NSView(frame: NSRect(origin: .zero, size: size))
    pill.wantsLayer = true
    pill.layer?.backgroundColor = NSColor(srgbRed: 238 / 255, green: 173 / 255, blue: 42 / 255, alpha: 0.96).cgColor
    pill.layer?.cornerRadius = size.height / 2
    pill.layer?.cornerCurve = .continuous

    let icon = NSImageView()
    icon.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
    icon.contentTintColor = .black
    icon.translatesAutoresizingMaskIntoConstraints = false

    let label = NSTextField(labelWithString: "Paused")
    label.font = .systemFont(ofSize: 10, weight: .semibold)
    label.textColor = .black
    label.translatesAutoresizingMaskIntoConstraints = false

    pill.addSubview(icon)
    pill.addSubview(label)
    NSLayoutConstraint.activate([
      icon.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
      icon.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
      label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 3),
      label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
      label.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
    ])

    pill.setAccessibilityElement(true)
    pill.setAccessibilityLabel("Orbit capture paused")
    panel.contentView = pill
    return panel
  }
}

private final class PausedIndicatorPanel: NSPanel {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
