import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

@main @MainActor
struct WorkspaceAppProbe {
  static func main() {
    Task { @MainActor in
      do {
        try await verify()
        exit(0)
      } catch {
        FileHandle.standardError.write(Data("Library workspace check failed.\n".utf8))
        exit(1)
      }
    }
    while true { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
  }

  static func verify() async throws {
    guard ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"]?.contains("orbit-probe-offscreen.dylib") == true else {
      throw CocoaError(.userCancelled)
    }
    guard ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"]?.contains("orbit-probe-mute.dylib") == true else {
      throw CocoaError(.userCancelled)
    }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let folder = try makeTemporaryStoreDirectory()
    let store = try ClipStore(directory: folder)
    let hub = OrbitWorkspace.shared
    for i in 0..<53 {
      var snapshot = RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("Synthetic \(i)"))])
      if i == 0 || i == 2 || i >= 50 {
        let data = Synthetic.image(width: 360, height: 240, format: .png, seed: UInt64(i + 2))
        snapshot = RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.png, .bytes(data))])
      }
      if case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) {
        if i < 6 { try store.pin(id) }
        hub.update { record in
          let shelf = record.current!.id
          record.add(id.rawValue, to: shelf)
          record.add(id.rawValue, to: nil)
        }
      }
    }
    precondition(hub.data.queue.count == 53)
    let signal = folder.appendingPathComponent("synthetic-status.json")
    try Data(#"{"state":"Watching","progress":100}"#.utf8).write(to: signal)
    precondition(WatchSignal.read(signal)?.state == .running)
    try Data(#"{"state":"Succeeded","progress":101}"#.utf8).write(to: signal)
    precondition(WatchSignal.read(signal) == nil)
    try Data(#"{"state":"Failed"}"#.utf8).write(to: signal)
    precondition(WatchSignal.read(signal)?.state == .failure)
    hub.update { $0.shelves.append(Shelf(id: UUID(), group: "Projects", name: "Test")) }
    let defaults = UserDefaults(suiteName: UUID().uuidString)!
    defaults.set(false, forKey: LibraryDesign.matchSystemKey)
    let light = ProcessInfo.processInfo.environment["ORBIT_LIGHT_PROBE"] == "1"
    defaults.set(light ? "B" : "A", forKey: LibraryDesign.defaultsKey)
    LibraryTheme.select(light ? .paper : .graphite, defaults: defaults, persist: false)
    let settings = AppSettings(defaults: defaults)
    let library = LibraryWindow()
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var posts = 0
    var writes: [ItemID] = []
    var allowed = true, front: [pid_t] = []
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    let app = OrbitApp(environment: environment) { id, mode, store, completion in
      writes.append(id)
      Paster.paste(id, mode: mode, store: store, decision: PasteDecision { allowed },
                   pasteboard: pasteboard, frontmostApp: { front.isEmpty ? 1 : front.removeFirst() }, postCommandV: { posts += 1 }, completion: completion)
    }
    defer { withExtendedLifetime(app) {} }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(
      screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200))
    func show(_ section: LibrarySection) {
      library.show(store: store, settings: settings, section: section, onCopy: { _, _, _ in }, onStoreMutated: {})
      library.activeWindow?.contentView?.layoutSubtreeIfNeeded()
    }
    func capture(_ name: String) async throws {
      guard let directory = ProcessInfo.processInfo.environment["ORBIT_SYNTHETIC_RENDER"] else { return }
      try await Task.sleep(for: .milliseconds(350))
      library.benchDrive("render:\(directory)/\(name).png")
    }
    func findAction(_ prefix: String, in view: NSView) -> NSButton? {
      guard !view.isHidden else { return nil }
      if let button = view as? NSButton, button.title.hasPrefix(prefix) || button.accessibilityLabel()?.hasPrefix(prefix) == true { return button }
      for child in view.subviews {
        if let button = findAction(prefix, in: child) { return button }
      }
      return nil
    }
    func click(_ prefix: String) throws {
      guard let window = library.activeWindow, window.alphaValue == 0, let view = window.contentView,
            let button = findAction(prefix, in: view) else { throw CocoaError(.fileNoSuchFile) }
      let location = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
      guard view.hitTest(location) === button else { throw CocoaError(.fileReadUnknown) }
      func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 42, clickCount: 1, pressure: 1)!
      }
      NSApp.postEvent(event(.leftMouseUp), atStart: true)
      button.mouseDown(with: event(.leftMouseDown))
    }
    show(.library)
    for size in [LibraryWindow.minimumContentSize, LibraryWindow.targetContentSize] {
      library.activeWindow?.setContentSize(size)
      try await capture("history-\(Int(size.width))")
      precondition(library.headerLayout?.plate == nil)
    }
    let now = Date()
    let watch = WatchSession(app: "Synthetic", bundle: "com.example.synthetic", agent: "Agent", started: now, resumed: now)
    // N3: taking the last five characters of HH:MM:SS made the chip restart at one hour.
    for (seconds, label) in [(3599, "59:59"), (3600, "1h00"), (3660, "1h01"), (359999, "99h59"), (360000, "100h")] {
      let chip = WorkspaceNotch.chipProgress(watch, waiting: 0, at: now.addingTimeInterval(Double(seconds)))
      precondition(chip == label && Study.width(chip, .study(11, 600, tabular: true)) <= WorkspaceNotch.chipWing,
                   "N3 elapsed time wrapped or overflowed the chip")
    }
    var build = WatchSession(app: "Synthetic build", bundle: "com.example.synthetic", agent: nil, started: now, resumed: now)
    build.percent = 64
    precondition(WorkspaceNotch.chipProgress(build, waiting: 0) == "64%" &&
                 WorkspaceNotch.chipProgress(watch, waiting: 1) == "", "N3 changed progress or attention priority")
    var review = watch
    review.state = .attention
    var ended = watch
    ended.id = UUID()
    ended.change(to: .success, at: now.addingTimeInterval(52))
    hub.update { $0.sessions = [build, review, ended] }
    let geometry = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)
    let notch = WorkspaceNotch()
    for tool in WorkspaceTool.allCases {
      show(.tool(tool))
      try await Task.sleep(for: .milliseconds(180))
      precondition(library.probeSidebarRows.contains { $0.title == tool.title && $0.selected })
      if tool == .shelves {
        for size in [LibraryWindow.minimumContentSize, LibraryWindow.targetContentSize] {
          library.activeWindow?.setContentSize(size)
          try await capture("collections-\(Int(size.width))")
        }
        try click("Inbox")
        try await Task.sleep(for: .milliseconds(250))
      }
      if tool == .queue {
        let original = hub.data.queue
        try click("Reverse")
        precondition(hub.data.queue == Array(original.reversed()))
        try click("Reverse")
        precondition(hub.data.queue == original)
        try await Task.sleep(for: .milliseconds(250))
      }
      if tool == .queue || tool == .shelves {
        guard let model = library.activeModel else { throw CocoaError(.userCancelled) }
        precondition(model.items.count == 50 && model.workspaceOffset == 50)
        model.loadMore()
        try await Task.sleep(for: .milliseconds(180))
        precondition(model.items.count == 53 && model.workspaceOffset == nil)
        let frame = library.previewCardFrame
        library.probeScrollFeed(toRow: 51)
        precondition(frame == library.previewCardFrame)
      }
      for size in [LibraryWindow.minimumContentSize, LibraryWindow.targetContentSize] {
        library.activeWindow?.setContentSize(size)
        library.activeWindow?.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(230))
        guard let controller = library.probeController else { throw CocoaError(.fileNoSuchFile) }
        let calendar = controller.probeCalendar, sessions = controller.probeSessions
        precondition(calendar.isHidden == (tool != .calendar) && sessions.isHidden == (tool != .activity && tool != .agents))
        if tool == .calendar {
          let day = Calendar.current.startOfDay(for: now)
          calendar.offscreenAgenda = ["Design review", "Planning", "Wrap up"].enumerated().map { index, title in
            let start = day.addingTimeInterval(Double(9 + 3 * index) * 3600)
            return Appointment(title: title, startDate: start, endDate: start.addingTimeInterval(1800),
                               isAllDay: false, color: [NSColor.systemBlue, .systemOrange, .systemPurple][index])
          }
          calendar.layoutSubtreeIfNeeded()
          precondition(calendar.subviews.contains { $0.accessibilityLabel()?.contains("Today, events") == true })
          precondition(calendar.subviews.allSatisfy { $0.frame.minX >= -3 && $0.frame.maxX <= calendar.bounds.maxX + 3 })
          try await Task.sleep(for: .milliseconds(150))
        }
        if let root = ProcessInfo.processInfo.environment["ORBIT_SYNTHETIC_RENDER"] {
          if let view = library.activeWindow?.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(root)/cache-\(tool)-\(Int(size.width)).png"))
          }
          library.benchDrive("render:\(root)/\(tool)-\(Int(size.width)).png")
        }
      }
      _ = notch.show(tool, in: geometry, store: store)
      notch.refresh()
      try await Task.sleep(for: .milliseconds(150))
      precondition(notch.active == tool && notch.railFrame != nil)
      notch.hide()
    }
    show(.tool(.queue))
    try await Task.sleep(for: .milliseconds(180))
    let order = hub.data.queue
    try click("Copy Next")
    try await Task.sleep(for: .milliseconds(450))
    precondition(posts == 0 && writes == [ItemID(order[0])] && hub.data.queue == Array(order.dropFirst()))
    try click("Paste next")
    try await Task.sleep(for: .milliseconds(450))
    precondition(posts == 1 && writes.last == ItemID(order[1]) && hub.data.queue == Array(order.dropFirst(2)))
    // Pasting isn't allowed, or another app came to the front: nothing is posted and nothing leaves the queue.
    for refusal in ["not allowed", "another app"] {
      allowed = refusal != "not allowed"
      front = refusal == "another app" ? [1, 2] : []
      let before = writes.count
      hub.pasteNext?()
      try await Task.sleep(for: .milliseconds(450))
      precondition(writes.count == before + 1 && posts == 1 && hub.data.queue == Array(order.dropFirst(2)), "Paste next when \(refusal) changed the queue or posted")
    }
    allowed = true
    front = []
    print("Copy Next and Paste Next passed with a private pasteboard and simulated Command-V")
    // Q2: silent timeout or a different front app must neither write nor consume the head.
    let targets = NSWorkspace.shared.runningApplications.filter { $0 != .current && !$0.isTerminated }
    precondition(targets.count >= 2)
    let remaining = hub.data.queue, attempts = writes.count
    var previousHint: NSWindow?
    for sample in [targets[1], NSRunningApplication.current] {
      await app.awaitQueueTarget(targets[0], first: remaining[0], mode: .normal, store: store, frontmost: { sample })
      let hint = NSApp.windows.first { $0.isVisible && $0.accessibilityLabel() == "Couldn’t return to the app. Queue unchanged." }
      precondition(hint != nil && hint !== previousHint, "Q2 missing return failure notice")
      precondition(hub.data.queue == remaining && writes.count == attempts && posts == 1, "Q2 delivered on failed return")
      previousHint = hint
    }
    try click("Clear")
    precondition(hub.data.queue.isEmpty)
    show(.library)
    library.close()
    var count = 0
    let drop = DropToNotchController(store: store, dragChangeCount: { count },
      dragAdvertisedTypes: { [PasteboardTypes.plainText] },
      screenForPoint: { _ in .init(geometry: geometry, hasPhysicalNotch: true) },
      isMouseButtonDown: { true }, frontmostAppBundleID: { "com.example.synthetic" }, watchdogInterval: 0)
    let shelf = hub.data.current!
    drop.shelfDestination = { (shelf, .firm) }
    var saved: UUID?
    drop.onShelfDrop = { _, target in saved = target }
    count = 1
    for (index, x) in [0,25,110,15,110,15,110,15].enumerated() {
      drop.handleDragMoved(at: NSPoint(x: x - 4500, y: 300))
      if index < 6 { precondition(drop.cardPanel == nil) }
      try await Task.sleep(for: .milliseconds(55))
    }
    precondition(drop.cardPanel?.cardView.shelfName == shelf.name)
    precondition(drop.handleDrop(snapshot: RecordingSnapshot(changeCount: 100, [(PasteboardTypes.plainText, .text("Synthetic drop"))])))
    try await Task.sleep(for: .milliseconds(200))
    precondition(saved == shelf.id)
    drop.cancel()
    print("Firm shake, drop, shelf assignment and fixed preview paging passed")

    // S3: a cancelled motion sample must not donate its draft to the next collection.
    app.configureShelfDrops(drop)
    let groups = hub.data.shelves
    precondition(groups[0].group != groups[1].group)
    hub.update { $0.selected = groups[0].id }
    count += 1
    drop.handleDragMoved(at: NSPoint(x: -4500, y: 300))
    drop.cancel()
    precondition(hub.data.shelves.count == groups.count, "S3 cancelled drag created a shelf")
    hub.update { $0.selected = groups[1].id }
    let expectedName = hub.freshShelfName(in: groups[1].group)
    let float = hub.floatShelf
    hub.floatShelf = { _, _ in }
    defer { hub.floatShelf = float }
    count += 1
    for x in [0, 25, 110, 15, 110, 15, 110, 15] {
      drop.handleDragMoved(at: NSPoint(x: CGFloat(x) - 4500, y: 300))
      try await Task.sleep(for: .milliseconds(55))
    }
    precondition(drop.cardPanel?.cardView.newShelfGroup == groups[1].group, "S3 shake reused the cancelled collection")
    precondition(drop.handleDrop(snapshot: RecordingSnapshot(changeCount: 102, [(PasteboardTypes.plainText, .text("Second group"))])))
    await drop.drainForQuit()
    precondition(hub.data.shelves.count == groups.count + 1 && hub.data.current?.group == groups[1].group &&
                 hub.data.current?.name == expectedName && hub.data.current?.ids.count == 1, "S3 saved in the wrong collection")
    drop.cancel()
    // P1: hard-coded normal mode on either route leaks rich formatting under the plain default.
    let rich = RecordingSnapshot(changeCount: 101, [
      (PasteboardTypes.plainText, .text("Synthetic rich text")),
      (PasteboardTypes.rtf, .bytes(Data(#"{\rtf1\ansi\b Synthetic rich text}"#.utf8)))
    ])
    guard case .stored(let richID) = try store.ingest(rich, context: CaptureContext(frontmostAppBundleID: nil, now: Date())) else {
      throw CocoaError(.fileWriteUnknown)
    }
    for plain in [true, false] {
      settings.values.plainTextDefault = plain
      for queue in [false, true] {
        pasteboard.clearContents()
        let before = posts
        if queue {
          hub.update { $0.queue = [richID.rawValue] }
          hub.pasteNext?()
        } else { app.workspaceNotch.paste?(richID) }
        precondition(posts == before + 1 && writes.last == richID && hub.data.queue.isEmpty, "P1 missed paste")
        precondition(pasteboard.types?.contains(.string) == true && pasteboard.types?.contains(.rtf) == !plain,
                     "P1 wrong formatting for \(queue ? "queue" : "shelf")")
      }
    }
    print("Library, sidebar selection, compact and standard window sizes, notch tooling and refresh passed")
  }
}
