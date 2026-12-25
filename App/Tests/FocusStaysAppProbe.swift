import AppKit
import ClipCore
import ClipCoreTestSupport

/// The keyboard and the Dock icon stay with what is open: Settings in its own window, Quick Look, and the
/// notch's queue after its last clip or its Undo went. Prints BAD where the app is wrong.
/// Synthetic clips, off screen, own stores and defaults. The policy is recorded, never set.
@main @MainActor
enum FocusStaysAppProbe {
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

  static func main() {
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

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    try standIns()
    /// One part that can't go on doesn't hide the others.
    func part(_ name: String, _ run: () async throws -> Void) async {
      do { try await run() } catch { check(false, "\(name) stopped", "\(error)") }
    }
    await part("Settings without a history") { try await settingsAlone() }
    await part("the Library and Settings") { try await twoWindows() }
    LibraryWindow.benchOffscreen = true
    await part("Quick Look") { try await quickLook() }
    await part("the notch's queue") { try await queue() }
  }

  // MARK: Stand-ins

  /// The guard lets no window become key and never brings Orbit to the front, so the probe says what is.
  static var keyed: NSWindow?, inFront = false
  /// The app in front, and those Orbit handed the focus to. Nothing real is ever brought forward.
  static var front: NSRunningApplication?, handedTo: [NSRunningApplication] = []
  static func standIns() throws {
    let isKey: @convention(block) (AnyObject) -> Bool = { window in MainActor.assumeIsolated { window === keyed } }
    method_setImplementation(class_getInstanceMethod(NSWindow.self, NSSelectorFromString("isKeyWindow"))!, imp_implementationWithBlock(isKey))
    let isActive: @convention(block) (AnyObject) -> Bool = { _ in MainActor.assumeIsolated { inFront } }
    method_setImplementation(class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isActive"))!, imp_implementationWithBlock(isActive))
    guard let activate = class_getInstanceMethod(NSRunningApplication.self, NSSelectorFromString("activateFromApplication:options:")),
          let yield = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("yieldActivationToApplication:")),
          let frontmost = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("frontmostApplication")) else { throw Failure(what: "no stand-in for the focus") }
    let handOver: @convention(block) (NSRunningApplication, NSRunningApplication, UInt) -> Bool = { app, _, _ in
      MainActor.assumeIsolated { handedTo.append(app); front = app; inFront = false }
      return true
    }
    method_setImplementation(activate, imp_implementationWithBlock(handOver))
    let nothing: @convention(block) (AnyObject, AnyObject) -> Void = { _, _ in }
    method_setImplementation(yield, imp_implementationWithBlock(nothing))
    let inFrontNow: @convention(block) (AnyObject) -> NSRunningApplication? = { _ in MainActor.assumeIsolated { front } }
    method_setImplementation(frontmost, imp_implementationWithBlock(inFrontNow))
  }

  /// Orbit as it launches, with Keep in Dock off, so the icon is there only for a window.
  @MainActor final class Person {
    struct NoHistory: Error {}
    var policies: [NSApplication.ActivationPolicy] = [], pasted = 0, bench = true
    let app: OrbitApp
    private(set) var clip: ItemID?

    init(_ defaults: UserDefaults, history: Bool) throws {
      let folder = try makeTemporaryStoreDirectory("focus-stays"), settings = AppSettings(defaults: defaults)
      settings.values.keepInDock = false
      let board = NSPasteboard(name: .init("org.example.orbit.test." + UUID().uuidString))
      var saved: ItemID?
      weak var me: Person?
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }
      environment.makeSettings = { settings }
      environment.ordinaryStore = folder
      environment.openBenchStore = { nil }
      environment.isBenchLaunch = { me?.bench ?? true }
      environment.openStore = { directory, values in
        guard history else { throw NoHistory() }
        let store = try ClipStore(directory: directory, settings: values)
        if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Synthetic note"))]),
                                                   context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { saved = id }
        return store
      }
      environment.makeCapture = { CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: board) }
      environment.startCapture = { _ in }
      environment.startDrops = { _ in }
      environment.registerHotkey = { _ in }
      environment.requestAccessibility = {}
      environment.dismissAccessibilityWelcome = {}
      environment.explainUnavailable = { _ in false }
      environment.frontmostApp = { FocusStaysAppProbe.front }
      environment.mayStayInDock = true
      environment.applyPolicy = { policy, _ in me?.policies.append(policy); return true }
      app = OrbitApp(environment: environment, performPaste: { _, _, _, done in me?.pasted += 1; done(.init(result: .pasted)) })
      me = self
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      bench = false
      clip = saved
    }

    var library: NSWindow? { NSApp.windows.first { $0.title == "Soltro" && $0.isVisible } }
    var settings: NSWindow? { NSApp.windows.first { $0.toolbar?.identifier == "OrbitSettingsToolbar" && $0.isVisible } }
    /// As Settings… in the menu does.
    func openSettings() { app.perform(NSSelectorFromString("showSettings")) }
    func openLibrary() { app.perform(NSSelectorFromString("showLibrary")) }
  }

  static func with(history: Bool, _ body: (Person) async throws -> Void) async throws {
    let suite = "focus-stays-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(what: "no defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let person = try Person(defaults, history: history)
    defer { keyed = nil; person.settings?.close(); person.library?.close() }
    try await body(person)
  }

  // MARK: Settings in its own window

  static func settingsAlone() async throws {
    try await with(history: false) { person in
      person.openSettings()
      await pause(100)
      guard let settings = person.settings else { throw Failure(what: "no Settings window") }
      check(person.policies == [.regular], "1 Settings without a history has its Dock icon while it is open", "\(person.policies.map(\.rawValue))")
      settings.close()
      await pause(100)
      check(person.policies == [.regular, .accessory], "1 and the icon goes when it closes", "\(person.policies.map(\.rawValue))")
    }
  }

  static func twoWindows() async throws {
    guard let other = NSWorkspace.shared.runningApplications.first(where: { $0 != .current && !$0.isTerminated && $0.activationPolicy == .regular }) else { throw Failure(what: "no other app") }
    front = other
    defer { front = nil; inFront = false }
    try await with(history: true) { person in
      person.openSettings()
      await pause(200)
      guard let first = person.library, let open = all(first.contentView).compactMap({ $0 as? OrbitPillButton }).first(where: { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == "Open in Window" }) else { throw Failure(what: "no Open in Window") }
      open.onPress?()
      await pause(100)
      guard let settings = person.settings, let clip = person.clip else { throw Failure(what: "no second window") }
      /// The person is in the Library now.
      @MainActor func inLibrary() throws -> NSWindow {
        guard let library = person.library else { throw Failure(what: "no Library") }
        (inFront, front, keyed) = (true, .current, library)
        handedTo = []
        return library
      }

      try inLibrary().close()
      await pause(100)
      check(settings.isVisible && person.policies == [.regular], "2 closing the Library leaves Settings its icon", "\(person.policies.map(\.rawValue))")
      check(handedTo.isEmpty && inFront, "2 and the focus", "\(handedTo.count)")

      let hub = OrbitWorkspace.shared
      person.openLibrary()
      hub.update { $0.queue = [clip.rawValue] }
      let library = try inLibrary()
      hub.pasteNext?()
      await pause(700)
      check(handedTo == [other] && person.pasted == 1 && hub.data.queue.isEmpty, "2 Paste next goes back to the other app and pastes there, with Settings open too",
            "\(handedTo.count) \(person.pasted) \(hub.data.queue.count)")
      check(!library.isVisible && settings.isVisible && person.policies == [.regular], "2 and Settings stays open, with its icon", "\(library.isVisible) \(settings.isVisible) \(person.policies.map(\.rawValue))")
      hub.update { $0.queue = [] }

      person.openLibrary()
      _ = try inLibrary()
      hub.openClipboard?()
      await pause(700)
      check(NSApp.windows.contains { $0.isVisible && $0.accessibilityLabel() == "Soltro Text History" }, "control: Clipboard in the Library opens the panels")
      check(handedTo == [other] && person.app.snapshotDestination(for: .normal)?.pid == other.processIdentifier, "2 a paste from them goes to the other app, never to Orbit",
            "\(handedTo.count) \(person.app.snapshotDestination(for: .normal)?.pid == ProcessInfo.processInfo.processIdentifier ? "Orbit" : "not Orbit")")
      check(settings.isVisible && person.policies == [.regular], "2 and Settings stays open then too", "\(person.policies.map(\.rawValue))")

      keyed = nil
      settings.close()
      await pause(100)
      check(person.policies == [.regular, .accessory], "2 and the icon goes with the last window", "\(person.policies.map(\.rawValue))")
    }
  }

  // MARK: Quick Look

  static func store(_ name: String, _ clips: [(String, Provider)]) throws -> (ClipStore, [ItemID]) {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("focus-stays-" + name))
    let ids = try clips.enumerated().map { n, clip in
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n + 1, [clip]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))) else { throw Failure(what: "seed") }
      return id
    }
    return (store, ids)
  }
  static func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ text: String = "", in window: NSWindow) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                     context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
  }
  static func name(_ r: NSResponder?) -> String { (r as? NSView)?.accessibilityLabel() ?? r.map { "\(type(of: $0))" } ?? "nothing" }

  static func quickLook() async throws {
    let suite = "focus-stays-look-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let (store, _) = try store("look", (1...4).map { (PasteboardTypes.plainText, .text("synthetic note \($0)")) }
      + [(PasteboardTypes.png, .bytes(Synthetic.image(width: 900, height: 600, format: .png, seed: 1)))])
    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), section: .library, onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel, let page = library.probeController else { throw Failure(what: "no Library") }
    try await until("the list") { model.items.count == 5 }
    guard let picture = model.items.first(where: { $0.panel == .images }), let note = model.items.first(where: { $0.panel != .images }) else { throw Failure(what: "no clips") }
    model.delete(note)
    try await until("the delete") { model.items.count == 4 }
    check(model.canUndoDelete, "control: the delete can be undone")
    page.showQuickLook(picture)
    guard page.probeQuickLookOpen, let look = window.firstResponder as? QuickLookOverlay,
          let zoom = all(look).first(where: { $0 is ZoomableImageView }), let inner = all(zoom).first(where: { $0 is NSScrollView }) as? NSScrollView else { throw Failure(what: "no Quick Look") }
    try await until("the picture") { zoom.acceptsFirstResponder }
    await pause(100)

    for (code, letter) in [(UInt16(3), "f"), (43, ","), (6, "z")] {
      let used = window.performKeyEquivalent(with: key(code, .command, letter, in: window))
      check(used && window.firstResponder === look && model.activeSection == .library && model.canUndoDelete && page.probeQuickLookOpen,
            "3 ⌘\(letter) does nothing while Quick Look is open", "\(used) \(name(window.firstResponder)) \(model.activeSection) \(model.canUndoDelete)")
      model.selectSection(.library)
      window.makeFirstResponder(look)
    }
    let fit = inner.magnification
    _ = window.performKeyEquivalent(with: key(24, .command, "=", in: window))
    check(inner.magnification > fit * 1.1, "3 ⌘+ still zooms", "\(fit) \(inner.magnification)")
    check(!window.performKeyEquivalent(with: key(13, .command, "w", in: window)) && !window.performKeyEquivalent(with: key(12, .command, "q", in: window)),
          "3 ⌘W and ⌘Q still reach the menu")

    window.firstResponder?.keyDown(with: key(53, [], "\u{1b}", in: window))
    guard !page.probeQuickLookOpen else { throw Failure(what: "Escape didn't close Quick Look") }
    if model.canUndoDelete { _ = window.performKeyEquivalent(with: key(6, .command, "z", in: window)) }
    try await until("the undo") { model.items.count == 5 }
    _ = window.performKeyEquivalent(with: key(3, .command, "f", in: window))
    check(window.firstResponder is NSTextView, "control: closed, ⌘Z has undone the delete and ⌘F is in the search again", name(window.firstResponder))
    _ = window.performKeyEquivalent(with: key(43, .command, ",", in: window))
    check(model.activeSection == .settings, "control: and ⌘, opens Settings", "\(model.activeSection)")
  }

  // MARK: The notch's queue

  /// A window whose keyboard the probe gives and takes.
  final class Panel: NSWindow {
    var hasKeyboard = true
    override var isKeyWindow: Bool { hasKeyboard }
  }

  static func queue() async throws {
    let suite = "focus-stays-queue-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    let (store, ids) = try store("queue", (1...3).map { (PasteboardTypes.plainText, .text("synthetic note \($0)")) })
    let clips = ids.map(\.rawValue)

    /// The page with these clips, the first of them chosen.
    func open(_ clips: [String], keyboard: Bool = true) async throws -> (NotchShelfPage, Panel) {
      hub.update { $0.queue = clips }
      let page = NotchShelfPage(store: store, queue: true), size = NSSize(width: 760, height: page.height(for: 760))
      let window = Panel(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size), styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.hasKeyboard = keyboard
      page.frame = NSRect(origin: .zero, size: size)
      window.contentView!.addSubview(page)
      page.layoutSubtreeIfNeeded()
      page.refresh()
      try await until("the cards") { button("Select ", in: page) != nil }
      if keyboard { window.makeFirstResponder(button("Select ", in: page)) }
      return (page, window)
    }
    func button(_ start: String, in page: NSView) -> NSButton? {
      all(page).compactMap { $0 as? NSButton }.first { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel()?.hasPrefix(start) == true }
    }
    /// As the app does with a key, and then the page is drawn again.
    func press(_ event: NSEvent, _ page: NotchShelfPage, _ window: Panel) {
      if !(event.modifierFlags.contains(.command) && window.performKeyEquivalent(with: event)) { window.firstResponder?.keyDown(with: event) }
      page.refresh()
    }
    func isOn(_ page: NSView, _ window: NSWindow) -> Bool { (window.firstResponder as? NSView)?.isDescendant(of: page) == true }
    let delete: UInt16 = 51, z: UInt16 = 6

    var (page, window) = try await open([clips[0]])
    press(key(delete, [], "\u{7f}", in: window), page, window)
    check(hub.data.queue.isEmpty && name(window.firstResponder) == "Undo", "4 after the last clip is deleted the keyboard is on Undo", name(window.firstResponder))
    press(key(z, .command, "z", in: window), page, window)
    check(hub.data.queue == [clips[0]], "4 and ⌘Z brings the clip back", "\(hub.data.queue.count)")
    check(name(window.firstResponder).hasPrefix("Select "), "4 which then has the keyboard", name(window.firstResponder))

    (page, window) = try await open(clips)
    for _ in 1...2 { button("Clear", in: page)?.performClick(nil); page.refresh() }
    guard hub.data.queue.isEmpty, let undo = button("Undo", in: page) else { throw Failure(what: "Clear") }
    window.makeFirstResponder(undo)
    undo.performClick(nil)
    page.refresh()
    check(hub.data.queue == clips && button("Undo", in: page) == nil && name(window.firstResponder).hasPrefix("Select "),
          "4 after Undo, which is gone then, the keyboard is on a clip", "\(hub.data.queue.count) \(name(window.firstResponder))")

    // The panel has the keyboard, and nothing on the page does.
    (page, window) = try await open(clips)
    window.makeFirstResponder(nil)
    hub.editQueue { $0.removeLast() }
    page.refresh()
    check(!isOn(page, window), "4 a change alone puts the keyboard on nothing", name(window.firstResponder))
    press(key(z, .command, "z", in: window), page, window)
    check(hub.data.queue == clips, "4 ⌘Z works while the panel has the keyboard, whatever is chosen", "\(hub.data.queue.count)")

    // The panel doesn't have it: a click on a clip's Remove.
    (page, window) = try await open([clips[0]], keyboard: false)
    button("Remove ", in: page)?.performClick(nil)
    page.refresh()
    check(hub.data.queue.isEmpty && !isOn(page, window), "4 without the keyboard the page never takes it", "\(hub.data.queue.count) \(name(window.firstResponder))")
    _ = window.performKeyEquivalent(with: key(z, .command, "z", in: window))
    check(hub.data.queue.isEmpty, "4 and ⌘Z is left to the app in front", "\(hub.data.queue.count)")
    hub.update { $0.queue = [] }
    withExtendedLifetime(window) {}
  }
}
