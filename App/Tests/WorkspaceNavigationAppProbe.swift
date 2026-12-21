import AppKit
import ClipCore
import ClipCoreTestSupport

/// Guarded, window-local NSEvents only. No global event posts or system pasteboard.
@main @MainActor
enum WorkspaceNavigationAppProbe {
  struct Failure: Error { let reason: String }

  static func descendants(_ view: NSView) -> [NSView] {
    guard !view.isHidden, view.alphaValue > 0 else { return [] }
    return [view] + view.subviews.flatMap { descendants($0) }
  }

  static func main() {
    alarm(60)
    defer { alarm(0) }
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
      } catch {
        trace("Navigation check failed: " + String(describing: error))
        exit(1)
      }
      finished = true
    }
    // Button tracking can stop the loop an async main runs on, which exits zero early.
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
  }

  static func trace(_ stage: String) {
    FileHandle.standardError.write(Data((stage + "\n").utf8))
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("workspace-navigation"))
    let input = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Fixture"))])
    _ = try store.ingest(input, context: CaptureContext(frontmostAppBundleID: "com.example.fixture", now: Date()))
    var bench = false, environment = LaunchEnvironment()
    environment.isBenchLaunch = { bench }
    let app = OrbitApp(environment: environment) { _, _, _, _ in preconditionFailure("Unexpected paste") }
    let geometry = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900),
                                 menuBarHeight: 32, notchWidth: 200)
    var point = NSPoint(x: geometry.notchRect.midX, y: 884)
    app.pointerLocation = { point }
    app.configureHistoryPanels(store: store, geometry: geometry)
    let trigger = app.makeHoverWindow(in: geometry)
    trigger.orderFrontRegardless()
    defer { trigger.orderOut(nil) }
    let notch = app.workspaceNotch
    let hub = OrbitWorkspace.shared
    let suite = "OrbitNavigation." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    hub.connect(defaults: defaults)
    for i in 2...4 {
      let data = Synthetic.image(width: 360, height: 240, format: .png, seed: UInt64(i))
      let image = RecordingSnapshot(changeCount: i, [(PasteboardTypes.png, .bytes(data))])
      if case .stored(let id) = try store.ingest(image, context: CaptureContext(frontmostAppBundleID: "com.example.fixture", now: Date())) {
        hub.update { record in
          let shelf = record.current!.id
          record.add(id.rawValue, to: shelf)
        }
      }
    }
    let now = Date()
    hub.update(activity: true) { record in
      record.sessions = [WatchSession(app: "Fixture build", bundle: "com.example.fixture", agent: nil, started: now, resumed: now)]
    }
    func enter() throws {
      guard let event = NSEvent.enterExitEvent(with: .mouseEntered, location: trigger.convertPoint(fromScreen: point),
              modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: trigger.windowNumber,
              context: nil, eventNumber: 1, trackingNumber: 0, userData: nil) else { throw Failure(reason: "Enter") }
      trigger.contentView?.mouseEntered(with: event)
    }
    func click(_ label: String, in window: NSWindow?) throws {
      guard let window, window.isVisible, window.alphaValue == 0, let base = window.contentView,
            let button = descendants(base).compactMap({ $0 as? NSButton }).first(where: {
              $0.identifier?.rawValue == label || $0.accessibilityLabel() == label || $0.title == label
            }), button.isEnabled else { throw Failure(reason: "Missing control " + label) }
      let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
      guard base.hitTest(center) === button else {
        let hit = base.hitTest(center).map { String(describing: type(of: $0)) } ?? "nothing"
        throw Failure(reason: "Obstructed \(label): hit \(hit) at \(center), window \(window.frame.size), content \(base.frame)")
      }
      point = window.convertPoint(toScreen: center)
      func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: center, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
          eventNumber: 2, clickCount: 1, pressure: 1)!
      }
      NSApp.postEvent(event(.leftMouseUp), atStart: true)
      button.mouseDown(with: event(.leftMouseDown))
      trace("Dispatched " + label + " to " + notch.destination.name)
    }
    func visible(_ token: String) throws {
      guard let window = notch.surface, window.isVisible, let base = window.contentView,
        descendants(base).contains(where: { view in
          let value = (view as? NSTextField)?.stringValue ?? (view as? NSButton)?.title ?? ""
          return (value.contains(token) || view.accessibilityLabel()?.contains(token) == true) && !view.visibleRect.isEmpty
        }) else { throw Failure(reason: "Content missing after transition " + token) }
    }
    /// What is open: a page, the history (which has the rail and no page), or nothing.
    func shown() -> WorkspaceNotch.Destination? {
      notch.surface != nil ? notch.destination : notch.rail != nil ? .clipboard : nil
    }
    /// Rests the pointer on the closed notch, checks what opens, and that this isn't remembered as
    /// a choice. Then collapses it again.
    func hovers(_ wanted: WorkspaceNotch.Destination, _ reason: String, x: CGFloat? = nil,
                collapse: Bool = true) async throws {
      guard shown() == nil else { throw Failure(reason: "Open before hovering: " + reason) }
      let last = hub.lastSection
      point = NSPoint(x: x ?? geometry.notchRect.midX, y: 884)
      try enter()
      try await Task.sleep(for: .milliseconds(520))
      let found = shown()
      guard found == wanted else { throw Failure(reason: "\(reason): hover opened \(found?.name ?? "nothing")") }
      guard hub.lastSection == last else { throw Failure(reason: "\(reason): hover changed the last section") }
      trace("Hover opened \(wanted.name): \(reason)")
      if collapse { try await collapses() }
    }
    func collapses() async throws {
      try click("Collapse", in: notch.rail)
      try await Task.sleep(for: .milliseconds(470))
      guard shown() == nil else { throw Failure(reason: "Collapse") }
    }
    // Nothing chosen yet: Workspace, at the right edge too, whatever runs or asks.
    try await hovers(.home, "a timer runs, right edge", x: geometry.notchRect.maxX - 4)
    let review = WatchSession(app: "Fixture", bundle: "com.example.fixture", agent: "Review", started: now, resumed: now)
    hub.update(activity: true) { $0.sessions.insert(review, at: 0) }
    try await hovers(.home, "an agent runs")
    hub.change(review.id, to: .attention)
    try await hovers(.home, "an agent asks", collapse: false)
    hub.update(activity: true) { $0.sessions.removeAll { $0.id == review.id } }
    try click("Watch", in: notch.rail)
    try await Task.sleep(for: .milliseconds(470))
    try visible("Fixture build")
    trace("Activity visible")
    for n in 1...4 {
      point = NSPoint(x: geometry.notchRect.maxX - CGFloat(n), y: 884)
      hub.update(activity: true) { $0.sessions[0].percent = n * 10 }
      try enter()
      try await Task.sleep(for: .milliseconds(230))
      try visible("Fixture build")
      try visible("\(n * 10)%")
    }
    for page in ["Workspace", "Calendar", "Agents", "Shelf", "Watch", "Clipboard", "Workspace", "Calendar"] {
      guard let rail = notch.railFrame else { throw Failure(reason: "Missing rail before " + page) }
      point = NSPoint(x: rail.midX, y: rail.maxY + 5)
      notch.onBoundary?(point)
      try await Task.sleep(for: .milliseconds(410))
      point.y = rail.midY
      notch.onBoundary?(point)
      trace("Click " + page)
      try click(page, in: notch.rail)
      try await Task.sleep(for: .milliseconds(470))
      switch page {
      case "Workspace":
        try visible("Calendar")
        try visible("Clipboard")
        let resting = notch.surface?.frame.height
        try click("Edit workspace", in: notch.rail)
        guard notch.surface?.frame.height != resting, notch.railFrame?.maxY == notch.surface.map({ $0.frame.minY - 10 }) else { throw Failure(reason: "Editing did not grow the shape with its rail") }
        try click("Move Calendar right", in: notch.surface)
        try click("Done", in: notch.rail)
        try await Task.sleep(for: .milliseconds(300))
        try visible("3 items")
      case "Calendar":
        try visible("Calendar isn’t connected")
        let before = notch.selectedDate
        try click("Next month", in: notch.surface)
        let after = Calendar.current.date(byAdding: .month, value: 1, to: before)!
        try visible(after.formatted(.dateTime.month(.wide).year()))
        try click("Today", in: notch.surface)
      case "Shelf": try visible("Inbox")
      case "Agents": try visible("No agents running")
      case "Watch":
        try visible("Fixture build")
        try click("Pause", in: notch.surface)
        try visible("Paused")
        try click("Resume", in: notch.surface)
        try visible("Monitoring")
      default:
        guard NSApp.windows.filter({ $0.isVisible }).contains(where: {
          guard let content = $0.contentView else { return false }
          return descendants(content).contains { ($0 as? HistoryTableView)?.numberOfRows == 1 }
        }) else { throw Failure(reason: "Clipboard rows missing") }

        // Q3: panel Add to Queue used to bypass Undo and leave the prior edit active.
        guard let table = NSApp.windows.filter({ $0.isVisible }).compactMap({ $0.contentView })
          .flatMap({ descendants($0) }).compactMap({ $0 as? HistoryTableView }).first(where: { $0.numberOfRows == 1 }),
          let cell = table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? HistoryCell,
          let id = cell.itemID, let prior = hub.data.current?.ids.first else { throw Failure(reason: "Q3 missing panel row") }
        hub.editQueue { $0 = [prior] }
        guard let menu = table.onContextMenu?(id), let add = menu.item(withTitle: "Add to Queue"),
              let action = add.action, NSApp.sendAction(action, to: add.target, from: add),
              hub.data.queue == [prior, id.rawValue] else { throw Failure(reason: "Q3 panel enqueue") }
        hub.undoQueueEdit()
        guard hub.data.queue == [prior], !hub.canUndoQueue else { throw Failure(reason: "Q3 Undo skipped panel enqueue") }
        hub.update { $0.queue = [] }

        // N4: Clipboard has no tool page to refresh. Its existing rail must follow both transitions.
        guard let clipboardRail = notch.railFrame, let railView = notch.rail?.contentView,
              let agents = railView.subviews.first(where: { $0.identifier?.rawValue == "Agents" }) else {
          throw Failure(reason: "N4 missing Agents button")
        }
        let agent = WatchSession(app: "Fixture", bundle: "com.example.fixture", agent: "Review", started: now, resumed: now)
        hub.update(activity: true) { $0.sessions.append(agent) }
        for waiting in [true, false] {
          hub.change(agent.id, to: waiting ? .attention : .running)
          let dots = descendants(agents).filter { $0 is StudyDot }
          guard agents.superview === railView, notch.railFrame == clipboardRail, notch.destination == .clipboard,
                dots.count == (waiting ? 1 : 0),
                (agents.accessibilityValue() as? String) == (waiting ? "needs attention" : "") else {
            throw Failure(reason: "N4 stale attention dot or spoken state on Clipboard")
          }
        }
        hub.update(activity: true) { $0.sessions.removeAll { $0.id == agent.id } }
      }
      if let root = ProcessInfo.processInfo.environment["ORBIT_SYNTHETIC_RENDER"] {
        for (part, panel) in [("rail", notch.rail), ("content", notch.surface)] {
          guard let view = panel?.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
          view.cacheDisplay(in: view.bounds, to: bitmap)
          try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(root)/\(page)-\(part).png"))
        }
      }
    }
    try click("Watch", in: notch.rail)
    try await Task.sleep(for: .milliseconds(470))
    try click("Stop", in: notch.surface)
    try visible("Stopped")
    try click("Collapse", in: notch.rail)
    guard notch.rail == nil && notch.surface == nil else { throw Failure(reason: "Collapse") }
    try await Task.sleep(for: .milliseconds(470))

    // The section last opened from the rail, each time.
    try await hovers(.tool(.activity), "after a rail click")
    try await hovers(.tool(.activity), "after a hover")
    // The shortcut opens the history whatever came last, and counts as opening Clipboard.
    app.hotkeyPressed()
    try await Task.sleep(for: .milliseconds(300))
    guard shown() == .clipboard else { throw Failure(reason: "The shortcut didn't open the history") }
    try await collapses()
    try await hovers(.clipboard, "after the shortcut")
    // As after a relaunch: a saved section, then one this Orbit doesn't know.
    defaults.set("shelf", forKey: "OrbitNotchSection")
    hub.connect(defaults: defaults)
    try await hovers(.tool(.shelves), "after a relaunch")
    // The bench scripts measure Clipboard, whatever was opened last.
    bench = true
    try await hovers(.clipboard, "in a bench launch")
    bench = false
    defaults.set("later-section", forKey: "OrbitNotchSection")
    hub.connect(defaults: defaults)
    try await hovers(.home, "after an unknown section")
    print("Workspace navigation mouse, hover, last section, progress, widget order and calendar checks passed")
  }
}
