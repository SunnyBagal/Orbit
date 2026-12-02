import AppKit
import Carbon.HIToolbox
import ClipCore
import os

@main
@MainActor
final class OrbitApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
  static func main() {
    let app = NSApplication.shared
    let delegate = OrbitApp()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
  }

  private let log = Logger(subsystem: "com.sunnybagal.orbit", category: "app")
  private let signposter = OSSignposter(subsystem: "com.sunnybagal.orbit", category: "performance")
  private enum PanelMode { case hover, keyboard }
  private var panelMode: PanelMode?
  private var statusItem: NSStatusItem?
  private var hoverMenuItem: NSMenuItem?
  private let hoverPreferences = HoverPreferences()
  private lazy var hover = HoverInteraction { [weak self] in self?.close() }
  private var hoverWindows: [OrbitPanel] = []
  private var expandedHoverWindow: (window: OrbitPanel, notch: NSRect)?
  private var leftPanel: OrbitPanel?
  private var rightPanel: OrbitPanel?
  private var store: ClipStore?
  private var capture: CaptureService?
  private var textList: TextListController?
  private var imageGrid: ImageGridController?
  private var pinsSnapshot: PinsPanelSnapshot?
  private var pinsTask: Task<Void, Never>?
  private var pinsCacheValid = false
  private var historyApplied = false
  private var activePanel: Panel = .text
  private var chosePanel = false
  private var hotkey: Hotkey?
  /// Limit for a Return that waits on a capture (user story 28).
  private var returnWaitTimer: Timer?
  private static let returnWaitLimit: TimeInterval = 2.0

  private var isOpen: Bool { rightPanel?.isVisible ?? false }

  func applicationDidFinishLaunching(_ notification: Notification) {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: "Orbit")
    let menu = NSMenu()
    let hoverItem = menu.addItem(withTitle: "Open on Hover", action: #selector(toggleHover), keyEquivalent: "")
    hoverItem.target = self
    hoverMenuItem = hoverItem
    menu.delegate = self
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

    guard let screen = screenUnderPointer else { return }
    let geometry = NotchGeometry(screen: screen)
    let left = OrbitPanel.make(
      frame: geometry.leftPanelRect,
      color: NSColor(srgbRed: 238 / 255, green: 91 / 255, blue: 83 / 255, alpha: 1),
      grain: 9
    )
    let right = OrbitPanel.make(
      frame: geometry.rightPanelRect,
      color: NSColor(srgbRed: 98 / 255, green: 164 / 255, blue: 245 / 255, alpha: 1),
      grain: 13
    )
    leftPanel = left
    rightPanel = right

    let grid = ImageGridController(store: store)
    grid.scrollView.frame = left.contentView!.bounds
    grid.scrollView.autoresizingMask = [.width, .height]
    left.contentView?.addSubview(grid.scrollView)
    grid.collectionView.onActivate = { [weak self] id, flags in self?.activate(id, flags: flags) }
    imageGrid = grid

    let list = TextListController(store: store)
    list.scrollView.frame = right.contentView!.bounds.insetBy(dx: 8, dy: 12)
    list.scrollView.autoresizingMask = [.width, .height]
    right.contentView?.addSubview(list.scrollView)
    list.onActivate = { [weak self] id, flags in self?.activate(id, flags: flags) }
    list.onReturn = { [weak self] flags in self?.returnPressed(flags) }
    list.table.onCancel = { [weak self] in self?.close() }
    list.table.onNavigate = { [weak self] key in self?.navigate(key) ?? false }
    list.table.onPins = { [weak self] action in self?.handlePins(action) }
    textList = list
    right.onResignKey = { [weak self] in
      if self?.panelMode == .keyboard { self?.close() }
    }
    for panel in [left, right] {
      guard let content = panel.contentView else { continue }
      let tracker = HoverTrackingView(frame: content.bounds)
      tracker.autoresizingMask = [.width, .height]
      tracker.onBoundary = { [weak self] point, _ in
        if self?.panelMode == .hover { self?.hover.pointerCrossedBoundary(at: point) }
      }
      content.addSubview(tracker)
    }
    // TODO (issues 26 and 27): wire the hover search magnifier and the Pin/Unpin and
    // Preview actions in the row and tile context menus when their app features land.
    rebuildHoverWindows()

    let capture = CaptureService(store: store)
    capture.onChange = { [weak self] in
      guard let self else { return }
      if isOpen { refreshPins() }
      else {
        pinsCacheValid = false
        pinsTask?.cancel()
      }
    }
    // The capture a Return was waiting for failed: paste nothing, beep, keep the panel open.
    capture.onWaitingReturnDropped = { [weak self] in
      self?.returnWaitTimer?.invalidate()
      NSSound.beep()
    }
    capture.start()
    self.capture = capture
    refreshPins()

    hotkey = Hotkey { [weak self] in self?.hotkeyPressed() }
    if !AXIsProcessTrusted() { Paster.requestAccessibilityIfNeeded() }

    // Bench hook for scripts/mem-gate.sh, only with `-OrbitBenchHooks YES`.
    if UserDefaults.standard.bool(forKey: "OrbitBenchHooks") {
      DistributedNotificationCenter.default().addObserver(
        self, selector: #selector(benchToggle), name: Notification.Name("com.sunnybagal.orbit.bench.toggle"), object: nil)
    }
  }

  /// The first hotkey in hover mode promotes the visible panels and keeps their selection.
  private func hotkeyPressed() {
    if panelMode == .hover {
      enterKeyboardMode()
    } else if isOpen {
      chosePanel = true
      if activePanel == .images { imageGrid?.moveSelection(by: 1) }
      else { textList?.moveSelectionDown() }
    } else if let screen = screenUnderPointer {
      open(.keyboard, in: NotchGeometry(screen: screen))
    }
  }

  private func open(_ mode: PanelMode, in geometry: NotchGeometry, hoverInterval: OSSignpostIntervalState? = nil) {
    capture?.captureNow()  // a copy made just before the hotkey is captured now, not at the next poll
    panelMode = mode
    leftPanel?.setFrame(geometry.leftPanelRect, display: false)
    rightPanel?.setFrame(geometry.rightPanelRect, display: false)
    chosePanel = false
    historyApplied = false
    if pinsCacheValid, let pinsSnapshot { applyPins(pinsSnapshot) }
    else { refreshPins() }
    leftPanel?.orderFrontRegardless()
    if mode == .keyboard { enterKeyboardMode() }
    else { rightPanel?.orderFrontRegardless() }
    if let hoverInterval { signposter.endInterval("HoverPanelsVisible", hoverInterval) }
    imageGrid?.panelDidAppear(waitingForHistory: !historyApplied)
  }

  private func enterKeyboardMode() {
    stopHoverTracking()
    panelMode = .keyboard
    selectPanel(activePanel)
    rightPanel?.acceptsKeyboard = true
    rightPanel?.makeKeyAndOrderFront(nil)
    if let table = textList?.table { rightPanel?.makeFirstResponder(table) }
  }

  private func selectNewestPanelIfNeeded() {
    guard !chosePanel, textList?.userHasMoved != true else { return }
    selectPanel(pinsSnapshot?.initialPanel ?? .text)
  }

  private func refreshPins() {
    guard let store else { return }
    pinsCacheValid = false
    pinsTask?.cancel()
    let previous = pinsSnapshot
    pinsTask = Task.detached(priority: .userInitiated) { [weak self] in
      var snapshot: PinsPanelSnapshot?
      for _ in 0..<2 where !Task.isCancelled {
        if let loaded = try? PinsPanelSnapshot(store: store, previous: previous) {
          snapshot = loaded
          break
        }
      }
      guard !Task.isCancelled, let snapshot else { return }
      await MainActor.run {
        guard let self, !Task.isCancelled else { return }
        self.pinsSnapshot = snapshot
        self.pinsCacheValid = true
        if self.isOpen { self.applyPins(snapshot) }
      }
    }
  }

  private func applyPins(_ snapshot: PinsPanelSnapshot) {
    if historyApplied {
      textList?.reloadAfterCapture(keepSelection: chosePanel && activePanel == .text,
                                   pins: snapshot.text, slots: snapshot.slots)
      imageGrid?.reloadAfterCapture(keepSelection: chosePanel && activePanel == .images,
                                    pins: snapshot.images, slots: snapshot.slots)
    } else {
      textList?.reload(pins: snapshot.text, slots: snapshot.slots)
      imageGrid?.reload(pins: snapshot.images, slots: snapshot.slots)
      historyApplied = true
    }
    selectNewestPanelIfNeeded()
  }

  private var selectedItemID: ItemID? {
    activePanel == .images ? imageGrid?.selectedItemID : textList?.selectedItemID
  }

  private func handlePins(_ action: PinShortcuts.Action) {
    guard let store else { return }
    if case .slot(let number) = action {
      if let id = pinsSnapshot?.slots.item(at: number), (try? store.summary(id).isPinned) == false {
        activate(id, flags: [])
      }
      return
    }
    guard let id = selectedItemID else { return }
    do {
      switch action {
      case .toggle:
        if try store.summary(id).isPinned { try store.unpin(id) }
        else { try store.pin(id) }
      case .move(let offset): try store.movePin(id, by: offset)
      case .delete: try store.delete(id)
      case .slot: return
      }
      chosePanel = true
      refreshPins()
    } catch {
      NSSound.beep()
    }
  }

  private func selectPanel(_ panel: Panel) {
    activePanel = panel
    let keyboard = panelMode == .keyboard
    imageGrid?.setSelectionActive(keyboard && panel == .images)
    textList?.table.selectionHighlightStyle = keyboard && panel == .text ? .regular : .none
  }

  private func navigate(_ key: Int) -> Bool {
    switch key {
    case kVK_LeftArrow, kVK_RightArrow:
      chosePanel = true
      selectPanel(key == kVK_LeftArrow ? .images : .text)
    case kVK_UpArrow where activePanel == .images, kVK_DownArrow where activePanel == .images:
      chosePanel = true
      imageGrid?.moveSelection(by: key == kVK_UpArrow ? -1 : 1)
    default:
      return false
    }
    return true
  }

  private func close() {
    panelMode = nil
    historyApplied = false
    stopHoverTracking()
    returnWaitTimer?.invalidate()
    capture?.gate.cancelWaiting()  // Esc or closing never pastes later
    textList?.releaseWindow()
    imageGrid?.panelDidClose()
    leftPanel?.orderOut(nil)
    rightPanel?.orderOut(nil)
    rightPanel?.acceptsKeyboard = false
  }

  /// Return: paste the selection, which is the newest item unless the user chose a row.
  /// While a capture is in flight the newest item isn't known yet, so Return waits for it,
  /// without blocking. If it hasn't landed after `returnWaitLimit`, or it failed, nothing is
  /// pasted: Orbit beeps and the panel stays open (Return again, or Esc).
  private func returnPressed(_ flags: NSEvent.ModifierFlags) {
    guard let capture, let list = textList else { return }
    returnWaitTimer?.invalidate()
    let decision = capture.gate.returnPressed(userHasMoved: chosePanel || list.userHasMoved) { [weak self] in
      guard let self else { return }
      returnWaitTimer?.invalidate()
      let id = chosePanel || list.userHasMoved ? selectedItemID : (try? store?.initialSelection()?.id)
      if let id { activate(id, flags: flags) }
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
      stopHoverTracking()
      leftPanel?.orderFrontRegardless()
      rightPanel?.orderFrontRegardless()
    }
  }

  private var screenUnderPointer: NSScreen? {
    let point = NSEvent.mouseLocation
    return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    guard let screen = screenUnderPointer else { return }
    hoverMenuItem?.state = hoverPreferences.isEnabled(hasNotch: screen.safeAreaInsets.top > 0) ? .on : .off
  }

  @objc private func toggleHover() {
    guard leftPanel != nil, let screen = screenUnderPointer else { return }
    let hasNotch = screen.safeAreaInsets.top > 0
    hoverPreferences.setEnabled(!hoverPreferences.isEnabled(hasNotch: hasNotch), hasNotch: hasNotch)
    if panelMode == .hover { close() }
    rebuildHoverWindows()
  }

  func applicationDidChangeScreenParameters(_ notification: Notification) {
    guard leftPanel != nil else { return }
    if isOpen { close() }
    rebuildHoverWindows()
  }

  private func rebuildHoverWindows() {
    stopHoverTracking()
    hoverWindows.forEach { $0.orderOut(nil) }
    hoverWindows = NSScreen.screens.compactMap { screen in
      guard hoverPreferences.isEnabled(hasNotch: screen.safeAreaInsets.top > 0) else { return nil }
      let geometry = NotchGeometry(screen: screen)
      let window = OrbitPanel.trackingWindow(frame: geometry.notchRect)
      (window.contentView as? HoverTrackingView)?.onBoundary = { [weak self, weak window] point, entered in
        guard let self else { return }
        hover.pointerCrossedBoundary(at: point)
        guard entered, !isOpen, geometry.notchRect.contains(point) else { return }
        hover.enterNotch(geometry.notchRect) { [weak self, weak window] in
          guard let self, let window, !isOpen else { return }
          openOnHover(in: geometry, trackingWindow: window)
        }
      }
      window.orderFrontRegardless()
      return window
    }
  }

  private func openOnHover(in geometry: NotchGeometry, trackingWindow: OrbitPanel) {
    let interval = signposter.beginInterval("HoverPanelsVisible", id: signposter.makeSignpostID())
    hover.beginHover(in: geometry)
    expandedHoverWindow = (trackingWindow, geometry.notchRect)
    // While the panels are visible, the same tracking area also spans their gap.
    trackingWindow.setFrame(geometry.notchRect.union(geometry.gapRect), display: false)
    open(.hover, in: geometry, hoverInterval: interval)
  }

  private func stopHoverTracking() {
    hover.stop()
    if let expandedHoverWindow {
      expandedHoverWindow.window.setFrame(expandedHoverWindow.notch, display: false)
      self.expandedHoverWindow = nil
    }
  }
}
