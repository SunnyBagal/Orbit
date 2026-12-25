import AppKit
import ClipCore
import ClipCoreTestSupport

/// What the keyboard and VoiceOver get in the panels, the Library and the notch: a chosen row that is
/// seen and used, words for what only shows on screen, and a focus that stays when a page is built
/// again. What would be said is heard through `Spoken.onSay`. Prints BAD where the app is wrong.
/// Synthetic clips, off screen, own stores and defaults.
@main @MainActor
enum KeysAndVoiceAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(ok || seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func until(_ what: String, _ done: () -> Bool) async throws {
    for _ in 0..<400 { if done() { return }; await pause(10) }
    throw Failure(what: "timeout: " + what)
  }
  static func all(_ v: NSView?) -> [NSView] { v.map { [$0] + $0.subviews.flatMap(all) } ?? [] }
  static func button(_ start: String, in v: NSView?) -> NSButton? {
    all(v).compactMap { $0 as? NSButton }.first { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel()?.hasPrefix(start) == true }
  }
  static func name(_ r: NSResponder?) -> String { (r as? NSView)?.accessibilityLabel() ?? r.map { "\(type(of: $0))" } ?? "nothing" }
  /// The Library keeps some of its views private: their type by name.
  static func kind(_ r: NSResponder) -> String { "\(type(of: r))" }
  static var said: [String] = []

  /// Always the key window as far as its views can tell. The guard keeps every window from the real keyboard.
  final class KeyWindow: NSWindow { override var isKeyWindow: Bool { true } }
  static func host(_ view: NSView, _ size: NSSize) -> NSWindow {
    let window = KeyWindow(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    view.frame = NSRect(origin: .zero, size: size)
    window.contentView!.addSubview(view)
    view.layoutSubtreeIfNeeded()
    return window
  }
  static func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ text: String = "", repeats: Bool = false, in window: NSWindow) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                     context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeats, keyCode: code)!
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0) // or the results so far are lost if the guard ends the probe
    alarm(150)
    var finished = false
    Task { @MainActor in
      do { try await verify() } catch { print("BAD  stopped: \(error)"); bad += 1 }
      print("\(good) of \(good + bad) checks passed")
      if bad > 0 { exit(1) }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static let hub = OrbitWorkspace.shared
  static var pasted: [String] = []

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    Spoken.onSay = { said.append($0) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("keys-and-voice"))
    let suite = "orbit-keys-and-voice-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var ids: [ItemID] = []
    func add(_ entry: (String, Provider)) throws {
      let n = ids.count + 1
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n, [entry]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))) else { throw Failure(what: "seed") }
      ids.append(id)
    }
    for i in 1...2 { try add((PasteboardTypes.png, .bytes(Synthetic.image(width: 900, height: 600, format: .png, seed: UInt64(i))))) }
    for i in 1...8 { try add((PasteboardTypes.plainText, .text("synthetic note \(i)"))) }
    try add((PasteboardTypes.plainText, .text((1...600).map { "synthetic line \($0)" }.joined(separator: "\n"))))

    let settings = AppSettings(defaults: defaults)
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    environment.frontmostApp = { nil }
    let app = OrbitApp(environment: environment) { id, _, _, done in pasted.append(id.rawValue); done(.init(result: .pasted)) }
    guard let screen = NSScreen.main else { throw Failure(what: "no screen") }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(screen: screen, panelSize: NSSize(width: 440, height: 473)))
    hub.connect(defaults: defaults)

    /// One part that can't go on doesn't hide the others.
    func part(_ name: String, _ run: () async throws -> Void) async {
      do { try await run() } catch { check(false, "\(name) stopped", "\(error)") }
    }
    await part("panels") { try await panels(app) }
    let library = LibraryWindow()
    library.show(store: store, settings: settings, section: .library, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    await part("queue") { try await queue(library, ids) }
    hub.update { $0.queue = [] }
    await part("pins") { try await pins(library, store, ids) }
    await part("shelves") { try await shelves(library, ids) }
    await part("shelf while typing") { try await shelfWhileTyping(library) }
    sidebar(library)
    await part("Quick Look") { try await quickLook(store, ids) }
    calendar()
    await part("notch queue") { try await notch(store, ids, queue: true) }
    await part("notch shelf") { try await notch(store, ids, queue: false) }
    shelfSheet()
    await part("what a row may say") { try await rowWords(app, store, ids) } // last: it takes a clip away
    withExtendedLifetime(app) {}
  }

  // MARK: The panels

  static func panels(_ app: OrbitApp) async throws {
    app.hotkeyPressed()
    guard let panel = NSApp.windows.first(where: { $0.accessibilityLabel() == "Soltro Text History" }) else { throw Failure(what: "no text panel") }
    try await until("rows") { all(panel.contentView).compactMap { $0 as? NSTableView }.first?.numberOfRows == 9 }
    await pause(300)
    said = []
    let down: UInt16 = 125
    panel.sendEvent(key(down, in: panel))
    check(said.isEmpty, "4 nothing is said before the key rests")
    await pause(350)
    check(said == ["Plain text, synthetic note 8, 2 of 9"], "4 one ↓ says the row once", "\(said)")
    said = []
    for i in 0..<5 { panel.sendEvent(key(down, repeats: i > 0, in: panel)); await pause(40) }
    await pause(350)
    check(said == ["Plain text, synthetic note 3, 7 of 9"], "4 a held ↓ says only where it stopped", "\(said)")
    said = []
    panel.sendEvent(key(123, in: panel))
    await pause(350)
    check(said == ["Image, 1 of 2"], "4 ← to the pictures says the tile, without a title it doesn't show", "\(said)")
    check(panel.styleMask.contains(.nonactivatingPanel) && !NSApp.isActive, "control: the panel is non-activating and Orbit isn't in front")

    // A picture's preview: ⌘+ zooms, ⌘0 fits.
    func shown<T: NSView>(_ type: T.Type) -> T? {
      NSApp.windows.first { $0.title == "Preview" && $0.isVisible }.flatMap { window in all(window.contentView).compactMap { $0 as? T }.first { !$0.isHiddenOrHasHiddenAncestor } }
    }
    func size() -> CGFloat { (all(shown(ZoomableImageView.self)).first { $0 is NSScrollView } as? NSScrollView)?.magnification ?? 0 }
    panel.sendEvent(key(49, [], " ", in: panel))
    try await until("the picture's preview") { size() > 0 }
    await pause(200)
    let fit = size()
    panel.sendEvent(key(24, .command, "=", in: panel))
    let near = size()
    panel.sendEvent(key(29, .command, "0", in: panel))
    check(near > fit * 1.1 && abs(size() - fit) < 0.001, "10 ⌘+ zooms the panel's picture and ⌘0 fits it", "\(fit) \(near) \(size())")

    // A text's: ⌥ and ↓, page and end keys scroll it, and the chosen row stays.
    panel.sendEvent(key(124, in: panel))
    for _ in 0..<10 { panel.sendEvent(key(126, in: panel)) }
    func table() -> NSTableView? { all(panel.contentView).compactMap { $0 as? NSTableView }.first }
    func text() -> NSScrollView? { all(shown(NSTextView.self)).first?.enclosingScrollView }
    try await until("the long text's preview") { (text()?.documentView?.frame.height ?? 0) > 5_000 }
    await pause(200)
    let row = table()?.selectedRow
    func top() -> CGFloat { text()?.contentView.bounds.minY ?? -1 }
    panel.sendEvent(key(down, .option, in: panel))
    let line = top()
    panel.sendEvent(key(121, .option, in: panel))
    let page = top()
    panel.sendEvent(key(119, .option, in: panel))
    let end = top()
    panel.sendEvent(key(115, .option, in: panel))
    check(line > 0 && page > line + 100 && end > page + 1_000 && top() <= 0, "10 ⌥ with ↓, Page Down, End and Home scrolls the panel's text", "\(line) \(page) \(end) \(top())")
    check(table()?.selectedRow == row, "control: the chosen row stayed")

    // Nothing found, typed quickly: said once.
    panel.sendEvent(key(53, in: panel))
    guard let bar = all(panel.contentView).first(where: { $0 is SearchBar }) as? SearchBar else { throw Failure(what: "no search bar") }
    said = []
    for q in ["z", "zq", "zqx"] { bar.onQuery?(q); await pause(30) }
    await pause(700)
    check(said == ["No matches"], "4 a search without a result says so once", "\(said)")
    said = []
    bar.onQuery?("note 3")
    await pause(700)
    check(said.isEmpty, "control: a search with a result doesn't", "\(said)")
    bar.onQuery?("")
    await pause(300)
    panel.sendEvent(key(down, in: panel))
    app.workspaceNotch.close?()
    said = []
    await pause(350)
    check(said.isEmpty, "4 nothing is said once the panels are closed", "\(said)")
  }

  /// A chosen row says the title it shows, and no title once its clip turned out to be secret.
  static func rowWords(_ app: OrbitApp, _ store: ClipStore, _ ids: [ItemID]) async throws {
    app.hotkeyPressed()
    guard let panel = NSApp.windows.first(where: { $0.accessibilityLabel() == "Soltro Text History" }) else { throw Failure(what: "no text panel") }
    func table() -> NSTableView? { all(panel.contentView).compactMap { $0 as? NSTableView }.first }
    try await until("rows") { (table()?.numberOfRows ?? 0) >= 9 }
    await pause(300)
    /// The title on the chosen row, as it is on screen.
    func shown() -> String {
      guard let table = table(), table.selectedRow >= 0 else { return "" }
      return (table.view(atColumn: 0, row: table.selectedRow, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue ?? ""
    }

    // Privacy mode is about agents: the rows keep their titles, so what is said is on screen.
    hub.agentPrivacy = true
    defer { hub.agentPrivacy = false }
    said = []
    panel.sendEvent(key(125, in: panel))
    await pause(400)
    check(!shown().isEmpty && said.count == 1 && said[0].hasPrefix("Plain text, \(shown()), "), "4 in Privacy mode a row says only the title it shows", "\(said) \(shown())")

    said = []
    panel.sendEvent(key(125, in: panel))
    let title = shown()
    guard let number = Int(title.dropFirst("synthetic note ".count)), ids.indices.contains(number + 1) else { throw Failure(what: "no note chosen: \(title)") }
    // The mark comes within the 200 ms, and the panel hasn't read its rows again.
    store.removeSecret(ids[number + 1])
    await pause(400)
    check(shown() == title, "control: the panel still holds the row", shown())
    check(said.count == 1 && said[0].hasPrefix("Plain text, ") && !said[0].contains("synthetic"), "4 a clip just marked secret says its kind and place only", "\(said)")
    app.workspaceNotch.close?()
  }

  // MARK: The Library

  static func open(_ library: LibraryWindow, _ tool: WorkspaceTool) async -> NSView? {
    library.activeModel?.selectSection(.tool(tool))
    await pause(400)
    library.activeWindow?.contentView?.layoutSubtreeIfNeeded()
    return library.activeWindow?.contentView
  }

  static func queue(_ library: LibraryWindow, _ ids: [ItemID]) async throws {
    let wanted = ids[2...5].map(\.rawValue)
    hub.update { $0.queue = wanted }
    guard let content = await open(library, .queue), let window = library.activeWindow,
          let table = all(content).compactMap({ $0 as? NSTableView }).first(where: { $0.accessibilityLabel() == "Paste queue" }) else { throw Failure(what: "no queue") }
    try await until("queue rows") { table.numberOfRows == 4 }
    window.makeFirstResponder(table)
    // This table leaves the arrows to AppKit, which reads their character.
    for _ in 1...2 { table.keyDown(with: key(125, [.function, .numericPad], "\u{f701}", in: window)) }
    check(table.selectedRow == 1, "control: ↓ twice chooses the second row", "\(table.selectedRow)")
    func inked(_ row: Int) -> Int {
      guard let view = table.rowView(atRow: row, makeIfNecessary: true), let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return -1 }
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
      view.drawBackground(in: view.bounds)
      return (0..<bitmap.pixelsWide).filter { bitmap.colorAt(x: $0, y: bitmap.pixelsHigh / 2).map { $0.alphaComponent > 0.02 } == true }.count
    }
    check(inked(1) > 200 && inked(2) == 0, "3 the chosen row has a ground of its own", "\(inked(1)) \(inked(2))")

    // The row moves up; the choice goes with the clip, and Return pastes that clip only.
    hub.editQueue { $0.swapAt(0, 1) }
    try await until("the new order") { library.activeModel?.items.first?.id.rawValue == wanted[1] }
    await pause(100)
    check(table.selectedRow == 0, "3 the choice follows its clip", "\(table.selectedRow)")
    hub.editQueue { $0.swapAt(0, 2) }
    try await until("the last order") { library.activeModel?.items.first?.id.rawValue == wanted[2] }
    await pause(100)
    pasted = []
    table.keyDown(with: key(36, [], "\r", in: window))
    table.keyDown(with: key(36, [], "\r", repeats: true, in: window))
    await pause(100)
    check(pasted == [wanted[1]], "3 Return pastes the chosen clip, once", "\(pasted.count) pasted")
    check(hub.data.queue == [wanted[2], wanted[0], wanted[3]], "3 and takes only that clip out", "\(hub.data.queue.count) left")
    try await until("three rows") { table.numberOfRows == 3 }
    await pause(100)
    pasted = []
    table.keyDown(with: key(36, [], "\r", in: window))
    await pause(100)
    check(pasted.isEmpty && table.selectedRow == -1, "3 no other clip takes over the choice", "\(pasted.count) pasted, row \(table.selectedRow)")
    hub.pasteNext?()
    await pause(100)
    check(pasted == [wanted[2]], "control: Paste next pastes the first")
    hub.update { $0.queue = [] }
  }

  static func pins(_ library: LibraryWindow, _ store: ClipStore, _ ids: [ItemID]) async throws {
    for id in ids[2...4] { try store.pin(id) }
    _ = await open(library, .calendar)
    let content = await open(library, .queue), window = library.activeWindow
    func tiles() -> [PinTile] { all(content).compactMap { $0 as? PinTile }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) } }
    try await until("three pins") { tiles().count == 3 }
    for left in [2, 1, 0] {
      guard let unpin = button("Unpin", in: tiles()[min(1, left)]) else { throw Failure(what: "no Unpin") }
      window?.makeFirstResponder(unpin)
      unpin.performClick(nil)
      try await until("\(left) pins") { tiles().count == left }
      await pause(300)
      let now = window?.firstResponder as? NSView
      if left == 0 { check(now?.accessibilityLabel() == "Browse clipboard", "11 after the last Unpin the keyboard is on Browse clipboard", name(now)) }
      else { check(now.map { view in tiles()[min(1, left - 1)].subviews.contains { $0 === view } } == true && name(now).hasPrefix("Unpin"), "11 after Unpin, \(left) left, the keyboard is on the pin in its place", name(now)) }
    }
  }

  static func shelves(_ library: LibraryWindow, _ ids: [ItemID]) async throws {
    let group = hub.data.groups[0], full = Shelf(id: UUID(), group: group, name: "Full"), empty = Shelf(id: UUID(), group: group, name: "Empty")
    hub.update { record in
      record.shelves += [full, empty]
      for id in ids[2...4] { record.add(id.rawValue, to: full.id) }
    }
    let content = await open(library, .shelves), window = library.activeWindow
    for (shelf, count) in [(full, 3), (empty, 0), (full, 3)] {
      guard let card = button("Open \(shelf.name),", in: content) else { throw Failure(what: "no folder") }
      window?.makeFirstResponder(card)
      card.performClick(nil)
      try await until("the shelf") { library.activeModel?.isLoadingPage == false && library.activeModel?.items.count == count }
      await pause(200)
      let now = window?.firstResponder
      if count > 0 { check(now.map(kind) == "LibraryFeedTableView" && (now as? NSView)?.isHiddenOrHasHiddenAncestor == false, "15 opening \(shelf.name) puts the keyboard on its list", name(now)) }
      else { check(now.map(kind) == "LibraryFeedTableView" || (now as? NSTextView)?.isFieldEditor == true, "15 opening an empty shelf leaves it on the list or the search", name(now)) }
      guard let back = button("Back to shelves", in: content) else { throw Failure(what: "no Back") }
      window?.makeFirstResponder(back)
      back.performClick(nil)
      await pause(300)
      check(name(window?.firstResponder).hasPrefix("Open \(shelf.name),"), "15 Back puts it on the folder of \(shelf.name)", name(window?.firstResponder))
    }
  }

  /// A folder clicked, or a floating shelf's Open, while the person types in the search.
  static func shelfWhileTyping(_ library: LibraryWindow) async throws {
    let content = await open(library, .shelves), window = library.activeWindow
    guard let field = all(content).compactMap({ $0 as? NSTextField }).first(where: { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }),
          let shelf = hub.data.shelves.first(where: { $0.name == "Full" }), let card = button("Open Full,", in: content) else { throw Failure(what: "no search or folder") }
    window?.makeFirstResponder(field)
    check(field.currentEditor() != nil, "control: the search has the keyboard")
    func types(_ text: String) -> Bool {
      (window?.firstResponder as? NSTextView)?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
      return field.currentEditor() != nil && field.stringValue.hasSuffix(text)
    }
    card.performClick(nil)
    await pause(300)
    check(types("sy"), "15 a shelf opened while typing leaves the typing in the search", name(window?.firstResponder))
    button("Back to shelves", in: content)?.performClick(nil)
    await pause(300)
    check(types("nt"), "15 and so does Back", name(window?.firstResponder))
    library.openShelf(shelf.id)
    await pause(300)
    check(types("he"), "15 and a floating shelf's Open", name(window?.firstResponder))
    window?.makeFirstResponder(nil)
  }

  static func sidebar(_ library: LibraryWindow) {
    let group = hub.data.groups[0], shelves = hub.data.shelves.filter { $0.group == group }.count
    hub.update { record in
      var asks = WatchSession(app: "Synthetic", bundle: "com.example.synthetic", agent: "Synthetic", started: Date())
      asks.state = .attention
      record.sessions = [asks, WatchSession(app: "Synthetic", bundle: "com.example.synthetic", agent: nil, started: Date())]
    }
    library.activeModel?.selectSection(.tool(.calendar))
    let rows = all(library.activeWindow?.contentView).filter { kind($0) == "SidebarNavButton" }.compactMap { $0.accessibilityLabel() }
    check(rows.contains("Agents, 1 waiting"), "5 the sidebar says that an agent waits", "\(rows.filter { $0.hasPrefix("Agents") })")
    check(rows.contains { $0.hasSuffix(", 1 running") }, "5 and that one watch runs")
    check(rows.contains("\(group), \(shelves) shelves"), "5 and counts a collection's shelves", "\(rows.filter { $0.hasPrefix(group) })")
    check(!rows.contains { $0.hasSuffix(", 1 clips") }, "5 no row says “1 clips”")
    hub.update { $0.sessions = [] }
  }

  // MARK: Quick Look

  static func quickLook(_ store: ClipStore, _ ids: [ItemID]) async throws {
    var closed = 0
    func overlay(_ id: ItemID) throws -> (QuickLookOverlay, NSWindow) {
      let view = QuickLookOverlay(item: try store.summary(id), store: store, palette: .light, hint: nil)
      view.onClose = { closed += 1 }
      return (view, host(view, NSSize(width: 1000, height: 700)))
    }
    let (words, one) = try overlay(ids[10])
    guard let scroll = all(words).compactMap({ $0 as? NSTextView }).first?.enclosingScrollView else { throw Failure(what: "no text") }
    try await until("the long text") { (scroll.documentView?.frame.height ?? 0) > 5_000 }
    func top() -> CGFloat { scroll.contentView.bounds.minY }
    var seen: [CGFloat] = []
    for code: UInt16 in [125, 121, 119, 116, 126, 115] { words.keyDown(with: key(code, in: one)); seen.append(top()) }
    check(seen[0] > 0 && seen[1] > seen[0] + 100 && seen[2] > seen[1] + 1_000 && seen[3] < seen[2] && seen[4] < seen[3] && seen[5] <= 0,
          "10 arrows, page keys, End and Home scroll Quick Look's text", "\(seen.map { Int($0) })")
    let (picture, two) = try overlay(ids[0])
    guard let zoom = all(picture).first(where: { $0 is ZoomableImageView }), let inner = all(zoom).first(where: { $0 is NSScrollView }) as? NSScrollView else { throw Failure(what: "no picture") }
    try await until("the picture") { zoom.acceptsFirstResponder }
    await pause(100)
    let fit = inner.magnification
    picture.keyDown(with: key(24, .shift, "+", in: two)); picture.keyDown(with: key(24, .shift, "+", in: two))
    let near = inner.magnification, x = inner.contentView.bounds.minX
    picture.keyDown(with: key(124, in: two))
    let moved = inner.contentView.bounds.minX
    picture.keyDown(with: key(27, [], "-", in: two))
    let less = inner.magnification
    picture.keyDown(with: key(29, [], "0", in: two))
    check(near > fit * 1.4 && moved > x && less < near && abs(inner.magnification - fit) < 0.001, "10 +, →, - and 0 zoom and move Quick Look's picture", "\(fit) \(near) \(x) \(moved) \(less) \(inner.magnification)")
    check(closed == 0, "control: none of these closed it")
    picture.keyDown(with: key(49, [], " ", in: two)); picture.keyDown(with: key(53, in: two))
    check(closed == 2, "control: Space and Escape still close it")
  }

  // MARK: Pages that are built again

  static func calendar() {
    for inNotch in [false, true] {
      let page = CalendarPage(inNotch: inNotch)
      page.offscreenAgenda = []
      let window = host(page, NSSize(width: 800, height: 600))
      for label in ["Previous month", "Next month", "Go to today"] {
        guard let press = button(label, in: page) else { check(false, "no \(label)"); continue }
        window.makeFirstResponder(press)
        press.performClick(nil)
        let now = window.firstResponder as? NSView
        check(name(now) == label && now !== press && now?.isDescendant(of: page) == true, "11 \(label) keeps the keyboard\(inNotch ? " in the notch" : "")", name(now))
      }
      withExtendedLifetime(window) {}
    }
  }

  static func notch(_ store: ClipStore, _ ids: [ItemID], queue: Bool) async throws {
    let place = queue ? "queue" : "shelf"
    hub.update { record in
      let list = ids[2...6].map(\.rawValue)
      if queue { record.queue = list } else { for id in list { record.add(id, to: record.shelves[0].id) }; record.selected = record.shelves[0].id; record.shelves[0].ids = list }
    }
    let page = NotchShelfPage(store: store, queue: queue), window = host(page, NSSize(width: 760, height: page.height(for: 760)))
    page.refresh()
    try await until("the \(place)'s cards") { button("Select ", in: page) != nil }
    guard let clear = button("Clear", in: page) else { throw Failure(what: "no Clear") }
    said = []
    window.makeFirstResponder(clear)
    clear.performClick(nil)
    check(said.count == 1 && said[0].hasPrefix("Clear 5?"), "12 the \(place)'s Clear asks aloud", "\(said)")
    check(name(window.firstResponder) == "Clear 5?", "11 the \(place)'s Clear keeps the keyboard for the second press", name(window.firstResponder))
    button("Clear 5?", in: page)?.performClick(nil)
    page.refresh()
    let left = queue ? hub.data.queue : hub.data.shelves[0].ids
    check(left.isEmpty, "control: the second press clears the \(place)", "\(left.count) left")
    let now = name(window.firstResponder)
    check(queue ? now == "Undo" : now.hasSuffix(", 0 items"), "11 then the keyboard is on \(queue ? "Undo" : "the shelf")", now)
    withExtendedLifetime(window) {}
  }

  static func shelfSheet() {
    let draft = ShelfDraft(name: "Synthetic", group: "Second", tint: .blue, asGrid: false, shake: .allCases[0])
    let sheet = ShelfSheet(.edit, draft, groups: ["First", "Second", "Third"], canDelete: true) { _ in false }
    said = []
    button("Delete", in: sheet.panel.contentView)?.performClick(nil)
    check(said.count == 1 && said[0].hasPrefix("Delete shelf?"), "12 the sheet's Delete asks aloud", "\(said)")
    guard let menu = all(sheet.panel.contentView).compactMap({ $0 as? StudyPopUp }).first(where: { $0.itemTitles.contains("Third") }) else { return check(false, "no collection menu") }
    // The question itself never opens: a stand-in notes its words and answers Cancel. Any other alert is still refused by the guard.
    var asked: [String] = []
    let cancel: @convention(block) (NSAlert) -> Int = { alert in
      MainActor.assumeIsolated { asked.append(alert.messageText + ": " + alert.buttons.map(\.title).joined(separator: ", ")) }
      return NSApplication.ModalResponse.alertSecondButtonReturn.rawValue
    }
    let runModal = class_getInstanceMethod(NSAlert.self, #selector(NSAlert.runModal))!
    let refused = method_setImplementation(runModal, imp_implementationWithBlock(cancel))
    defer { method_setImplementation(runModal, refused) }
    func cancelNew() {
      menu.selectItem(withTitle: "New collection…")
      menu.onPick?(menu.indexOfSelectedItem)
    }
    cancelNew()
    check(asked == ["New collection: Add, Cancel"], "control: the question was asked, and Cancel is its second button", "\(asked)")
    check(menu.titleOfSelectedItem == "Second" && sheet.current().group == "Second", "aside: Cancel in New collection… goes back to the shelf's own", menu.titleOfSelectedItem ?? "")
    menu.selectItem(withTitle: "Third")
    menu.onPick?(menu.indexOfSelectedItem)
    cancelNew()
    check(menu.titleOfSelectedItem == "Third", "aside: or to the one picked before it", menu.titleOfSelectedItem ?? "")
  }
}
