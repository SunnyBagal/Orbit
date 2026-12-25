import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// The paste queue where it is made and managed: clip rows, the notch's queue page, the closed notch,
/// the menu-bar item and the Library. Synthetic clips, off screen. Pictures go to the temporary folder.
@main @MainActor
struct PasteQueueNotchAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
        print("Paste queue pages: \(checks) checks passed")
      } catch {
        FileHandle.standardError.write(Data("Paste queue pages check failed: \(error)\n".utf8))
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static var checks = 0
  static func require(_ ok: Bool, _ message: String) throws {
    checks += 1
    if !ok { throw Failure(description: message) }
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func all(_ v: NSView) -> [NSView] { v.isHidden ? [] : [v] + v.subviews.flatMap(all) }
  static func button(_ label: String, in v: NSView?) -> NSButton? {
    v.map(all)?.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label || $0.title == label }
  }
  static func press(_ label: String, in v: NSView?) throws {
    guard let b = button(label, in: v), b.isEnabled else { throw Failure(description: "No \(label) button") }
    _ = b.sendAction(b.action, to: b.target)
  }

  static let pictures = FileManager.default.temporaryDirectory.appendingPathComponent("T310-pictures")
  static func picture(_ name: String, _ view: NSView?) throws {
    guard let view else { throw Failure(description: "Nothing to picture: \(name)") }
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: pictures.appendingPathComponent(name + ".png"))
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    let store = try ClipStore(directory: makeTemporaryStoreDirectory())
    let hub = OrbitWorkspace.shared
    var ids: [String] = []
    for (i, s) in ["Meeting notes for Thursday", "https://example.com/design", "let total = items.count", "Order 1042, two boxes"].enumerated() {
      if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text(s))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id.rawValue) }
    }
    let png = Synthetic.image(width: 360, height: 240, format: .png, seed: 7)
    if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 9, [(PasteboardTypes.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id.rawValue) }
    try require(ids.count == 5, "Setup: \(ids.count) clips")
    var environment = PasteQueueMode.Environment()
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    environment.pasteboard = board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.startTap = { _ in true }
    let mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    hub.pasteMode = mode

    try rows(store, hub, ids)
    try tiles(store, hub, ids[4])
    try await notchPage(store, hub, mode, ids)
    try closedNotch(hub, mode, ids)
    try menu()
    try await library(store, hub, mode, ids)
    print("Pictures: \(pictures.lastPathComponent)")
  }

  // MARK: Adding from the notch's lists

  static func rows(_ store: ClipStore, _ hub: OrbitWorkspace, _ ids: [String]) throws {
    let list = TextListController(store: store)
    let window = NSWindow(contentRect: NSRect(x: -9000, y: -9000, width: 420, height: 320), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let backing = NotchDrawing { rect in NSColor.black.setFill(); rect.fill() }
    backing.frame = window.contentView!.bounds
    window.contentView!.addSubview(backing)
    window.appearance = NSAppearance(named: .darkAqua)
    list.scrollView.frame = window.contentView!.bounds
    window.contentView!.addSubview(list.scrollView)
    list.reload()
    window.contentView!.layoutSubtreeIfNeeded()
    func cells() -> [HistoryCell] { all(list.table).compactMap { $0 as? HistoryCell } }
    func offers() -> Int { cells().filter { button("Add to queue", in: $0) != nil }.count }
    try require(cells().count >= 4 && offers() == 1, "Only the selected row offers the queue: \(offers()) of \(cells().count)")
    try press("Add to queue", in: list.table)
    list.showQueue()
    try require(hub.data.queue.count == 1 && button("Remove from queue", in: list.table) != nil, "The row's button didn't queue its clip")
    try require(cells().first { button("Remove from queue", in: $0) != nil }?.itemID?.rawValue == hub.data.queue[0], "Another row's clip was queued")
    list.table.selectRowIndexes(IndexSet(integer: list.table.selectedRow + 1), byExtendingSelection: false)
    try require(offers() == 1 && button("Remove from queue", in: list.table) != nil, "A queued row lost its mark")
    try picture("panel-rows", window.contentView)
    try press("Remove from queue", in: list.table)
    list.showQueue()
    try require(hub.data.queue.isEmpty && button("Remove from queue", in: list.table) == nil, "The row's button didn't take the clip out")
    // The button sits on a reused row, so VoiceOver must not hold it: ⌘E is its way.
    list.showQueue()
    try require(all(list.table).compactMap { $0 as? StudyButton }.allSatisfy { !$0.isAccessibilityElement() }, "VoiceOver can hold a reused row's button")
    try require(PinShortcuts.action(14, "e", .command) == .queue, "⌘E doesn't queue")
    window.contentView = nil
  }

  static func tiles(_ store: ClipStore, _ hub: OrbitWorkspace, _ id: String) throws {
    let tile = ImageGridItem()
    tile.view.frame = NSRect(x: 0, y: 0, width: 160, height: 110)
    tile.show(id: ItemID(id), title: "Image")
    tile.isSelected = true
    try press("Add to queue", in: tile.view)
    try require(hub.data.queue == [id], "The tile's button didn't queue its picture")
    tile.isSelected = false
    tile.showQueue()
    try require(button("Remove from queue", in: tile.view) != nil, "A queued picture lost its mark")
    try press("Remove from queue", in: tile.view)
    tile.showQueue()
    try require(hub.data.queue.isEmpty && button("Add to queue", in: tile.view) == nil, "An idle picture shows the button")
  }

  // MARK: The queue page

  static let geometry = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)

  static func notchPage(_ store: ClipStore, _ hub: OrbitWorkspace, _ mode: PasteQueueMode, _ ids: [String]) async throws {
    let notch = WorkspaceNotch()
    try require(WorkspaceNotch.Destination.tool(.queue).name == "Queue", "The queue has no name in the rail")
    hub.onChange = { activity in if !activity { notch.refresh() } }
    defer { hub.onChange = nil; notch.hide() }
    hub.update { record in for id in ids { record.add(id, to: record.current!.id) } }

    // A shelf page: add and take out.
    _ = notch.showDestination(.tool(.shelves), in: geometry, store: store)
    await pause(500)
    try press("Add to queue", in: notch.surface?.contentView)
    try require(hub.data.queue.count == 1 && button("Remove from queue", in: notch.surface?.contentView) != nil, "A shelf's button didn't queue its clip")
    try picture("notch-shelf", notch.surface?.contentView)

    hub.update { $0.queue = [] }
    _ = notch.showDestination(.tool(.queue), in: geometry, store: store)
    await pause(500)
    try require(notch.rail?.contentView.map(all)?.contains { $0.accessibilityLabel()?.hasPrefix("Queue") == true } == true, "The rail has no way to the queue")
    try require(button("Paste with ⌘V", in: notch.surface?.contentView)?.isEnabled == false, "An empty queue offers ⌘V")
    try picture("notch-queue-empty", notch.surface?.contentView)

    hub.update { $0.queue = ids }
    await pause(400)
    func page() -> NotchShelfPage? { notch.page as? NotchShelfPage }
    func hits() -> [NotchHit] {
      page().map(all)?.compactMap { $0 as? NotchHit }.filter { $0.drag != nil }
        .sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x } ?? []
    }
    try require(hits().count == 5, "\(hits().count) cards for 5 clips")
    try require(hits()[0].accessibilityLabel()?.hasSuffix("next, 1 of 5") == true && hits()[4].accessibilityLabel()?.hasSuffix("5 of 5") == true, "A card doesn't say its place")
    try require(notch.surface?.isKeyWindow == false, "The queue page took the keyboard by opening")
    try picture("notch-queue-off", notch.surface?.contentView)

    // By keyboard.
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ characters: String = "") {
      page()?.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
        windowNumber: notch.surface?.windowNumber ?? 0, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }
    key(124)
    try require(notch.surface?.firstResponder === hits()[0], "→ didn't go to the first card")
    key(124, .option)
    try require(hub.data.queue == [ids[1], ids[0], ids[2], ids[3], ids[4]], "⌥→ didn't move the clip")
    try require(notch.surface?.firstResponder === hits()[1], "The keyboard didn't follow the moved clip")
    key(124)
    key(51)
    try require(hub.data.queue == [ids[1], ids[0], ids[3], ids[4]] && notch.surface?.firstResponder === hits()[2], "Delete removed the wrong clip or lost the keyboard")
    key(6, .command, "z")
    try require(hub.data.queue == [ids[1], ids[0], ids[2], ids[3], ids[4]], "⌘Z didn't bring the clip back")

    // By VoiceOver.
    let actions = hits()[0].accessibilityCustomActions() ?? []
    try require(actions.map(\.name) == ["Move later"] && hits()[1].accessibilityCustomActions()?.count == 2, "Moves for VoiceOver: \(actions.map(\.name))")
    _ = actions[0].handler?()
    try require(hub.data.queue == ids, "Move later didn't move the clip")

    // By dragging: the first card to the third place, then a click that moves nothing.
    let card = hits()[0], from = card.convert(NSPoint(x: 40, y: 50), to: nil)
    func mouse(_ type: NSEvent.EventType, _ x: CGFloat) -> NSEvent {
      NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: from.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: notch.surface!.windowNumber, context: nil, eventNumber: 5, clickCount: 1, pressure: 1)!
    }
    for event in [mouse(.leftMouseDragged, from.x + 20), mouse(.leftMouseDragged, from.x + 246), mouse(.leftMouseUp, from.x + 246)] { NSApp.postEvent(event, atStart: false) }
    card.mouseDown(with: mouse(.leftMouseDown, from.x))
    try require(hub.data.queue == [ids[1], ids[2], ids[0], ids[3], ids[4]], "The drag put the clip elsewhere")
    try press("Undo", in: page())
    try require(hub.data.queue == ids && !hub.canUndoQueue, "Undo didn't take the drag back")
    NSApp.postEvent(mouse(.leftMouseUp, from.x), atStart: false)
    hits()[0].mouseDown(with: mouse(.leftMouseDown, from.x))
    try require(hub.data.queue == ids && !hub.canUndoQueue, "A click changed the order")

    // The switch.
    try press("Paste with ⌘V", in: page())
    try require(mode.isOn && button("Paste with ⌘V", in: page())?.title == "Stop ⌘V queue", "The switch didn't turn on, or doesn't say how to stop")
    try require(hub.lastSection == .tool(.queue), "Hovering the notch wouldn't open the queue")
    await pause(200)
    try picture("notch-queue-on", notch.surface?.contentView)
    try press("Paste with ⌘V", in: page())
    try require(!mode.isOn && hub.data.queue == ids, "The switch didn't turn off")
  }

  // MARK: The closed notch and the menu bar

  static func closedNotch(_ hub: OrbitWorkspace, _ mode: PasteQueueMode, _ ids: [String]) throws {
    let notch = geometry.notchRect
    func chips(_ sessions: [WatchSession], waiting: Int = 0) -> AgentDashboardRest.Chips? {
      hub.update(activity: true) { $0.sessions = sessions }
      return AgentDashboardRest.Chips(hub, now: Date(), waiting: waiting)
    }
    func draw(_ name: String, _ chips: AgentDashboardRest.Chips?) throws {
      guard let chips else { throw Failure(description: "No badge: \(name)") }
      let size = AgentDashboardRest.region(notch, chips: chips).size
      let view = NotchDrawing { rect in chips.draw(rect) }
      view.frame = NSRect(origin: .zero, size: size)
      try picture(name, view)
    }
    let now = Date()
    var agent = WatchSession(app: "Editor", bundle: "com.example.editor", agent: "Claude", started: now, resumed: now)
    try require(chips([]) == nil, "A badge shows while the mode is off")
    let plain = AgentDashboardRest.region(notch, chips: chips([agent]))
    mode.turnOn()
    let alone = chips([])
    try require(alone?.spoken == "⌘V pastes the queue, 5 left", "Queue alone: \(alone?.spoken ?? "nothing")")
    try require(AgentDashboardRest.region(notch, chips: alone).width == notch.width + 2 * WorkspaceNotch.chipWing, "The queue alone needs only the usual wings")
    try draw("closed-queue-only", alone)
    let both = chips([agent])
    try require(both?.spoken.hasPrefix("⌘V pastes the queue, 5 left, ") == true && both?.spoken.contains("Claude") == true, "Beside an agent: \(both?.spoken ?? "nothing")")
    let wide = AgentDashboardRest.region(notch, chips: both)
    try require(wide.width == plain.width + 51 && wide.maxX == plain.maxX, "The queue's badge moved the others")
    try draw("closed-queue-agent", both)
    // The icon of a working agent keeps its place at the right, so it never comes over the queue's badge.
    hub.agents.record(agent, AgentDetails(input: 100, output: 50), at: now)
    let busy = chips([agent])
    let busyWide = AgentDashboardRest.region(notch, chips: busy).size, icon = busy?.icon(in: NSRect(origin: .zero, size: busyWide))
    try require(busy?.thinking != nil && icon.map { $0.minX >= 51 + notch.width && $0.maxX <= busyWide.width } == true, "The working icon beside the queue: \(String(describing: icon)) of \(busyWide)")
    try draw("closed-queue-working", busy)
    agent.state = .attention
    let asking = chips([agent], waiting: 1)
    try require(asking?.spoken.contains("1 needs attention") == true && asking?.spoken.contains("5 left") == true, "The queue hides a request")
    try draw("closed-queue-attention", asking)
    mode.turnOff()
    try require(chips([]) == nil, "The badge outlived the mode")
  }

  static func menu() throws {
    let indicator = StatusIndicator(statusItem: nil, onTryAgain: {})
    let menu = NSMenu()
    indicator.insertMenuItems(into: menu)
    var stops = 0
    indicator.stopQueue = { stops += 1 }
    func shown() -> [NSMenuItem] { menu.items.filter { !$0.isHidden && !$0.isSeparatorItem } }
    try require(shown().isEmpty, "The menu mentions the queue while the mode is off")
    indicator.queueLeft = 3
    try require(shown().map(\.title) == ["Stop Pasting Queue with ⌘V (3 Left)"] && indicator.toolTip.contains("3 left"), "The menu doesn't offer to stop")
    menu.performActionForItem(at: menu.index(of: shown()[0]))
    try require(stops == 1, "The menu's Stop did nothing")
    indicator.queueLeft = 0
    try require(shown().isEmpty && indicator.toolTip == "Soltro", "The menu kept the queue's line")
  }

  // MARK: The Library

  static func library(_ store: ClipStore, _ hub: OrbitWorkspace, _ mode: PasteQueueMode, _ ids: [String]) async throws {
    let suite = "orbit-paste-queue-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: LibraryDesign.matchSystemKey)
    hub.update { $0.queue = ids }
    for (name, design, theme) in [("dark", "A", LibraryDesign.graphite), ("light", "B", .paper)] {
      defaults.set(design, forKey: LibraryDesign.defaultsKey)
      LibraryTheme.select(theme, defaults: defaults, persist: false)
      let library = LibraryWindow()
      library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(.queue), onCopy: { _, _, _ in }, onStoreMutated: {})
      await pause(500)
      let content = library.activeWindow?.contentView
      try require(button("Paste with ⌘V", in: content)?.title == "Paste with ⌘V", "The Library has no switch")
      try picture("library-\(name)-off", content)
      try press("Paste with ⌘V", in: content)
      await pause(150)
      try require(mode.isOn && button("Paste with ⌘V", in: content)?.title == "Stop ⌘V queue", "The Library's switch doesn't follow the mode")
      try picture("library-\(name)-on", content)
      mode.turnOff()
      await pause(150)
      try require(button("Paste with ⌘V", in: content)?.title == "Paste with ⌘V", "The Library missed the mode turning off")
      library.close()
    }
  }
}
