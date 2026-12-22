import AcceptanceChecks
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import DriverCore

/// The driver as slice 2's harness (A002, A009–A022), against the test copy. How it
/// observes Orbit (window frames, Accessibility roles and counts, the store) can be fixed
/// here after a run; what each check expects is frozen in AcceptanceTests/.
extension Session: Slice2Harness {
  var clock: Double { ProcessInfo.processInfo.systemUptime }

  // MARK: Screens and Orbit's settings

  func screens() -> [ScreenInfo] {
    guard let primary = NSScreen.screens.first else { return [] }
    return NSScreen.screens.map { screen in
      let frame = screen.frame
      let top = CGRect(x: frame.minX, y: primary.frame.height - frame.maxY, width: frame.width, height: frame.height)
      // Orbit's own measure of the menu bar and the notch (Panels.swift, NotchGeometry).
      let menuBar = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
      var notchWidth: CGFloat = 200
      if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
        notchWidth = right.minX - left.maxX
      }
      let area = CGRect(x: top.midX - notchWidth / 2, y: top.minY, width: notchWidth, height: menuBar)
      return ScreenInfo(frame: top, hasNotch: screen.safeAreaInsets.top > 0, menuBarHeight: menuBar, hoverArea: area)
    }
  }

  private func bounds(of window: ScratchWindow) -> CGRect? {
    onScreenWindows(window.pid).first { $0.number == window.quartzID }?.bounds
  }

  func screenIndex(of target: TargetApp) -> Int? {
    guard let window = targets.windows[target], let bounds = bounds(of: window) else { return nil }
    return screens().firstIndex { $0.frame.contains(bounds.center) }
  }

  private func orbitPreference(_ key: String) -> CFPropertyList? {
    let domain = OrbitPreferences.domain as CFString
    CFPreferencesAppSynchronize(domain)
    return CFPreferencesCopyAppValue(key as CFString, domain)
  }

  func savedOpenOnHover(notchScreens: Bool) -> Bool? {
    orbitPreference(OrbitPreferences.openOnHoverKey(notchScreens: notchScreens)) as? Bool
  }

  func savedHoverDwellMs() -> Int? {
    guard let data = orbitPreference(OrbitPreferences.settingsKey) as? Data else { return nil }
    let settings = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    return OrbitPreferences.dwellMs(fromSettings: settings)
  }

  // MARK: Input

  func movePointer(to point: CGPoint) {
    Input.movePointer(to: point)
    runLoopPause(0.02)
  }

  func sweepPointer(from start: CGPoint, to end: CGPoint, seconds: Double) {
    Input.sweepPointer(from: start, to: end, seconds: seconds)
  }

  func pressHotkey() throws { try act(.noClip) { try Input.chord(options.hotkey) } }

  func sendKey(_ key: PanelKey, _ modifiers: KeyModifiers) throws {
    if PinKeyGuard.changesItems(key, modifiers) { try requireModelledRows() }
    let send = { try Input.key(key.keyCode, flags: modifiers.cgFlags.union(key.extraFlags), to: self.orbit.processIdentifier) }
    if let event = ClipGuard.event(for: key, modifiers) {
      try act(event, send: send)
    } else {
      typed = ""
      try send()
    }
    runLoopPause(0.05)
  }

  /// Letters only edit the query. A space typed into an empty query would open a preview, so it
  /// waits until the letters before it have arrived.
  func typeQuery(_ text: String) throws {
    for (index, part) in text.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
      if index > 0 {
        guard wait(1.0, until: { queryLength() == typed.count }), !typed.isEmpty else { throw DriverError("the query was not typed") }
      }
      let piece = (index > 0 ? " " : "") + part
      try act(.noClip) { try Input.typeQuery(piece, to: orbit.processIdentifier) }
      typed += piece
    }
  }

  func typeThroughSystem(_ text: String, expecting target: TargetApp) throws {
    guard let window = targets.windows[target], targets.isFront(window) else {
      throw DriverError("the scratch window was not frontmost, so the driver did not type")
    }
    try act(.noClip) { try Input.typeThroughSession(text) }
  }

  func searchQuery(for item: SyntheticItem) -> String {
    TokenFactory.searchKey(runTag: tokens.runTag, label: item.label)
  }

  // MARK: Observations

  private func orbitWindows() -> [WindowInfo] {
    onScreenWindows(orbit.processIdentifier).map { WindowInfo(number: Int($0.number), layer: $0.layer, bounds: $0.bounds) }
  }

  /// The history panels, or a Workspace section that opened instead of them: with "Open on hover"
  /// off, or on a fast pass, nothing may open (A009, A012). A section that takes the place of
  /// history panels already open is not "still open", so those panels read as closed.
  func panels() -> PanelsObservation {
    let frames = panelFrames()
    if frames != nil {
      historyWasOpen = true
    } else {
      let section = OrbitWindows.sectionOpen(in: orbitWindows(), statusLayer: statusLayer)
      if !section { historyWasOpen = false }
      return PanelsObservation(state: section && !historyWasOpen ? .openUnknownMode : .closed)
    }
    return OrbitWindows.panels(frames, searchField: frames.flatMap {
      OrbitAX.searchField(orbit.processIdentifier, panel: $0.text)?.kind
    })
  }
  func queryLength() -> Int? {
    panelFrames().flatMap { OrbitAX.searchField(orbit.processIdentifier, panel: $0.text)?.characters }
  }
  func previewOpen() -> Bool {
    OrbitWindows.previewOpen(in: orbitWindows(), panels: panelFrames(), statusLayer: statusLayer)
  }

  func inputSize(_ target: TargetApp) throws -> Int {
    guard let window = targets.windows[target] else { throw DriverError("\(target.rawValue) was not prepared") }
    return try targets.inputSize(window)
  }

  func isFrontmost(_ target: TargetApp) -> Bool { targets.windows[target].map(targets.isFront) ?? false }
  var activationCount: Int { totalActivations }
  var orbitPasteCount: Int { totalOrbitPasteKeyDowns }
  var pasteboardChangeCount: Int { board.changeCount }

  var orbitProcessUnchanged: Bool {
    orbit.processIdentifier == initialOrbitPID && !orbit.isTerminated
      && NSRunningApplication.runningApplications(withBundleIdentifier: OrbitPreferences.domain)
      .contains { $0.processIdentifier == orbit.processIdentifier }
  }

  // MARK: Orbit's store

  func unpinnedIDs(_ panel: Panel) throws -> [String] { try store.unpinnedIDs(panel: panel.rawValue) }
  func pinnedIDs(_ panel: Panel) throws -> [String] { try store.pinnedIDs(panel: panel.rawValue) }
  func itemExists(_ id: String) throws -> Bool { try store.item(id) != nil }

  // MARK: Selection and menus

  func copySelectedItem() throws -> String? {
    guard panelFrames() != nil else { throw DriverError("panels were not open") }
    try requireModelledRows()
    let before = board.changeCount
    try act(.returnKey(nil)) { try Input.key(kVK_Return, flags: .maskCommand, to: orbit.processIdentifier) }
    guard wait(1.5, until: { board.changeCount != before }) else {
      try? closePanels()
      return nil
    }
    let id = currentMarkerID()
    _ = wait(1.0, until: { panelFrames() == nil })
    try? closePanels()
    return id
  }

  func selectedTextRow() -> Int? {
    panelFrames().flatMap { OrbitAX.selectedTextRow(orbit.processIdentifier, panel: $0.text) }
  }

  func contextMenu(on spot: Trigger.Spot, choose: MenuEntry?) throws -> [MenuEntry] {
    try requireModelledRows()  // before the right-click: no menu is opened over the pin limit
    guard let frames = panelFrames() else { throw DriverError("panels were not open") }
    let target = try point(for: spot, in: frames)
    let pointer = Input.pointer
    defer { Input.movePointer(to: pointer) }
    let pid = orbit.processIdentifier
    // Pin and Delete change Orbit's data: only on a text row, and like every click only once the
    // row under the pointer is confirmed to be the driver's item.
    if choose == .pin || choose == .delete || choose == .unpin {
      guard case .newestRow = spot else {
        throw DriverError("could not confirm the clicked row is the driver's item")
      }
    }
    try confirm(target)
    try act(.click(target.place)) { try Input.rightClick(at: target.point) }
    var opened: AXUIElement?
    guard wait(1.5, until: { opened = OrbitMenus.openMenu(pid); return opened != nil }), let menu = opened else {
      throw DriverError("no context menu appeared")
    }
    runLoopPause(0.1)
    let found = OrbitMenus.entries(menu)
    var pressed = true
    if let choose, let item = found.first(where: { $0.entry == choose }) {
      do {
        try act(.menuEntry(target.place), looks: 1) { pressed = OrbitMenus.press(item.element) }
      } catch {
        OrbitMenus.cancel(menu)
        throw error
      }
    } else {
      OrbitMenus.cancel(menu)
      if choose != nil { pressed = false }
    }
    _ = wait(1.0, until: { OrbitMenus.openMenu(pid) == nil })
    guard pressed else { throw DriverError("the menu entry could not be chosen") }
    return found.map(\.entry)
  }

  // MARK: Full screen and Spaces

  /// The scratch window's Accessibility element, matched by its on-screen frame.
  private func axWindow(_ window: ScratchWindow) -> AXUIElement? {
    guard let bounds = bounds(of: window) else { return nil }
    let app = AXUIElementCreateApplication(window.pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    let windows: [AXUIElement] = axAttribute(app, kAXWindowsAttribute) ?? []
    return windows.first { element in
      guard let position: AXValue = axAttribute(element, kAXPositionAttribute),
            let size: AXValue = axAttribute(element, kAXSizeAttribute) else { return false }
      var origin = CGPoint.zero
      var extent = CGSize.zero
      guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else { return false }
      return abs(origin.x - bounds.minX) <= 2 && abs(origin.y - bounds.minY) <= 2
        && abs(extent.width - bounds.width) <= 2 && abs(extent.height - bounds.height) <= 2
    }
  }

  func setFullScreen(_ on: Bool, _ target: TargetApp) throws -> Bool {
    guard let window = targets.windows[target] else { throw DriverError("\(target.rawValue) was not prepared") }
    guard let element = axWindow(window) else { return false }
    let attribute = "AXFullScreen" as CFString
    if (axAttribute(element, "AXFullScreen") as Bool?) == on { return true }
    var settable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(element, attribute, &settable) == .success, settable.boolValue,
          AXUIElementSetAttributeValue(element, attribute, (on ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef)
            == .success else { return false }
    let reached = wait(4.0, until: { (axAttribute(element, "AXFullScreen") as Bool?) == on })
    runLoopPause(1.2)  // the Space transition
    return reached
  }

  /// ⌃→ / ⌃← (Mission Control's "Move to a Space" shortcuts). The Space changed when the
  /// TextEdit scratch window left the screen (forward) or came back (back).
  func switchDesktopSpace(forward: Bool) throws -> Bool {
    guard let window = targets.windows[.textEdit] else { throw DriverError("TextEdit was not prepared") }
    let shown = { onScreenWindows(window.pid).contains { $0.number == window.quartzID } }
    guard shown() == forward else {
      throw DriverError(forward ? "the scratch window was not on screen" : "the scratch window was already on screen")
    }
    let source = CGEventSource(stateID: .hidSystemState)
    let code = CGKeyCode(forward ? kVK_RightArrow : kVK_LeftArrow)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
      throw DriverError("could not build a keystroke")
    }
    try Input.permit()
    for event in [down, up] {
      event.flags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
      event.post(tap: .cghidEventTap)
    }
    let changed = wait(2.5, until: { shown() != forward })
    runLoopPause(0.8)  // the Space transition
    return changed
  }

  // MARK: Accessibility denied (A020)

  var accessibilityDeniedRun: Bool { options.accessibilityDenied }

  /// The system's own Accessibility prompt (it offers to open System Settings).
  private func accessibilityPromptShown() -> Bool {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]] ?? []
    return windows.contains { ($0[kCGWindowOwnerName as String] as? String) == "universalAccessAuthWarn" }
  }

  func returnWithoutAccessibility(_ item: SyntheticItem, into target: TargetApp) throws -> DeniedObservation {
    let window = try targets.windows[target] ?? targets.window(target)
    guard targets.isFront(window) else { throw DriverError("target was not frontmost before the trial") }
    guard try store.quickSlots().first?.id == item.id else { throw DriverError("the item is not the newest copy") }
    let sizeBefore = try targets.inputSize(window)
    let pastesBefore = totalOrbitPasteKeyDowns
    _ = try showPanels()
    defer { try? closePanels() }
    let before = Set(orbitWindows().map(\.number))
    let changeBefore = board.changeCount
    var front = true
    var hint = false
    var explanation = accessibilityPromptShown()
    try requireModelledRows()
    try act(.returnKey(item.id)) { try Input.key(kVK_Return, to: orbit.processIdentifier) }
    _ = wait(2.0) {
      front = front && targets.isFront(window)
      // The hint carries the explanation and its Settings button. The rail has buttons too, so
      // only a button inside the new hint counts. It fades after 1.5 s: look while it is up.
      for window in OrbitWindows.hints(in: orbitWindows(), since: before, statusLayer: statusLayer) {
        hint = true
        explanation = explanation || OrbitAX.hasButton(orbit.processIdentifier, inWindowAt: window.bounds)
      }
      return hint && explanation && board.changeCount != changeBefore
    }
    explanation = explanation || accessibilityPromptShown()
    _ = wait(0.35) {
      front = front && targets.isFront(window)
      return false
    }
    let sizeAfter = try? targets.inputSize(window)
    return DeniedObservation(
      markerMatches: board.changeCount != changeBefore && currentMarkerID() == item.id,
      targetDelta: sizeAfter.map { $0 - sizeBefore }, orbitPasteKeyDowns: totalOrbitPasteKeyDowns - pastesBefore,
      hintShown: hint, explanationShown: explanation, targetStayedFrontmost: front)
  }

  /// Prints one instruction and waits up to 3 minutes for the owner to press Return in the
  /// driver's terminal. The bytes read are discarded.
  func waitForOwnerToGrantAccessibility() -> Bool {
    print("A020: turn Orbit Test Copy back on in System Settings → Privacy & Security → Accessibility, "
          + "then press Return here (3 minutes).")
    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    let deadline = Date().addingTimeInterval(180)
    while Date() < deadline && !stopRequested {
      let ready = poll(&input, 1, 100)
      if ready < 0 && errno != EINTR { return false }
      if ready > 0 {
        var byte: UInt8 = 0
        guard read(STDIN_FILENO, &byte, 1) == 1 else { return false }
        if byte == 10 || byte == 13 {
          _ = try? targets.window(.textEdit)  // bring the scratch window back to the front
          return true
        }
      }
      runLoopPause(0.01)
    }
    return false
  }
}
