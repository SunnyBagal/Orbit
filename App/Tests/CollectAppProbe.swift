import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// Collect, in the app as it is wired: while it is on, each copy that is saved joins the end of the queue.
/// What the history skips stays out, a copy that turns out to be secret leaves again, and Orbit's own writes
/// never count. Synthetic copies on a private pasteboard, an own store and defaults, off-screen windows.
/// Pictures go to the temporary folder.
@main @MainActor
enum CollectAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(ok || seen.isEmpty ? "" : " | " + seen)")
  }

  static let suite = "orbit-collect-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
  static let board = NSPasteboard.withUniqueName()
  /// It finds no agents and reads no token counts: the app looks for those of this Mac when it starts.
  static let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil)
  static var collector: QueueCollector { hub.collector }
  static var store: ClipStore!, capture: CaptureService!, app: OrbitApp!, notes: [String] = []
  static let pictures = FileManager.default.temporaryDirectory.appendingPathComponent("T448-pictures")

  static func launch() throws {
    OrbitWorkspace.shared = hub
    let folder = try makeTemporaryStoreDirectory("collect")
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = { AppSettings(defaults: defaults) }
    environment.ordinaryStore = folder
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.openStore = { directory, settings in store = try ClipStore(directory: directory, settings: settings); return store }
    environment.makeCapture = { opened, current in
      capture = CaptureService(store: opened, captureCurrentOnStart: current, defaults: defaults, pasteboard: board)
      return capture
    }
    environment.startCapture = { $0.start() }
    environment.startDrops = { _ in }
    environment.registerHotkey = { _ in }
    environment.registerCollectHotkey = { _ in }
    environment.requestAccessibility = {}
    environment.dismissAccessibilityWelcome = {}
    environment.explainUnavailable = { _ in false }
    environment.makePasteMode = { store in
      var fake = PasteQueueMode.Environment()
      fake.pasteboard = board
      fake.isTrusted = { true }
      fake.pasteKey = { 9 }
      fake.ownsKeyboard = { false }
      fake.startTap = { _ in true }
      return PasteQueueMode(hub: .shared, store: store, environment: fake)
    }
    app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    guard capture != nil, collector.clipboard != nil, collector.tell != nil else { throw Failure(description: "The app didn't start Collect") }
    collector.tell = { notes.append($0.title) }
  }

  // MARK: Copies

  static func write(_ text: String, marks: [String] = []) {
    board.clearContents()
    board.setString("synthetic " + text, forType: .string)
    marks.forEach(mark)
  }
  static func mark(_ type: String) { board.setString("", forType: NSPasteboard.PasteboardType(type)) }
  static func addRich() { board.setData(Data(#"{\rtf1 synthetic \b rich}"#.utf8), forType: .rtf) }
  static func look() async {
    capture.captureNow()
    await capture.drain()
    try? await Task.sleep(for: .milliseconds(30))
    await capture.drain()
  }
  static func copy(_ text: String, marks: [String] = []) async { write(text, marks: marks); await look() }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  static var titles: [String] { ((try? store.page(.text, limit: 100).items) ?? []).map { $0.title.replacingOccurrences(of: "synthetic ", with: "") } }
  static func saved(_ text: String) -> Bool { titles.contains(text) }
  /// The queue by the texts of these made-up clips; "gone" for one that isn't in the history.
  static var queue: [String] {
    hub.data.queue.map { ((try? store.summary(ItemID($0)))?.title).map { $0.replacingOccurrences(of: "synthetic ", with: "") } ?? "gone" }
  }
  static func fresh(on: Bool = true) {
    collector.turnOff()
    hub.pasteMode?.turnOff()
    hub.update { $0.queue = [] }
    if on { collector.turnOn() }
    notes = []
  }
  static func expect(_ wanted: [String], _ name: String) { check(queue == wanted, name, queue.joined(separator: ",")) }

  // MARK: Checks

  static func order() async throws {
    await copy("off")
    expect([], "off: a copy goes to the history only")
    check(saved("off"), "…and it is there")
    write("before") // not seen by a poll yet
    guard let item = app.statusMenu.items.first(where: { $0.title == "Collect Copies into Queue" }), let action = item.action else {
      return check(false, "the menu-bar menu has Collect")
    }
    _ = NSApp.sendAction(action, to: item.target, from: item)
    app.menuNeedsUpdate(app.statusMenu)
    check(collector.isOn && item.state == .on && notes == ["Collect is on."], "the menu-bar menu turns it on, says so and shows it")
    await look()
    expect([], "a copy made just before that stays out, though it is saved after")
    check(saved("before"), "…and is in the history")
    for i in 1...5 { await copy("copy \(i)") }
    let five = (1...5).map { "copy \($0)" }
    expect(five, "five copies stand in the queue in their order")
    check(app.indicator.collected == 5, "the menu-bar icon counts them", String(describing: app.indicator.collected))
    check(!hub.canUndoQueue, "a collected copy isn't an edit for Undo")
    await copy("copy 2")
    expect(five, "the same thing copied again stands once, at its first place")
    collector.toggle()
    check(!collector.isOn && notes.last == "Collect is off.", "a second press turns it off and says so")
    await copy("after")
    expect(five, "a copy after that stays out")
    fresh()
    write("while on") // not seen by a poll yet
    collector.turnOff()
    collector.turnOn()
    await look()
    expect(["while on"], "a copy made while it was on counts, also after a quick off and on")
    collector.turnOff()
    write("while off")
    collector.turnOn()
    await look()
    expect(["while on"], "one made while it was off doesn't")
    check(OrbitWorkspace().collector.isOn == false, "a new start has it off")
  }

  static func skipped() async throws {
    fresh()
    let before = titles.count
    for (name, type) in [("secret", PasteboardTypes.concealed), ("passing", PasteboardTypes.transient), ("made by a program", PasteboardTypes.autoGenerated)] {
      await copy("skipped " + name, marks: [type])
      expect([], "a copy marked as \(name) stays out")
    }
    try store.update { $0.ignoredApps.append("com.example.vault") }
    board.clearContents()
    board.setString("synthetic from a vault", forType: .string)
    board.setString("com.example.vault", forType: NSPasteboard.PasteboardType(PasteboardTypes.source))
    await look()
    expect([], "a copy from an ignored app stays out")
    try store.update { $0.ignoredTypes.append("com.example.private") }
    await copy("ignored type", marks: ["com.example.private"])
    expect([], "a copy with an ignored type stays out")
    try store.update { $0.regexRules = ["^synthetic rule"] }
    await copy("rule 1")
    expect([], "a copy that a rule for texts skips stays out")
    try store.update { $0.regexRules = [] }
    try store.update { $0.paused = true }
    await copy("paused")
    expect([], "a copy during a pause stays out")
    try store.update { $0.paused = false }
    try store.update { $0.ignoreNextCopy = true }
    await copy("ignored next")
    expect([], "the copy that Ignore Next Copy skips stays out")
    check(titles.count == before, "…and none of them is in the history", "\(titles.count - before)")
    await copy("normal")
    expect(["normal"], "the next normal copy gets in")
  }

  static func late() async throws {
    fresh()
    await copy("first")
    await copy("password")
    expect(["first", "password"], "a copy without a mark is collected")
    mark(PasteboardTypes.concealed)
    await look()
    expect(["first"], "marked as secret a moment later: it leaves the queue")
    check(!saved("password"), "…and the history")

    await copy("password")
    hub.editQueue { $0.removeAll() }
    mark(PasteboardTypes.concealed)
    await look()
    hub.undoQueueEdit()
    expect(["first"], "taking back a Clear doesn't bring it back")

    fresh(on: false)
    await copy("known")
    collector.turnOn()
    await copy("known")
    expect(["known"], "a clip from an earlier copy is collected when it is copied again")
    let known = hub.data.queue
    mark(PasteboardTypes.concealed)
    await look()
    expect([], "…and leaves the queue when that copy turns out to be secret")
    check(saved("known"), "…while the history keeps the earlier one")

    fresh(on: false)
    hub.update { $0.queue = known }
    collector.turnOn()
    await copy("known")
    mark(PasteboardTypes.concealed)
    await look()
    expect(["known"], "a clip that stood in the queue before keeps its place when a later copy of it turns out to be secret")

    fresh()
    await copy("ruled out")
    try store.update { $0.regexRules = ["ruled out"] }
    addRich()
    await look()
    expect([], "a rule for texts that matches at the second look: it leaves the queue")
    check(!saved("ruled out"), "…and the history, because only Collect had queued it")
    try store.update { $0.regexRules = [] }

    fresh()
    await copy("half")
    addRich()
    await look()
    expect(["half"], "a copy that its app completes late stands once")
    await copy("half 2")
    hub.editQueue { $0.removeAll { $0 == hub.data.queue.last } }
    addRich()
    await look()
    expect(["half"], "…and doesn't come back after it was taken out by hand")

    // The first half equals an older clip, and the whole copy is a new one with the same text.
    func older(_ text: String) async throws -> String {
      fresh(on: false)
      await copy(text)
      guard let id = try store.page(.text, limit: 1).items.first?.id.rawValue else { throw Failure(description: "No older clip") }
      return id
    }
    func isWhole(_ id: String?) -> Bool {
      id.flatMap { try? store.summary(ItemID($0)) }?.representationTypes.contains(PasteboardTypes.rtf) == true
    }
    var old = try await older("twin 1")
    collector.turnOn()
    await copy("twin 1")
    addRich()
    await look()
    check(hub.data.queue.count == 1 && hub.data.queue.first != old && isWhole(hub.data.queue.first),
          "a copy whose first half equals an older clip: the whole copy takes the place", "\(hub.data.queue.count) queued")
    mark(PasteboardTypes.concealed)
    await look()
    expect([], "…and leaves it when it turns out to be secret")

    old = try await older("twin 2")
    hub.update { $0.queue = [old] }
    collector.turnOn()
    await copy("twin 2")
    addRich()
    await look()
    check(hub.data.queue.count == 2 && hub.data.queue.first == old && isWhole(hub.data.queue.last),
          "the older clip keeps a place it had before, and the whole copy stands at the end", "\(hub.data.queue.count) queued")

    old = try await older("twin 3")
    collector.turnOn()
    await copy("twin 3")
    hub.editQueue { $0.removeAll() }
    addRich()
    await look()
    expect([], "taken out by hand between the halves: the whole copy doesn't come in")
    hub.undoQueueEdit()
    check(hub.data.queue.count == 1 && isWhole(hub.data.queue.first), "…and Undo brings back the whole copy, not the older clip", "\(hub.data.queue.count) queued")
  }

  static func own() async throws {
    fresh()
    await copy("one")
    let id = hub.data.queue[0]
    hub.update { $0.queue = [] }
    guard Paster.textCopy(to: board)("synthetic joined") == .copied else { throw Failure(description: "Orbit couldn't write") }
    await look()
    check(saved("joined"), "a text that Orbit joined is saved like any copy")
    expect([], "…but not collected")
    guard let pass = ClipboardDoor.pass(board), let count = ClipboardDoor.write(pass, { $0.setString("synthetic one", forType: .string) }) else {
      throw Failure(description: "Orbit couldn't write")
    }
    try store.recordOwnWrite(itemID: ItemID(id), changeCount: count)
    await look()
    expect([], "a clip that Orbit puts on the clipboard isn't collected")
    write("late")
    Task { @MainActor in _ = Paster.textCopy(to: board)("synthetic joined 2") }
    await look()
    await look()
    check(!queue.contains("joined 2"), "nor one that follows a copy at once", queue.joined(separator: ","))

    fresh()
    await copy("stays")
    await copy("goes")
    try store.delete(ItemID(hub.data.queue[1]))
    capture.onEviction?()
    await pause(300)
    expect(["stays"], "a clip that is deleted leaves the queue")
  }

  static func handover() async throws {
    fresh()
    await copy("a")
    write("b") // not seen by a poll yet
    hub.pasteMode?.turnOn()
    check(hub.pasteMode?.isOn == true && !collector.isOn, "Paste with Command-V ends collecting")
    await look()
    expect(["a", "b"], "a copy made just before that still gets in")
    await copy("c")
    expect(["a", "b"], "one made after it doesn't")
    collector.turnOn()
    check(collector.isOn && hub.pasteMode?.isOn == false, "Collect ends Paste with Command-V")
    collector.turnOff()
    check(hub.pasteMode?.isOn == false, "and never turns it on")
  }

  // MARK: What shows it

  static func all(_ v: NSView) -> [NSView] { v.isHidden ? [] : [v] + v.subviews.flatMap(all) }
  static func button(_ label: String, in v: NSView?) -> NSButton? {
    v.map(all)?.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label }
  }
  static func picture(_ name: String, _ view: NSView?) throws {
    guard let view else { throw Failure(description: "Nothing to picture: \(name)") }
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: pictures.appendingPathComponent(name + ".png"))
  }
  /// No visible control of a row lies over another one.
  static func overlaps(_ views: [NSView]) -> Bool {
    views.indices.contains { i in views[(i + 1)...].contains { $0.frame.intersects(views[i].frame) } }
  }

  static func signs() async throws {
    let geometry = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)
    fresh(on: false)
    check(AgentDashboardRest.Chips(hub, now: Date()) == nil, "off: the closed notch shows nothing")
    collector.turnOn()
    check(AgentDashboardRest.Chips(hub, now: Date())?.spoken == "Collect is on, 0 clips in the queue", "on: the closed notch shows it before the first copy")
    await copy("sign 1")
    await copy("sign 2")
    let chips = AgentDashboardRest.Chips(hub, now: Date())
    check(chips?.spoken == "Collect is on, 2 clips in the queue", "…and counts", chips?.spoken ?? "nothing")
    if let chips {
      let rest = NotchDrawing { chips.draw($0) }
      rest.frame = NSRect(origin: .zero, size: AgentDashboardRest.region(geometry.notchRect, chips: chips).size)
      try picture("closed", rest)
    }
    let indicator = StatusIndicator(statusItem: nil, onTryAgain: {})
    indicator.collected = 2
    check(indicator.toolTip.hasSuffix("Collect is on, 2 clips in the queue"), "the menu-bar icon says it", indicator.toolTip)
    indicator.collected = nil
    check(indicator.toolTip == "Soltro", "…and stops saying it", indicator.toolTip)

    // The notch's queue page.
    let notch = WorkspaceNotch(), wired = hub.onChange
    hub.onChange = { if !$0 { notch.refresh() } }
    _ = notch.showDestination(.tool(.queue), in: geometry, store: store)
    await pause(400)
    var page: NSView? { notch.surface?.contentView }
    try picture("notch-on", page)
    check(button("Collect, on, 2 clips", in: page)?.title == "Stop collecting", "the notch's switch says that it is on, and the count")
    button("Collect, on, 2 clips", in: page)?.performClick(nil)
    await pause(100)
    check(!collector.isOn && button("Collect", in: page)?.isEnabled == true, "…and turns it off")
    hub.editQueue { $0.reverse() }
    await pause(100)
    let row = ["Collect", "Paste with ⌘V", "Undo"].compactMap { button($0, in: page) }
    check(row.count == 3 && !overlaps(row), "Undo, Collect and Paste with Command-V stand side by side")
    try picture("notch-off", page)
    notch.hide()
    hub.onChange = wired

    // Pins & queue, wide and narrow.
    for (name, width) in [("wide", 1340.0), ("narrow", 900.0)] {
      let library = LibraryWindow()
      library.show(store: store, settings: AppSettings(defaults: defaults), section: .tool(.queue), onCopy: { _, _, _ in }, onStoreMutated: {})
      library.activeWindow?.setContentSize(NSSize(width: width, height: 760))
      await pause(500)
      let content = library.activeWindow?.contentView
      button("Collect", in: content)?.performClick(nil)
      await pause(200)
      let on = button("Collect, on, 2 clips", in: content), paste = button("Paste with ⌘V", in: content)
      check(collector.isOn && on?.title == "Stop collecting", "Pins & queue, \(name): the switch turns it on")
      content?.layoutSubtreeIfNeeded()
      if let on, let paste, let pane = on.superview {
        let labels = pane.subviews.filter { !$0.isHidden && $0 is NSTextField && abs($0.frame.midY - on.frame.midY) < 14 }
        check(!overlaps([on, paste] + labels) && pane.bounds.contains(on.frame), "Pins & queue, \(name): nothing lies over another")
      } else { check(false, "Pins & queue, \(name): both switches are there") }
      try picture("library-\(name)-on", content)
      hub.update { $0.queue = [] }
      await pause(200)
      try picture("library-\(name)-empty", content)
      check(button("Collect, on, 0 clips", in: content) != nil, "Pins & queue, \(name): the switch stays with an empty queue")
      collector.turnOff()
      library.close()
      await copy("again 1"); collector.turnOn(); await copy("again 2"); await copy("again 3"); collector.turnOff()
    }
  }

  static func shortcut() throws {
    let settings = AppSettings(defaults: defaults), before = (settings.shortcut, KeyboardShortcuts.getShortcut(for: Hotkey.collect))
    defer {
      KeyboardShortcuts.setShortcut(before.0, for: Hotkey.name)
      KeyboardShortcuts.setShortcut(before.1, for: Hotkey.collect)
    }
    func set(_ shortcut: KeyboardShortcuts.Shortcut?) -> KeyboardShortcuts.Shortcut? {
      KeyboardShortcuts.setShortcut(shortcut, for: Hotkey.collect)
      settings.handleCollectShortcut(shortcut)
      return KeyboardShortcuts.getShortcut(for: Hotkey.collect)
    }
    check(before.1 == nil, "Collect has no shortcut until one is set")
    let fine = KeyboardShortcuts.Shortcut(.k, modifiers: [.control, .option])
    check(set(fine) == fine && settings.collectShortcutNotice == nil, "one with Control is kept")
    check(set(.init(.k, modifiers: [.option])) == nil && settings.collectShortcutNotice != nil, "one that types a letter isn't, and that is said")
    check(set(settings.shortcut) == nil && settings.collectShortcutNotice != nil, "nor the one that opens the history")
    _ = set(fine)
    KeyboardShortcuts.setShortcut(fine, for: Hotkey.name)
    settings.handleRecordedShortcut(fine)
    check(KeyboardShortcuts.getShortcut(for: Hotkey.collect) == nil && settings.shortcut == fine, "Open history can take it over")
  }

  static func main() {
    var finished = false
    Task { @MainActor in
      await verify()
      finished = true
    }
    // Button tracking can stop the loop an async main runs on, which exits zero early.
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static func verify() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try requireOrbitGuard()
      try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
      try launch()
      try await order()
      try await skipped()
      try await late()
      try await own()
      try await handover()
      try await signs()
      try shortcut()
    } catch { print("STOPPED \(error)"); exit(2) }
    capture.stop()
    board.releaseGlobally()
    defaults.removePersistentDomain(forName: suite)
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
