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
    Task { @MainActor in
      do {
        try await verify()
        exit(0)
      } catch {
        trace("Navigation check failed: " + String(describing: error))
        exit(1)
      }
    }
    // NSButton tracking starts a nested AppKit event loop. Keep driving the
    // outer loop after it returns, including the post-click dismissal interval.
    while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
  }

  static func trace(_ stage: String) {
    FileHandle.standardError.write(Data((stage + "\n").utf8))
  }

  static func verify() async throws {
    let env = ProcessInfo.processInfo.environment
    let libs = env["DYLD_INSERT_LIBRARIES"] ?? ""
    guard libs.contains("orbit-probe-offscreen.dylib"), libs.contains("orbit-probe-mute.dylib") else {
      throw Failure(reason: "Both guards required")
    }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("workspace-navigation"))
    let input = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Fixture"))])
    _ = try store.ingest(input, context: CaptureContext(frontmostAppBundleID: "com.example.fixture", now: Date()))
    let app = OrbitApp { _, _, _, _ in preconditionFailure("Unexpected paste") }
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
    trace("Entering active notch")
    try enter()
    try await Task.sleep(for: .milliseconds(520))
    try visible("Fixture build")
    trace("Activity visible")
    for n in 1...4 {
      point.x = geometry.notchRect.maxX - CGFloat(n)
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
      case "Agents": try visible("No agents watched")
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
      if let root = env["ORBIT_SYNTHETIC_RENDER"] {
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
    print("Workspace navigation mouse, hover, progress, widget order and calendar checks passed")
  }
}
