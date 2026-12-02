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
  private let searchSignposter = OSSignposter(subsystem: "com.sunnybagal.orbit", category: "performance")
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
  private var panelGeometry: NotchGeometry?
  private var searchPill: SearchPillPanel?
  private var search: SearchInteraction?
  private var searchInterval: OSSignpostIntervalState?
  private var preview: PreviewPopover?
  private var store: ClipStore?
  private var capture: CaptureService?
  private var textList: TextListController?
  private var imageGrid: ImageGridController?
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
    textList = list

    let pill = SearchPillPanel()
    pill.onAction = { [weak self] action in self?.handleSearchAction(action) }
    pill.onQuery = { [weak self] query in self?.editSearch(query) }
    pill.onLostKey = { [weak self] in
      if self?.panelMode == .keyboard { self?.close() }
    }
    pill.onMagnifier = { [weak self] in
      if self?.panelMode == .hover { self?.enterKeyboardMode() }
    }
    searchPill = pill

    let search = SearchInteraction(store: store)
    search.onUpdate = { [weak self] update in self?.showSearch(update) }
    self.search = search
    preview = PreviewPopover(store: store)
    for panel in [left, right] {
      guard let content = panel.contentView else { continue }
      let tracker = HoverTrackingView(frame: content.bounds)
      tracker.autoresizingMask = [.width, .height]
      tracker.onBoundary = { [weak self] point, _ in
        if self?.panelMode == .hover { self?.hover.pointerCrossedBoundary(at: point) }
      }
      content.addSubview(tracker)
    }
    // TODO (issue 27): wire the Pin/Unpin and Preview actions in the row and tile menus.
    rebuildHoverWindows()

    let capture = CaptureService(store: store)
    capture.onChange = { [weak self] in
      guard let self, isOpen else { return }
      // Keep the set of search choices stable while new clipboard captures arrive.
      if self.search?.query.isEmpty == false { return }
      textList?.reloadAfterCapture(keepSelection: chosePanel && activePanel == .text)
      imageGrid?.reloadAfterCapture(keepSelection: chosePanel && activePanel == .images)
      selectNewestPanelIfNeeded()
    }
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

  /// The first hotkey in hover mode promotes the visible panels and keeps their selection.
  private func hotkeyPressed() {
    if panelMode == .hover {
      enterKeyboardMode()
    } else if isOpen {
      chosePanel = true
      if activePanel == .images { imageGrid?.moveSelection(by: 1) }
      else { textList?.moveSelection(by: 1) }
    } else if let screen = screenUnderPointer {
      open(.keyboard, in: NotchGeometry(screen: screen))
    }
  }

  private func open(_ mode: PanelMode, in geometry: NotchGeometry, hoverInterval: OSSignpostIntervalState? = nil) {
    capture?.captureNow()  // a copy made just before the hotkey is captured now, not at the next poll
    panelMode = mode
    panelGeometry = geometry
    leftPanel?.setFrame(geometry.leftPanelRect, display: false)
    rightPanel?.setFrame(geometry.rightPanelRect, display: false)
    chosePanel = false
    textList?.reload()
    imageGrid?.reload()
    selectNewestPanelIfNeeded()
    leftPanel?.orderFrontRegardless()
    rightPanel?.orderFrontRegardless()
    if mode == .keyboard { enterKeyboardMode() }
    else { searchPill?.show(in: geometry, keyboard: false) }
    if let hoverInterval { signposter.endInterval("HoverPanelsVisible", hoverInterval) }
    imageGrid?.panelDidAppear()
  }

  private func enterKeyboardMode() {
    stopHoverTracking()
    panelMode = .keyboard
    selectPanel(activePanel)
    if let panelGeometry { searchPill?.show(in: panelGeometry, keyboard: true) }
  }

  private func selectNewestPanelIfNeeded() {
    guard !chosePanel, textList?.userHasMoved != true, let store else { return }
    let image = imageGrid?.selectedItemID.flatMap { try? store.summary($0) }
    let text = textList?.selectedItemID.flatMap { try? store.summary($0) }
    if let image {
      let imageIsNewest = text.map { (image.lastCopiedAt, image.id.rawValue) > ($0.lastCopiedAt, $0.id.rawValue) } ?? true
      selectPanel(imageIsNewest ? .images : .text)
    } else {
      selectPanel(.text)
    }
  }

  private func selectPanel(_ panel: Panel) {
    activePanel = panel
    let keyboard = panelMode == .keyboard
    imageGrid?.setSelectionActive(keyboard && panel == .images)
    textList?.table.selectionHighlightStyle = keyboard && panel == .text ? .regular : .none
    updateSearchPaging()
  }

  private func navigate(_ key: Int) {
    switch key {
    case kVK_LeftArrow, kVK_RightArrow:
      chosePanel = true
      selectPanel(key == kVK_LeftArrow ? .images : .text)
    case kVK_UpArrow, kVK_DownArrow:
      chosePanel = true
      let offset = key == kVK_UpArrow ? -1 : 1
      if activePanel == .images { imageGrid?.moveSelection(by: offset) }
      else { textList?.moveSelection(by: offset) }
    default: break
    }
  }

  private var selectedItemID: ItemID? {
    activePanel == .images ? imageGrid?.selectedItemID : textList?.selectedItemID
  }

  private func handleSearchAction(_ action: SearchPillPanel.Action) {
    switch action {
    case .escape:
      if search?.clearQuery() == true {
        preview?.close()
        searchPill?.clearField()
      } else if preview?.isOpen == true { preview?.close() }
      else { close() }
    case .preview:
      guard let id = selectedItemID, let anchor = searchPill?.contentView,
            search?.isLoading != true else { return }
      preview?.toggle(id, anchoredTo: anchor)
    case .navigate(let key):
      preview?.close()
      navigate(key)
    case .page(let forward):
      preview?.close()
      search?.turnPage(activePanel, forward: forward)
    case .paste(let flags): returnPressed(flags)
    }
  }

  private func editSearch(_ query: String) {
    guard let search, query != search.query, isOpen else { return }
    returnWaitTimer?.invalidate()
    capture?.gate.cancelWaiting()
    preview?.close()
    searchInterval = query.isEmpty ? nil :
      searchSignposter.beginInterval("SearchResultsVisible", id: searchSignposter.makeSignpostID())
    search.setQuery(query)
  }

  private func showSearch(_ update: SearchInteraction.Update) {
    guard isOpen, let search else { return }
    switch update {
    case .query where search.query.isEmpty:
      chosePanel = false
      textList?.reload()
      imageGrid?.reload()
      selectNewestPanelIfNeeded()
    case .query:
      textList?.showSearch(search.page(in: .text), loading: search.isLoading)
      imageGrid?.showSearch(search.page(in: .images), loading: search.isLoading)
      if let panel = search.preferredPanel { selectPanel(panel) }
      if !search.isLoading, let searchInterval {
        textList?.table.layoutSubtreeIfNeeded()
        imageGrid?.collectionView.layoutSubtreeIfNeeded()
        searchSignposter.endInterval("SearchResultsVisible", searchInterval)
        self.searchInterval = nil
      }
    case .page(let panel) where !search.isLoading:
      if panel == .images { imageGrid?.showSearch(search.page(in: panel)) }
      else { textList?.showSearch(search.page(in: panel)) }
    case .page: break
    }
    updateSearchPaging()
  }

  private func updateSearchPaging() {
    guard let search else { return }
    searchPill?.updatePaging(previous: search.canTurnPage(activePanel, forward: false),
                             next: search.canTurnPage(activePanel, forward: true))
  }

  private func close() {
    panelMode = nil
    stopHoverTracking()
    returnWaitTimer?.invalidate()
    capture?.gate.cancelWaiting()  // Esc or closing never pastes later
    preview?.close()
    searchPill?.dismiss()
    textList?.releaseWindow()
    imageGrid?.panelDidClose()
    leftPanel?.orderOut(nil)
    rightPanel?.orderOut(nil)
    searchInterval = nil
    search?.clearQuery()
  }

  /// Return: paste the selection, which is the newest item unless the user chose a row.
  /// While a capture is in flight the newest item isn't known yet, so Return waits for it,
  /// without blocking. If it hasn't landed after `returnWaitLimit`, or it failed, nothing is
  /// pasted: Orbit beeps and the panel stays open (Return again, or Esc).
  private func returnPressed(_ flags: NSEvent.ModifierFlags) {
    switch search?.returnAction(selected: selectedItemID) ?? .history {
    case .paste(let id): activate(id, flags: flags); return
    case .ignore: return
    case .history: break
    }
    guard let capture, let list = textList else { return }
    returnWaitTimer?.invalidate()
    let decision = capture.gate.returnPressed(userHasMoved: chosePanel || list.userHasMoved) { [weak self] in
      guard let self else { return }
      returnWaitTimer?.invalidate()
      if let id = selectedItemID { activate(id, flags: flags) }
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
    if search?.returnAction(selected: id) == .ignore { return }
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
