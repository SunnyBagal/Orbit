import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport

/// Keep in Dock: Orbit is an ordinary app with an icon in the Dock from launch on, with or without a
/// window. The policy is recorded, never set, so nothing reaches the real Dock.
@main
@MainActor
enum StayInDockAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    guard condition else { throw Failure(description: message()) }
  }

  static func main() {
    do { try requireOrbitGuard() } catch { print("FAIL no guard"); exit(1) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    standInForTheKeyWindow()
    let checks: [(String, () throws -> Void)] = [
      ("closing the last window keeps the icon and gives the focus back", closing),
      ("a click on the icon still knows the app that was in front", dockClick),
      ("the switch works at once, and off is as before", switching),
      ("the switch is on for everyone and is kept", setting),
      ("a launch shows the icon, no window, and takes no focus", launch),
      ("the icon opens the Library where it was, on its page", reopening),
      ("without a window the menu opens the Library", openLibrary),
      ("the switch in Settings changes the running app", liveSwitch),
      ("only the real app may stay in the Dock", onlyTheApp),
      ("the panels' keys reach them past the main menu", panelKeys),
      ("⌘C on a shelf comes before the main menu's Copy", { try pageKeys(queue: false) }),
      ("⌘Z in the queue comes before the main menu's Undo", { try pageKeys(queue: true) }),
      ("the shortcut opens the panels without bringing Orbit forward", shortcut),
    ]
    var failed = 0
    for (name, check) in checks {
      do { try check(); print("PASS " + name) } catch { failed += 1; print("MISS \(name): \(error)") }
    }
    cost()
    print("NOT COVERED a panel that truly has the keyboard: press ⌘P, ⌘1 and Escape in the history panel and ⌘C on a shelf by hand")
    print("CHECKS \(checks.count - failed) passed, \(failed) missed")
    if failed > 0 { exit(1) }
  }

  // MARK: Stand-ins

  static func spin(_ seconds: TimeInterval = 0.1) { RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds)) }

  /// The guard lets no window become key, so the probe says which one is. Everything after that is
  /// AppKit's own, in the order of a real key press: `NSApp.sendEvent` asks `_keyWindow`, offers it a
  /// ⌘ key as a key equivalent, then the main menu, and only then sends it the event. `keyWindow` names
  /// the same window: AppKit counts the app as active while a non-activating panel has the keyboard.
  /// NOT covered: a panel that truly has the keyboard, and macOS bringing the key press to Orbit while
  /// another app is in front. That takes a person: ⌘P, ⌘1 and Escape in the history panel, ⌘C on a shelf.
  static var keyed: NSWindow?
  /// AppKit offers a key window the ⌘ key first only if that window also looks key. A real one does:
  /// `becomeKeyWindow` calls `acquireKeyAppearance`, for a non-activating panel too.
  static var looksKey = true
  static func standInForTheKeyWindow() {
    let key: @convention(block) (AnyObject) -> NSWindow? = { _ in MainActor.assumeIsolated { keyed } }
    for name in ["_keyWindow", "keyWindow"] {
      guard let method = class_getInstanceMethod(NSApplication.self, NSSelectorFromString(name)) else {
        print("FAIL this macOS has no \(name)")
        exit(1)
      }
      method_setImplementation(method, imp_implementationWithBlock(key))
    }
    let isKey: @convention(block) (AnyObject) -> Bool = { window in MainActor.assumeIsolated { window === keyed } }
    method_setImplementation(class_getInstanceMethod(NSWindow.self, NSSelectorFromString("isKeyWindow"))!,
                             imp_implementationWithBlock(isKey))
    let looks: @convention(block) (AnyObject) -> Bool = { window in MainActor.assumeIsolated { looksKey && window === keyed } }
    guard let method = class_getInstanceMethod(NSWindow.self, NSSelectorFromString("hasKeyAppearance")) else {
      print("FAIL this macOS has no hasKeyAppearance")
      exit(1)
    }
    method_setImplementation(method, imp_implementationWithBlock(looks))
  }

  static func makeWindow() -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 300, height: 200),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.orderFront(nil)
    return window
  }

  /// Two ordinary apps that happen to run. Only their identity is used.
  static func ordinaryApps() throws -> [NSRunningApplication] {
    let apps = NSWorkspace.shared.runningApplications.filter {
      $0 != .current && !$0.isTerminated && $0.activationPolicy == .regular
    }
    try require(apps.count >= 2, "Needs two ordinary apps")
    return apps
  }

  @MainActor final class Presence {
    var applied: [NSApplication.ActivationPolicy] = [], focused: [NSRunningApplication?] = [], active = false
    let center = NotificationCenter()
    lazy var presence = AppPresence(apply: { [unowned self] in applied.append($0) },
                                    returnFocus: { [unowned self] in focused.append($0) },
                                    isActive: { [unowned self] in active }, activations: center)
    func front(_ app: NSRunningApplication) {
      active = app == .current
      center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                  userInfo: [NSWorkspace.applicationUserInfoKey: app])
    }
    func open() -> NSWindow {
      presence.willOpenWindow(frontmost: active ? .current : nil)
      let window = makeWindow()
      presence.didOpenWindow(window)
      active = true
      return window
    }
  }

  // MARK: The rule

  static func closing() throws {
    let apps = try ordinaryApps(), fake = Presence(), presence = fake.presence
    presence.setKeepsInDock(true, frontmost: apps[0])
    try require(fake.applied == [.regular] && fake.focused.isEmpty, "Starting applied \(fake.applied), focus \(fake.focused)")
    for round in 1...2 {
      let window = fake.open()
      window.close()
      spin()
      try require(fake.focused.count == round && fake.focused.last! == apps[0], "Close \(round) gave the focus to \(fake.focused)")
      fake.active = false
      presence.appDidResignActive()
      try require(fake.applied == [.regular], "Close \(round) changed the icon: \(fake.applied)")
    }
    let behind = fake.open()
    fake.active = false
    behind.close()
    spin()
    try require(fake.applied == [.regular] && fake.focused.count == 2, "Closing behind another app did \(fake.applied), \(fake.focused.count)")
  }

  static func dockClick() throws {
    let apps = try ordinaryApps(), fake = Presence(), presence = fake.presence
    presence.setKeepsInDock(true, frontmost: apps[0])
    // No window is open while the person changes apps; then the Dock makes Orbit active first.
    fake.front(apps[1])
    fake.front(.current)
    let window = fake.open()
    try require(presence.previousApp == apps[1], "Paste Next would go to \(String(describing: presence.previousApp?.processIdentifier))")
    window.close()
    spin()
    try require(fake.focused.count == 1 && fake.focused[0] == apps[1], "The focus went to another app than the last one")
  }

  static func switching() throws {
    let fake = Presence(), presence = fake.presence
    presence.setKeepsInDock(true, frontmost: nil)
    presence.setKeepsInDock(false, frontmost: nil)
    presence.setKeepsInDock(true, frontmost: nil)
    try require(fake.applied == [.regular, .accessory, .regular], "The switch without a window did \(fake.applied)")

    fake.applied = []
    let window = fake.open()
    presence.setKeepsInDock(false, frontmost: .current)
    try require(fake.applied.isEmpty, "Off with the Library open took its icon: \(fake.applied)")
    window.close()
    spin()
    try require(fake.applied.isEmpty && presence.awaitingResign, "Off left ⌘-Tab while Orbit was active")
    fake.active = false
    presence.appDidResignActive()
    try require(fake.applied == [.accessory], "Off kept the icon after the close: \(fake.applied)")

    fake.applied = []
    presence.setKeepsInDock(true, frontmost: nil)
    fake.active = true
    presence.setKeepsInDock(false, frontmost: .current)
    try require(fake.applied == [.regular] && presence.awaitingResign, "Off in the active app did \(fake.applied)")
    presence.appDidResignActive()
    try require(fake.applied == [.regular, .accessory], "Off never took the icon: \(fake.applied)")
  }

  // MARK: The setting

  static func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
    let suite = "stay-in-dock-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    try body(defaults)
  }

  static func setting() throws {
    try withDefaults { defaults in
      let settings = AppSettings(defaults: defaults)
      try require(settings.values.keepInDock, "A new user starts without the icon")
      var changes = 0
      settings.onKeepInDockChange = { changes += 1 }
      settings.values.plainTextDefault = true
      settings.values.keepInDock = false
      try require(changes == 1, "\(changes) changes were told")
      try require(!AppSettings(defaults: defaults).values.keepInDock, "The choice was not kept")
      // Settings saved before the switch existed.
      guard let saved = defaults.data(forKey: "OrbitSettings"),
            var old = try PropertyListSerialization.propertyList(from: saved, format: nil) as? [String: Any],
            old.removeValue(forKey: "keepInDock") != nil else { throw Failure(description: "No saved switch") }
      defaults.set(try PropertyListSerialization.data(fromPropertyList: old, format: .binary, options: 0), forKey: "OrbitSettings")
      let again = AppSettings(defaults: defaults)
      try require(again.values.keepInDock && again.values.plainTextDefault, "Older settings lost the icon or the rest")
    }
  }

  // MARK: The app

  @MainActor final class Person {
    var policies: [NSApplication.ActivationPolicy] = [], pasted = 0, hotkey: (() -> Void)?
    /// True while launching: no agent sweep.
    var bench = true
    let app: OrbitApp, settings: AppSettings, store: () -> ClipStore?
    private var captures: [CaptureService] = []

    init(_ defaults: UserDefaults, mayStay: Bool = true, clips: Int = 0) throws {
      let folder = try makeTemporaryStoreDirectory("stay-in-dock"), settings = AppSettings(defaults: defaults)
      let board = NSPasteboard(name: .init("org.example.orbit.test." + UUID().uuidString))
      var opened: ClipStore?
      weak var me: Person?
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }
      environment.makeSettings = { settings }
      environment.ordinaryStore = folder
      environment.openBenchStore = { nil }
      environment.isBenchLaunch = { me?.bench ?? true }
      environment.openStore = { directory, values in
        let store = try ClipStore(directory: directory, settings: values)
        for i in 0..<clips {
          _ = try store.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("Synthetic note \(i + 1)"))]),
                               context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date()))
        }
        opened = store
        return store
      }
      environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: board) }
      environment.startCapture = { _ in }
      environment.startDrops = { _ in }
      environment.registerHotkey = { me?.hotkey = $0 }
      environment.requestAccessibility = {}
      environment.dismissAccessibilityWelcome = {}
      environment.explainUnavailable = { _ in false }
      environment.frontmostApp = { nil }
      environment.mayStayInDock = mayStay
      environment.applyPolicy = { policy, menu in
        me?.policies.append(policy)
        NSApp.mainMenu = policy == .regular ? menu : nil
        return true
      }
      self.settings = settings
      store = { opened }
      app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in me?.pasted += 1 })
      me = self
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      bench = false
    }

    var library: NSWindow? { NSApp.windows.first { $0.title == "Soltro" && $0.isVisible } }
    var titled: [NSWindow] { NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) } }
    @discardableResult func clickIcon() -> Bool { app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: library != nil) }
    func end() {
      library?.close()
      StayInDockAppProbe.keyed = nil
      StayInDockAppProbe.spin()
      NSApp.mainMenu = nil
    }
  }

  static func with(mayStay: Bool = true, clips: Int = 0, prepare: (UserDefaults) -> Void = { _ in },
                   _ body: (Person) throws -> Void) throws {
    try withDefaults { defaults in
      prepare(defaults)
      let person = try Person(defaults, mayStay: mayStay, clips: clips)
      defer { person.end() }
      try body(person)
    }
  }

  static func launch() throws {
    let before = orbitActivationRequests()
    try with { person in
      spin(0.4)
      try require(person.store() != nil, "The history didn't open")
      try require(person.policies == [.regular], "The launch applied \(person.policies)")
      try require(person.titled.isEmpty, "The launch opened \(person.titled.map(\.title))")
      try require(orbitActivationRequests() == before, "The launch asked for the focus")
    }
    try with(prepare: { AppSettings(defaults: $0).values.keepInDock = false }) { person in
      try require(person.policies.isEmpty, "Switched off, the launch applied \(person.policies)")
    }
  }

  static func reopening() throws {
    try with { person in
      try require(person.clickIcon(), "The click on the icon wasn't handled")
      guard let first = person.library else { throw Failure(description: "The icon opened nothing") }
      let place = first.frame.offsetBy(dx: 24, dy: 12).insetBy(dx: 30, dy: 20)
      first.setFrame(place, display: false)
      spin()
      let kept = first.frame
      first.close()
      spin()
      try require(person.library == nil && person.policies == [.regular], "The close did \(person.policies)")
      person.clickIcon()
      guard let second = person.library else { throw Failure(description: "The icon opened nothing the second time") }
      try require(second.frame == kept, "The Library came back at \(second.frame), not \(kept)")

      // Settings from the menu; a click on the icon then only brings the window forward.
      guard let settings = item("Settings…") else { throw Failure(description: "No Settings in the menu") }
      _ = settings.target?.perform(settings.action, with: nil)
      spin()
      let title = pageTitle(second)
      person.clickIcon()
      spin()
      try require(person.library === second && pageTitle(second) == title, "The icon changed the open page")
      try require(title != nil, "Settings didn't open")
    }
  }

  /// The Settings page, by the switch only it has.
  static func pageTitle(_ window: NSWindow) -> String? {
    views(NSSwitch.self, in: window.contentView).compactMap { $0.accessibilityLabel() }.first { $0 == "Keep in Dock" }
  }

  static func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
    guard let view else { return [] }
    return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
  }

  static func item(_ title: String) -> NSMenuItem? {
    NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] }.first { $0.title == title }
  }

  static func openLibrary() throws {
    try with { person in
      guard let open = item("Open Library"), let main = open.target as? OrbitMainMenu else { throw Failure(description: "No Open Library") }
      try require(main.validateMenuItem(open), "Open Library is off with no window")
      _ = main.perform(open.action, with: nil)
      try require(person.library != nil, "Open Library opened nothing")
    }
  }

  static func liveSwitch() throws {
    try with { person in
      person.settings.values.keepInDock = false
      try require(person.policies == [.regular, .accessory], "Off without a window did \(person.policies)")
      person.settings.values.keepInDock = true
      try require(person.policies.last == .regular && person.policies.count == 3, "On did \(person.policies)")

      // The switch the person clicks, in the Library's Settings.
      person.clickIcon()
      _ = item("Settings…").flatMap { $0.target?.perform($0.action, with: nil) }
      spin()
      guard let toggle = views(NSSwitch.self, in: person.library?.contentView).first(where: { $0.accessibilityLabel() == "Keep in Dock" }) else {
        throw Failure(description: "No Keep in Dock in Settings, General")
      }
      try require(toggle.state == .on, "The switch is drawn off")
      toggle.state = .off
      toggle.sendAction(toggle.action, to: toggle.target)
      try require(!person.settings.values.keepInDock && person.policies.count == 3, "Off with the Library open did \(person.policies)")
      person.library?.close()
      spin()
      try require(person.policies.last == .accessory && person.policies.count == 4, "The close after it did \(person.policies)")
    }
  }

  static func onlyTheApp() throws {
    try require(!LaunchEnvironment().mayStayInDock, "A probe that launches Orbit would put it in the Dock")
    try with(mayStay: false) { person in
      person.settings.values.keepInDock = false
      person.settings.values.keepInDock = true
      try require(person.policies.isEmpty, "It applied \(person.policies)")
    }
  }

  // MARK: The panels

  static func key(_ code: Int, _ flags: NSEvent.ModifierFlags, _ characters: String, _ window: NSWindow) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                     windowNumber: window.windowNumber, context: nil, characters: characters,
                     charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code))!
  }

  static let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
  /// Every key the notch panels answer to in `sendEvent`, as `PinShortcuts` and `SearchBar` read them, and ⌘F.
  /// ⌘C on a shelf and ⌘Z in the queue are in the menu too: `pageKeys` presses them on the real pages.
  static let panelShortcuts: [(String, Int, NSEvent.ModifierFlags, String)] =
    digits.enumerated().map { ("⌘\($0 + 1)", $1, .command, "\($0 + 1)") } + [
      ("⌘P", kVK_ANSI_P, .command, "p"), ("⌘Y", kVK_ANSI_Y, .command, "y"), ("⌘E", kVK_ANSI_E, .command, "e"),
      ("⌘⌫", kVK_Delete, .command, "\u{7f}"), ("⌘F", kVK_ANSI_F, .command, "f"),
      ("⌥⌘↑", kVK_UpArrow, [.command, .option], "\u{f700}"), ("⌥⌘↓", kVK_DownArrow, [.command, .option], "\u{f701}"),
      ("⌘↩", kVK_Return, .command, "\r"), ("↩", kVK_Return, [], "\r"), ("esc", kVK_Escape, [], "\u{1b}"), ("a", kVK_ANSI_A, [], "a"),
    ]

  /// Sends each key the way AppKit does, through the app: the main menu may take it before the panel.
  static func panelKeys() throws {
    var opened: [String] = []
    let main = OrbitMainMenu(openSettings: { opened.append("Settings") }, openLibrary: { opened.append("Library") })
    let panel = OrbitPanel.make(frame: NSRect(x: -5000, y: -5000, width: 300, height: 200), color: .black, grain: 0)
    panel.acceptsKeyboard = true
    var got: [UInt16] = []
    panel.keyInterceptor = { got.append($0.keyCode); return true }
    panel.orderFrontRegardless()
    keyed = panel
    defer { keyed = nil; NSApp.mainMenu = nil; panel.close() }
    for menu in [nil, main.menu] {
      NSApp.mainMenu = menu
      for (name, code, flags, characters) in panelShortcuts {
        got = []
        NSApp.sendEvent(key(code, flags, characters, panel))
        try require(got == [UInt16(code)], "\(name) reached the panel \(got.count) times \(menu == nil ? "without" : "with") the menu")
      }
    }
    // The menu takes each of its own keys, also one whose item is disabled: then AppKit only beeps.
    // So the history panel may use none of them, and from a panel they do nothing.
    let menuKeys = ["q": kVK_ANSI_Q, "w": kVK_ANSI_W, "m": kVK_ANSI_M, ",": kVK_ANSI_Comma, "o": kVK_ANSI_O, "z": kVK_ANSI_Z,
                    "x": kVK_ANSI_X, "c": kVK_ANSI_C, "v": kVK_ANSI_V, "a": kVK_ANSI_A]
    let inMenu = Set(main.menu.items.flatMap { $0.submenu?.items ?? [] }.map { $0.keyEquivalent.lowercased() }.filter { !$0.isEmpty })
    try require(inMenu == Set(menuKeys.keys), "The menu has other keys than this check: \(inMenu.sorted())")
    for (characters, code) in menuKeys {
      got = []
      let event = key(code, .command, characters, panel)
      try require(SearchBar.action(for: event, query: "") == nil, "The history panel uses ⌘\(characters), which the menu takes first")
      NSApp.sendEvent(event)
      try require(got.isEmpty, "⌘\(characters) is in the menu and still reached the panel")
    }
    try require(opened.isEmpty && panel.isVisible, "From a panel, the menu opened \(opened)")
  }

  /// The first clip that a page shows.
  static func card(in view: NSView) -> NSView? {
    if let button = view as? NSButton, !button.isHiddenOrHasHiddenAncestor, button.accessibilityLabel()?.hasPrefix("Select ") == true { return button }
    for child in view.subviews { if let found = card(in: child) { return found } }
    return nil
  }

  /// ⌘C on a shelf and ⌘Z in the queue, on the real pages: as key equivalents they come before the menu's Copy and Undo.
  static func pageKeys(queue: Bool) throws {
    try withDefaults { defaults in
      let hub = OrbitWorkspace.shared
      hub.connect(defaults: defaults)
      let store = try ClipStore(directory: makeTemporaryStoreDirectory("stay-in-dock-pages"))
      var ids: [String] = []
      for i in 1...2 {
        guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: i, [(PasteboardTypes.plainText, .text("Synthetic note \(i)"))]),
          context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw Failure(description: "Setup: no clip") }
        ids.append(id.rawValue)
      }
      guard let shelf = hub.data.current else { throw Failure(description: "Setup: no shelf") }
      let copyBefore = hub.copyClips
      var copied: [[String]] = []
      hub.copyClips = { copied.append($0.map(\.rawValue)) }
      hub.update { record in
        for id in ids { record.add(id, to: shelf.id) }
        record.queue = ids
      }
      let main = OrbitMainMenu(openSettings: {}, openLibrary: {})
      defer {
        keyed = nil; NSApp.mainMenu = nil
        hub.copyClips = copyBefore
        hub.update { $0.queue = []; for i in $0.shelves.indices { $0.shelves[i].ids = [] } }
      }
      let page = NotchShelfPage(store: store, queue: queue), size = NSSize(width: 760, height: page.height(for: 760))
      let panel = OrbitPanel.make(frame: NSRect(origin: NSPoint(x: -5000, y: -5000), size: size), color: .black, grain: 0)
      defer { panel.close() }
      panel.acceptsKeyboard = true
      if !queue { panel.keyInterceptor = { [weak page] in page?.handleShelfKey($0) ?? false } } // as WorkspaceNotch does
      page.frame = NSRect(origin: .zero, size: size)
      panel.contentView!.addSubview(page)
      page.layoutSubtreeIfNeeded()
      page.refresh()
      panel.orderFrontRegardless()
      keyed = panel
      for _ in 0..<100 where card(in: page) == nil { spin(0.05) }
      guard let card = card(in: page), panel.makeFirstResponder(card) else { throw Failure(description: "Setup: no clip on the \(queue ? "queue" : "shelf")") }

      /// How often the page did its own work for one press.
      @MainActor func press(_ send: @MainActor (NSEvent) -> Void) throws -> Int {
        guard queue else {
          copied = []
          send(key(kVK_ANSI_C, .command, "c", panel))
          return copied.count
        }
        hub.editQueue { $0.removeLast() }
        page.refresh()
        try require(hub.data.queue.count == 1, "Setup: \(hub.data.queue.count) in the queue")
        send(key(kVK_ANSI_Z, .command, "z", panel))
        defer { hub.update { $0.queue = ids }; page.refresh() }
        return hub.data.queue == ids ? 1 : 0
      }
      let name = queue ? "⌘Z in the queue" : "⌘C on a shelf"
      // Each cause by itself: the page is asked and says yes, then the whole way without and with the menu.
      let direct = try press { _ = panel.performKeyEquivalent(with: $0) }
      let without = try press { NSApp.sendEvent($0) }
      NSApp.mainMenu = main.menu
      let with = try press { NSApp.sendEvent($0) }
      looksKey = false
      let notLooking = try press { NSApp.sendEvent($0) }
      looksKey = true
      print("FACT \(name): the window asked directly \(direct), no menu \(without), menu \(with), menu and a window that doesn't look key \(notLooking)")
      try require(direct == 1, "\(name): the page wasn't asked or said no")
      try require(without == 1, "\(name) worked \(without) times without the menu")
      try require(with == 1, "\(name) worked \(with) times with the menu")
    }
  }

  static func historyPanel() -> OrbitPanel? {
    NSApp.windows.compactMap { $0 as? OrbitPanel }.first { $0.accessibilityLabel() == "Soltro Text History" && $0.isVisible }
  }

  static func shortcut() throws {
    try with(clips: 3) { person in
      let before = orbitActivationRequests()
      person.hotkey?()
      guard let panel = historyPanel() else { throw Failure(description: "The shortcut opened no panel") }
      keyed = panel
      spin(0.5)
      try require(panel.styleMask.contains(.nonactivatingPanel) && orbitActivationRequests() == before, "The panel asked for the focus")
      try require(person.policies == [.regular], "The panel changed the icon: \(person.policies)")
      NSApp.sendEvent(key(kVK_ANSI_P, .command, "p", panel))
      spin(0.3)
      try require(try person.store()?.pins(.text).count == 1, "⌘P pinned nothing with the main menu there")
      NSApp.sendEvent(key(kVK_ANSI_C, .command, "c", panel))
      spin(0.1)
      try require(person.pasted == 0 && historyPanel() === panel, "⌘C did something to the history panel")
      NSApp.sendEvent(key(kVK_ANSI_1, .command, "1", panel))
      spin(0.3)
      try require(person.pasted == 1, "⌘1 pasted \(person.pasted) times with the main menu there")
      person.hotkey?()
      guard let again = historyPanel() else { throw Failure(description: "The shortcut opened no panel the second time") }
      keyed = again
      spin(0.5)
      NSApp.sendEvent(key(kVK_Escape, [], "\u{1b}", again))
      spin(0.4)
      try require(historyPanel() == nil && NSApp.mainMenu != nil, "Escape left the panel open, or the main menu wasn't there")
    }
  }

  // MARK: What it costs, in this process

  static func footprint() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let ok = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return ok == KERN_SUCCESS ? Double(info.phys_footprint) / 1024 : 0
  }

  /// Only printed. The Dock's own part (the real policy) can't be measured here.
  static func cost() {
    let start = footprint()
    let main = OrbitMainMenu(openSettings: {})
    NSApp.mainMenu = main.menu
    spin(0.5)
    print(String(format: "COST main menu %.0f KB", footprint() - start))
    NSApp.mainMenu = nil
    try? with(clips: 50) { person in
      let menu = main.menu
      var times: [Bool: [Double]] = [:]
      for round in 0..<40 {
        let on = round % 2 == 0
        NSApp.mainMenu = on ? menu : nil
        spin(0.05)
        let begun = ContinuousClock.now
        person.hotkey?()
        let took = begun.duration(to: .now)
        guard let panel = historyPanel() else { print("COST the panel didn't open"); return }
        if round >= 4 { times[on, default: []].append(Double(took.components.attoseconds) / 1e15) }
        keyed = panel
        spin(0.1)
        NSApp.sendEvent(key(kVK_Escape, [], "\u{1b}", panel))
        keyed = nil
        spin(0.4)
      }
      for on in [false, true] {
        let all = (times[on] ?? []).sorted()
        guard !all.isEmpty else { continue }
        print(String(format: "COST panels open, %@ the main menu: median %.2f ms, max %.2f ms, %d times",
                     on ? "with" : "without", all[all.count / 2], all.last!, all.count))
      }
    }
  }
}
