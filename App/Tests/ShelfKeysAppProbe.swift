import AppKit
import ClipCore
import ClipCoreTestSupport
import ObjectiveC

/// A shelf in the notch, used from the keyboard alone, and what must stay as it was: the notch takes
/// the keyboard only when asked. Synthetic clips, off screen. Pictures go to the temporary folder.
@main @MainActor
struct ShelfKeysAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() {
    alarm(90)
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
        print("Shelf keys: \(checks) checks passed")
      } catch {
        FileHandle.standardError.write(Data("Shelf keys check failed: \(error)\n".utf8))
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
  /// Noted and reported together at the end, so one run shows every fault of its kind.
  static var faults: [String] = []
  static func expect(_ ok: Bool, _ message: String) {
    checks += 1
    if !ok { faults.append(message) }
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func all(_ v: NSView) -> [NSView] { v.isHidden ? [] : [v] + v.subviews.flatMap(all) }

  // The guard keeps every window from the real keyboard, so the window that would have it is noted here.
  static weak var keyed: NSWindow?
  static func standIn(_ name: String, _ block: Any) {
    method_setImplementation(class_getInstanceMethod(NSWindow.self, NSSelectorFromString(name))!, imp_implementationWithBlock(block))
  }
  static func noteTheKeyWindow() {
    typealias Order = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
    func original(_ name: String) -> (Selector, Order) {
      let selector = NSSelectorFromString(name)
      return (selector, unsafeBitCast(class_getMethodImplementation(NSWindow.self, selector)!, to: Order.self))
    }
    let isKey: @convention(block) (AnyObject) -> Bool = { window in MainActor.assumeIsolated { window === keyed } }
    standIn("isKeyWindow", isKey)
    let (front, showFront) = original("makeKeyAndOrderFront:"), (out, takeOut) = original("orderOut:")
    let makeKey: @convention(block) (NSWindow, AnyObject?) -> Void = { window, sender in
      showFront(window, front, sender)
      MainActor.assumeIsolated { 
        guard window.canBecomeKey, keyed !== window else { return }
        keyed = window
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
      }
    }
    standIn("makeKeyAndOrderFront:", makeKey)
    let orderOut: @convention(block) (NSWindow, AnyObject?) -> Void = { window, sender in
      takeOut(window, out, sender)
      MainActor.assumeIsolated { if window === keyed { keyed = nil; window.resignKey() } }
    }
    standIn("orderOut:", orderOut)
  }

  static func fullKeyboardAccess() {
    let yes: @convention(block) (AnyObject) -> Bool = { _ in true }
    method_setImplementation(class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isFullKeyboardAccessEnabled"))!, imp_implementationWithBlock(yes))
  }

  static let pictures = FileManager.default.temporaryDirectory.appendingPathComponent("T385-pictures")
  /// The page over a plain desk, as it draws itself, ring included.
  static func picture(_ name: String, _ window: NSWindow?, dark: Bool) throws {
    guard let window, let view = window.contentView else { throw Failure(description: "Nothing to picture: \(name)") }
    view.layoutSubtreeIfNeeded()
    guard let page = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: page)
    let size = NSSize(width: view.bounds.width + 60, height: view.bounds.height + 60)
    let sheet = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2, bitsPerSample: 8,
                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    sheet.size = size
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sheet)
    NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
      NSColor.windowBackgroundColor.setFill()
      NSRect(origin: .zero, size: size).fill()
    }
    NSColor.black.setFill()
    NSBezierPath(roundedRect: NSRect(x: 30, y: 30, width: view.bounds.width, height: view.bounds.height), xRadius: 38, yRadius: 38).fill()
    page.draw(in: NSRect(x: 30, y: 30, width: view.bounds.width, height: view.bounds.height))
    try sheet.representation(using: .png, properties: [:])?.write(to: pictures.appendingPathComponent(name + ".png"))
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    noteTheKeyWindow()
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    let store = try ClipStore(directory: makeTemporaryStoreDirectory())
    var ids: [String] = []
    for i in 0..<9 {
      if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("Synthetic note \(i + 1)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id.rawValue) }
    }
    for i in 0..<2 {
      let png = Synthetic.image(width: 360, height: 240, format: .png, seed: UInt64(i + 7))
      if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 20 + i, [(PasteboardTypes.png, .bytes(png))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id.rawValue) }
    }
    try require(ids.count == 11, "Setup: \(ids.count) clips")

    var pasted: [(String, WriteMode)] = [], copied: [[String]] = []
    let app = OrbitApp(environment: LaunchEnvironment()) { id, mode, _, _ in pasted.append((id.rawValue, mode)) }
    let geometry = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)
    var pointer = NSPoint(x: geometry.notchRect.midX, y: 884)
    app.pointerLocation = { pointer }
    app.configureHistoryPanels(store: store, geometry: geometry)
    let hub = OrbitWorkspace.shared, notch = app.workspaceNotch
    let suite = "OrbitShelfKeys." + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    hub.connect(defaults: defaults)
    hub.copyClips = { copied.append($0.map(\.rawValue)) }
    let inbox = hub.data.current!, second = Shelf(id: UUID(), group: inbox.group, name: "Second"), empty = Shelf(id: UUID(), group: "Projects", name: "Empty")
    // Stored out of order: the arrows follow the collections as the page shows them.
    hub.update { record in
      record.shelves += [empty, second]
      for id in ids { record.add(id, to: inbox.id) }
      record.add(ids[3], to: second.id)
      record.selected = inbox.id
    }

    func page() -> NotchShelfPage? { notch.page as? NotchShelfPage }
    func hits(_ part: (NotchHit) -> Bool) -> [NotchHit] {
      page().map(all)?.compactMap { $0 as? NotchHit }.filter(part).sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x } ?? []
    }
    func cards() -> [NotchHit] { hits { $0.accessibilityLabel()?.hasPrefix("Select ") == true } }
    func tabs() -> [NotchHit] { hits { $0.accessibilityLabel()?.hasSuffix(" items") == true } }
    var focus: NSResponder? { notch.surface?.firstResponder }
    /// As AppKit delivers it to the window with the keyboard. False when no window of Orbit's has it.
    @discardableResult func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ characters: String = "") -> Bool {
      guard let window = notch.surface, window.isKeyWindow else { return false }
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                   context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
      if flags.contains(.command), window.performKeyEquivalent(with: event) { return true }
      // AppKit's own delivery drops keys here, because the guard keeps the window from really being key.
      if (window as? OrbitPanel)?.keyInterceptor?(event) != true { window.firstResponder?.keyDown(with: event) }
      return true
    }
    func open(_ page: WorkspaceTool = .shelves) async {
      pointer = NSPoint(x: geometry.notchRect.midX, y: 700)
      notch.navigate?(.tool(page), geometry)
      await pause(350)
    }
    let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126, enter: UInt16 = 36, escape: UInt16 = 53

    // Opening takes nothing, and only shelves and clips take the keyboard on a click.
    await open()
    try require(cards().count == 11 && tabs().count == 2, "Setup: \(cards().count) cards, \(tabs().count) shelves")
    try require(notch.surface?.isKeyWindow == false && keyed == nil, "Opening the shelf took the keyboard")
    try require(notch.surface?.canBecomeKey == true && notch.surface?.becomesKeyOnlyIfNeeded == true, "A click can't give the shelf the keyboard, or any click does")
    try require((cards() + tabs()).allSatisfy(\.needsPanelToBecomeKey), "A click on a clip or shelf doesn't take the keyboard")
    try require(page().map(all)?.compactMap { $0 as? StudyButton }.allSatisfy { !$0.needsPanelToBecomeKey } == true, "Another button takes the keyboard")

    // The shortcut gives it the keyboard, on the shelf that is open.
    app.hotkeyPressed()
    try require(notch.destination == .tool(.shelves) && notch.surface?.isKeyWindow == true, "The shortcut didn't give the shelf the keyboard")
    try require(focus === tabs()[0] && tabs()[0].accessibilityValue() as? String == "Selected", "The keyboard doesn't start on the open shelf")
    try require(tabs()[0].accessibilityLabel() == "Inbox, 11 items" && tabs()[0].accessibilityHelp()?.contains(inbox.group) == true, "A shelf doesn't say its name, count or collection")
    try require(tabs()[0].showsRing && hits(\.showsRing).count == 1, "The shelf with the keyboard has no ring, or another has one")
    for dark in [true, false] { try picture("shelf-\(dark ? "dark" : "light")", notch.surface, dark: dark) }
    // It stays when the pointer leaves, as the panels do in keyboard mode.
    pointer = NSPoint(x: -4900, y: 100)
    notch.onBoundary?(pointer)
    await pause(450)
    try require(notch.surface?.isKeyWindow == true, "The page closed when the pointer left, though the shortcut opened it for the keyboard")

    // Between shelves, into the next collection and back. The ends hold.
    press(left)
    try require(hub.data.current?.id == inbox.id, "← went past the first shelf")
    press(right)
    try require(hub.data.current?.id == second.id && focus === tabs()[1], "→ didn't choose the next shelf, or the keyboard stayed behind")
    press(right)
    try require(hub.data.current?.id == empty.id && tabs().count == 1 && focus === tabs()[0], "→ didn't go on into the next collection")
    press(right)
    try require(hub.data.current?.id == empty.id, "→ went past the last shelf")
    press(down)
    try require(focus === tabs()[0], "↓ on an empty shelf lost the keyboard")
    press(left); press(left)
    try require(hub.data.current?.id == inbox.id && focus === tabs()[0], "← didn't come back")
    await pause(200)

    // Between clips.
    press(down)
    try require(focus === cards()[0], "↓ didn't go to the first clip")
    try require(cards()[0].accessibilityLabel() == "Select text clip" && (cards()[0].accessibilityValue() as? String)?.isEmpty == false, "A clip says no name or value")
    page()?.layoutSubtreeIfNeeded()
    try require(cards()[0].showsRing && hits(\.showsRing).count == 1, "The clip with the keyboard has no ring, or another has one")
    let window = notch.surface!
    keyed = nil
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    try require(hits(\.showsRing).isEmpty, "The ring stays when the keyboard is elsewhere")
    keyed = window
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    try require(cards()[0].showsRing, "The ring didn't come back with the keyboard")
    press(left)
    try require(focus === cards()[0], "← left the first clip")
    press(right); press(right)
    try require(focus === cards()[2], "→ didn't go two clips on")
    for dark in [true, false] { try picture("clip-\(dark ? "dark" : "light")", notch.surface, dark: dark) }
    for _ in 0..<12 { press(right) }
    try require(focus === cards()[10], "→ didn't stop on the last clip")
    let strip = cards()[10].enclosingScrollView!
    try require(strip.contentView.bounds.contains(cards()[10].convert(cards()[10].bounds, to: strip.contentView)), "The clip with the keyboard is out of sight")
    press(left)
    press(up)
    try require(focus === tabs()[0], "↑ didn't go back to the shelf")
    press(enter)
    try require(focus === cards()[9] && pasted.isEmpty, "Return on a shelf didn't go to the clip last used")

    // Copying stays open. A refused key goes on to AppKit and isn't kept.
    press(8, .command, "c")
    try require(copied == [[ids[9]]] && notch.surface?.isKeyWindow == true, "⌘C copied \(copied.count) times, or closed the page")
    copied = []
    for _ in 0..<9 { press(left) }
    press(49, [], " ")
    func selected() -> Int { page().map(all)?.compactMap { ($0 as? NSTextField)?.stringValue }.first { $0.hasSuffix(" selected") }.flatMap { Int($0.prefix(1)) } ?? 0 }
    try require(selected() == 1, "Space didn't select the clip: \(selected())")
    try require(focus === cards()[0], "Space lost the keyboard: on card \(cards().firstIndex { $0 === focus } ?? -1), \(focus.map { String(describing: type(of: $0)) } ?? "nothing")")
    try require(cards()[0].isAccessibilitySelected(), "A selected clip doesn't say so")
    press(right)
    press(49, [], " ")
    press(8, .command, "c")
    try require(copied == [[ids[0], ids[1]]], "⌘C didn't copy the selected clips")
    copied = []

    // A clip that goes away leaves the keyboard on the one in its place.
    hub.update { record in
      let i = record.shelves.firstIndex { $0.id == inbox.id }!
      record.shelves[i].ids.removeAll { $0 == ids[1] }
    }
    try require(cards().count == 10 && focus === cards()[1], "The keyboard got lost with a removed clip")

    // Escape: one step back, then closed and the keyboard given back.
    press(escape)
    try require(notch.surface?.isKeyWindow == true && focus === tabs()[0], "Escape didn't go one step back")
    press(escape)
    try require(notch.surface == nil && notch.rail == nil && keyed == nil, "The second Escape didn't close the notch")

    // Return pastes, with Shift as plain text, with Command it only copies. Each closes the notch.
    for (flags, mode) in [([], .normal), (.shift, .plainText), (.command, .copyOnly)] as [(NSEvent.ModifierFlags, WriteMode)] {
      await open()
      app.hotkeyPressed()
      press(down); press(right)
      press(enter, flags, "\r")
      try require(pasted.count == 1 && pasted[0].0 == ids[2] && pasted[0].1 == mode, "Return with \(flags.rawValue): \(pasted.map(\.1))")
      try require(notch.surface == nil && keyed == nil, "The notch kept the keyboard after a paste")
      pasted = []
    }

    // A click elsewhere closes it; a click on a clip alone leaves the pointer in charge.
    await open()
    app.hotkeyPressed()
    keyed = nil
    notch.surface?.resignKey()
    try require(notch.surface == nil, "The page stayed after the keyboard went elsewhere")
    await open()
    notch.surface?.makeKeyAndOrderFront(nil)
    cards()[1].performClick(nil)
    try require(focus === cards()[1] && cards()[1].isAccessibilitySelected(), "A click didn't put the keyboard on its clip")
    press(right)
    try require(focus === cards()[2], "→ after a click didn't go on from there")
    tabs()[1].performClick(nil)
    try require(hub.data.current?.id == second.id && focus === tabs()[1], "A click on a shelf didn't put the keyboard there")

    // Going to another page gives it back, and the queue keeps its own rules.
    hub.update { $0.queue = Array(ids[0..<3]) }
    await open(.queue)
    try require(notch.surface?.isKeyWindow == false && keyed == nil, "The queue opened with the shelf's keyboard")
    notch.surface?.makeKeyAndOrderFront(nil)
    let order = hub.data.queue
    page()?.takeQueueKey(right)
    try require(hub.data.queue == order, "→ changed the queue")
    press(escape)
    try require(notch.surface == nil, "Escape in the queue no longer closes at once")

    // Pressed again on a shelf, the shortcut opens the history, as it always did from there.
    await open()
    app.hotkeyPressed()
    app.hotkeyPressed()
    await pause(300)
    try require(notch.surface == nil && notch.rail != nil, "The second press didn't open the history")
    app.hotkeyPressed()
    notch.close?()
    await pause(300)

    /// The keyboard moved by something other than the page's own arrows.
    func focusElsewhere(_ store: ClipStore, _ hub: OrbitWorkspace) async throws {
      let list = Array(ids[0..<8])
      func start() async {
        notch.close?()
        await pause(200)
        pasted = []; copied = []
        hub.update { record in
          let i = record.shelves.firstIndex { $0.id == inbox.id }!
          record.shelves[i].ids = list
          record.selected = inbox.id
          record.queue = []
        }
        await open()
        app.hotkeyPressed()
        press(down)
      }
      func button(_ name: String, on card: Int) -> NSButton {
        all(cards()[card].superview!).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel()?.hasPrefix(name) == true }!
      }
      func shelf() -> [String] { hub.data.shelves.first { $0.id == inbox.id }!.ids }

      // As VoiceOver does it, then as Tab does with keyboard navigation on.
      await start()
      cards()[2].setAccessibilityFocused(true)
      try require(focus === cards()[2], "Setup: accessibility didn't move the focus")
      press(8, .command, "c")
      expect(copied == [[list[2]]], "After an accessibility focus ⌘C copied another clip")
      press(enter, [], "\r")
      expect(pasted.map(\.0) == [list[2]], "After an accessibility focus Return pasted clip \(pasted.first.flatMap { list.firstIndex(of: $0.0) } ?? -1)")
      // The page drawn again before any key: the focus stays on the clip it was moved to.
      await start()
      cards()[2].setAccessibilityFocused(true)
      let drawn = cards()[2]
      hub.update { $0.queue = [list[7]] }
      await pause(200)
      try require(cards()[2] !== drawn, "Setup: the page wasn't drawn again")
      expect(focus === cards()[2], "A redraw moved the keyboard from clip 2 to \(cards().firstIndex { $0 === focus } ?? -1)")
      await start()
      fullKeyboardAccess()
      notch.surface!.recalculateKeyViewLoop()
      let from = focus
      for _ in 0..<12 where focus === from || !cards().contains(where: { $0 === focus }) { notch.surface!.selectNextKeyView(nil) }
      let tabbed = cards().firstIndex { $0 === focus } ?? -1
      try require(tabbed > 0, "Setup: Tab didn't reach another clip, but \(focus.map { String(describing: type(of: $0)) } ?? "nothing")")
      press(enter, [], "\r")
      expect(pasted.map(\.0) == [list[tabbed]], "After Tab to clip \(tabbed) Return pasted clip \(pasted.first.flatMap { list.firstIndex(of: $0.0) } ?? -1)")
      await start()
      cards()[2].setAccessibilityFocused(true)
      press(right)
      expect(focus === cards()[3], "→ didn't go on from the clip that has the focus")
      tabs()[1].setAccessibilityFocused(true)
      press(enter, [], "\r")
      await pause(200)
      expect(pasted.isEmpty && hub.data.current?.id == second.id && focus === cards().first, "Return on another shelf's tab didn't open that shelf")

      await start()
      tabs()[1].setAccessibilityFocused(true)
      press(49, [], " ")
      expect(hub.data.current?.id == second.id && focus === tabs()[1], "Space on another shelf's tab didn't choose it")

      // A card's own buttons keep their keys.
      await start()
      button("Remove", on: 2).setAccessibilityFocused(true)
      press(enter, [], "\r")
      expect(pasted.isEmpty, "Return on Remove pasted a clip")
      if notch.surface == nil { await start(); button("Remove", on: 2).setAccessibilityFocused(true) }
      press(49, [], " ")
      expect(shelf() == list.filter { $0 != list[2] }, "Space on Remove left \(shelf().count) of \(list.count) clips")
      expect(focus === cards()[2], "After Remove the keyboard isn't on the clip in its place")
      await start()
      button("Add to queue", on: 1).setAccessibilityFocused(true)
      press(49, [], " ")
      expect(hub.data.queue == [list[1]] && focus === cards()[1], "Space on a clip's queue button didn't queue it, or lost the place")

      // The row stays where it was scrolled when something else on the page changes.
      await start()
      let row = cards()[0].enclosingScrollView!
      let end = NSPoint(x: row.documentView!.frame.width - row.contentView.bounds.width, y: 0)
      row.contentView.scroll(to: end)
      try require(end.x > 200, "Setup: the row doesn't scroll")
      let last = button("Add to queue", on: 7)
      _ = last.sendAction(last.action, to: last.target)
      expect(hub.data.queue == [list[7]] && abs(row.contentView.bounds.minX - end.x) < 1, "The row jumped from \(end.x) to \(row.contentView.bounds.minX)")

      // The clip with the keyboard becomes another, whose card has to be read first.
      await start()
      press(right); press(right)
      guard case .stored(let whole) = try store.ingest(RecordingSnapshot(changeCount: 40, [(PasteboardTypes.plainText, .text("Synthetic whole"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw Failure(description: "Setup: no clip") }
      hub.join([ItemID(list[2]): whole])
      press(enter, [], "\r")
      expect(pasted.isEmpty, "Return pasted another clip while the wanted one was being read")
      await pause(300)
      expect(focus === (cards().count > 2 ? cards()[2] : nil), "The keyboard went to clip \(cards().firstIndex { $0 === focus } ?? -1) while the wanted one was being read")
      if notch.surface != nil { pasted = []; press(enter, [], "\r") }
      expect(pasted.map(\.0) == [whole.rawValue], "Return didn't paste the clip that took its place")
      // One that can't be read at all doesn't hold the keyboard.
      await start()
      press(right); press(right)
      hub.join([ItemID(list[2]): ItemID("00000000-0000-0000-0000-000000000000")])
      await pause(300)
      expect(focus === cards().first || focus === cards()[1], "A clip that can't be read keeps the keyboard")
      notch.close?()
      await pause(200)
    }

    // Right to left: the page and its arrows are mirrored.
    hub.update { $0.selected = inbox.id }
    await open()
    let ltr = cards()[0].convert(cards()[0].bounds, to: page())
    page()?.userInterfaceLayoutDirection = .rightToLeft
    notch.refresh()
    app.hotkeyPressed()
    let width = page()!.bounds.width
    try require(tabs().first?.accessibilityLabel()?.hasPrefix("Second") == true && focus === tabs().last, "The shelves aren't mirrored")
    press(left)
    try require(hub.data.current?.id == second.id, "← isn't forward from right to left")
    press(right)
    await pause(200)
    press(down)
    page()?.layoutSubtreeIfNeeded()
    let first = (focus as? NSView).map { $0.convert($0.bounds, to: page()) } ?? .zero
    try require(focus === cards().last && abs(first.maxX - (width - ltr.minX)) < 1, "The first clip isn't at the right: \(first) for \(ltr)")
    press(left)
    try require(focus === cards()[cards().count - 2], "← didn't go to the next clip from right to left")
    for dark in [true, false] { try picture("rtl-\(dark ? "dark" : "light")", notch.surface, dark: dark) }
    press(escape); press(escape)
    try require(notch.surface == nil, "Escape doesn't close from right to left")
    try await focusElsewhere(store, hub)
    try require(faults.isEmpty, faults.joined(separator: " / "))
    print("Pictures: \(pictures.lastPathComponent)")
  }
}

private extension NotchShelfPage {
  func takeQueueKey(_ code: UInt16) {
    keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window?.windowNumber ?? 0,
                                   context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
  }
}
