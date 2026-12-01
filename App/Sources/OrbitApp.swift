import AppKit
import ClipCore
import os

// Walking skeleton (PR: feature/walking-skeleton):
// plain-text capture → ClipCore storage → paged text list → hotkey ⌃⌘V opens the
// panels in keyboard mode → Return/click pastes into the previous app, which stays
// frontmost (no activation, no focus-return delay).
// Not yet: hover mode, images, search, pins, settings, adaptive poll (later slices).

@main
@MainActor
final class OrbitApp: NSObject, NSApplicationDelegate {
  static func main() {
    let app = NSApplication.shared
    let delegate = OrbitApp()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
  }

  private let log = Logger(subsystem: "com.sunnybagal.orbit", category: "app")
  private var statusItem: NSStatusItem?
  private var hoverWindow: NSPanel?
  private var leftPanel: OrbitPanel?
  private var rightPanel: OrbitPanel?
  private var store: ClipStore?
  private var capture: CaptureService?
  private var textList: TextListController?
  private var hotkey: Hotkey?
  /// Limit for a Return that waits on a capture (user story 28).
  private var returnWaitTimer: Timer?
  private static let returnWaitLimit: TimeInterval = 2.0

  private var isOpen: Bool { rightPanel?.isVisible ?? false }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: "Orbit")
    let menu = NSMenu()
    menu.addItem(withTitle: "Quit Orbit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.menu = menu
    statusItem = item

    do {
      let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Orbit", isDirectory: true)
      store = try ClipStore(directory: directory)
    } catch {
      log.fault("cannot open store: \(String(describing: type(of: error)), privacy: .public)")
      return
    }
    guard let store else { return }

    guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
    let geometry = NotchGeometry(screen: screen)
    hoverWindow = makeHoverWindow(frame: geometry.notchRect)
    leftPanel = OrbitPanel.make(frame: geometry.leftPanelRect, color: NSColor(srgbRed: 0.85, green: 0.20, blue: 0.18, alpha: 1))
    let right = OrbitPanel.make(frame: geometry.rightPanelRect, color: NSColor(srgbRed: 0.35, green: 0.62, blue: 0.95, alpha: 1))
    rightPanel = right

    let list = TextListController(store: store)
    list.scrollView.frame = right.contentView!.bounds.insetBy(dx: 8, dy: 12)
    list.scrollView.autoresizingMask = [.width, .height]
    right.contentView?.addSubview(list.scrollView)
    list.onActivate = { [weak self] id, flags in self?.activate(id, flags: flags) }
    list.onReturn = { [weak self] flags in self?.returnPressed(flags) }
    list.table.onCancel = { [weak self] in self?.close() }
    textList = list
    right.onResignKey = { [weak self] in self?.close() }  // click outside closes

    let capture = CaptureService(store: store)
    capture.onChange = { [weak self] in if self?.isOpen == true { self?.textList?.reloadAfterCapture() } }
    // The capture a Return was waiting for failed: paste nothing, beep, keep the panel open.
    capture.onWaitingReturnDropped = { [weak self] in
      self?.returnWaitTimer?.invalidate()
      NSSound.beep()
    }
    capture.start()
    self.capture = capture

    hotkey = Hotkey { [weak self] in self?.hotkeyPressed() }
    if !AXIsProcessTrusted() { Paster.requestAccessibilityIfNeeded() }

    // Bench hook for scripts/mem-gate.sh, only with `-OrbitBenchHooks YES`.
    if UserDefaults.standard.bool(forKey: "OrbitBenchHooks") {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(benchToggle), name: Notification.Name("com.sunnybagal.orbit.bench.toggle"), object: nil)
    }
  }

  /// Hotkey: open in keyboard mode, or move the selection down if already open (review fix 1).
  private func hotkeyPressed() {
    if isOpen { textList?.moveSelectionDown(); return }
    open()
  }

  private func open() {
    capture?.captureNow()  // a copy made just before the hotkey is captured now, not at the next poll
    textList?.reload()
    leftPanel?.orderFrontRegardless()
    rightPanel?.makeKeyAndOrderFront(nil)  // key without activating Orbit (non-activating panel)
    if let table = textList?.table { rightPanel?.makeFirstResponder(table) }
  }

  private func close() {
    returnWaitTimer?.invalidate()
    capture?.gate.cancelWaiting()  // Esc or closing never pastes later
    textList?.releaseWindow()
    leftPanel?.orderOut(nil)
    rightPanel?.orderOut(nil)
  }

  /// Return: paste the selection, which is the newest item unless the user chose a row.
  /// While a capture is in flight the newest item isn't known yet, so Return waits for it,
  /// without blocking. If it hasn't landed after `returnWaitLimit`, or it failed, nothing is
  /// pasted: Orbit beeps and the panel stays open (Return again, or Esc).
  private func returnPressed(_ flags: NSEvent.ModifierFlags) {
    guard let capture, let list = textList else { return }
    returnWaitTimer?.invalidate()
    let decision = capture.gate.returnPressed(userHasMoved: list.userHasMoved) { [weak self] in
      self?.returnWaitTimer?.invalidate()
      guard let id = self?.textList?.selectedItemID else { return }
      self?.activate(id, flags: flags)
    }
    guard decision == .waiting else { return }
    let timer = Timer(timeInterval: Self.returnWaitLimit, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        if self?.capture?.gate.cancelWaiting() == true { NSSound.beep() }
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    returnWaitTimer = timer
  }

  /// Return / click: ⇧ = plain text, ⌘ = copy only, otherwise paste (Q1).
  private func activate(_ id: ItemID, flags: NSEvent.ModifierFlags) {
    guard let store else { return }
    let mode: WriteMode = flags.contains(.command) ? .copyOnly : flags.contains(.shift) ? .plainText : .normal
    close()
    let result = Paster.paste(id, mode: mode, store: store)
    if case .copiedOnlyNoAccessibility = result {
      NSSound.beep()  // placeholder for the "Copied. Press ⌘V to paste" hint (A020)
    }
  }

  @objc private func benchToggle() {
    if isOpen { close() } else {
      leftPanel?.orderFrontRegardless()
      rightPanel?.orderFrontRegardless()
    }
  }

  private func makeHoverWindow(frame: NSRect) -> NSPanel {
    let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.level = .statusBar
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    window.contentView = TrackingView(frame: NSRect(origin: .zero, size: frame.size))
    window.orderFrontRegardless()
    return window
  }
}

/// Holds the hover tracking area (NSTrackingArea, not a global monitor). Hover mode
/// is a later slice; for now enter/exit do nothing.
final class TrackingView: NSView {
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
  }
}
