import AppKit
import ClipCore
import ClipCoreTestSupport

/// Orbit explains direct paste once, when Accessibility is missing, and works without it. Runs the
/// real launch path with synthetic clips, a private pasteboard and separate defaults. The panel is
/// built but never ordered in, and no setting, prompt, hotkey or drag monitor is touched:
/// - a first launch without access explains once; later, granted, bench and failed launches don't;
/// - capture runs while the explanation is open;
/// - it appears without becoming key or activating Orbit;
/// - only its Settings button opens Settings, and a paste closes it first;
/// - granting or revoking access changes the next paste with no relaunch.
@main
@MainActor
enum AccessibilityWelcomeAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  struct StoreDown: Error {}

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let checks: [(String, () async throws -> Void)] = [
      ("a first launch without access explains once", verifyFirstLaunch),
      ("granted, bench and failed launches don't explain or mark it done", verifyQuietLaunches),
      ("it appears without taking the keyboard", verifyQuietAppearance),
      ("only the Settings button opens Settings", verifyChoices),
      ("the explanation fits and can be read by VoiceOver", verifyContent),
      ("a paste closes the explanation first", verifyPasteCloses),
      ("access changes apply to the next paste", verifyPasteDecision),
    ]
    var failed = false
    for (name, check) in checks {
      do {
        try await check()
        try require(NSApp.windows.allSatisfy { !$0.isVisible }, "A window was shown")
        print("Accessibility welcome: \(name) passed.")
      } catch {
        failed = true
        print("Accessibility welcome probe failed: \(name): \(error)")
      }
    }
    if failed { exit(1) }
  }

  /// One user: their defaults, history and access, across any number of launches.
  @MainActor
  final class User {
    let folder: URL
    let defaults: UserDefaults
    let board = NSPasteboard(name: NSPasteboard.Name("org.example.orbit.test." + UUID().uuidString))
    var trusted = false, bench = false, storeFails = false
    var presented = 0, opened: [URL] = [], started: [String] = [], events: [String] = []
    private var apps: [OrbitApp] = [], captures: [CaptureService] = []
    private let suite = "accessibility-welcome-" + UUID().uuidString

    init() throws {
      folder = try makeTemporaryStoreDirectory("accessibility-welcome")
      guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
      self.defaults = defaults
      for hasNotch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: hasNotch) }
    }

    func cleanUp() {
      captures.forEach { $0.stop() }
      board.releaseGlobally()
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: folder)
    }

    var isMarked: Bool { defaults.bool(forKey: AccessibilityWelcome.shownKey) }

    func makeWelcome() -> AccessibilityWelcome {
      AccessibilityWelcome(defaults: defaults, isTrusted: { self.trusted }, openSettings: { self.opened.append($0) },
                           present: { _ in self.presented += 1 })
    }

    @discardableResult
    func launch() -> (app: OrbitApp, welcome: AccessibilityWelcome) {
      let welcome = makeWelcome()
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }
      environment.makeSettings = { AppSettings(defaults: self.defaults) }
      environment.ordinaryStore = folder
      environment.openBenchStore = { nil }
      environment.isBenchLaunch = { self.bench }
      environment.openStore = { directory, settings in
        if self.storeFails { throw StoreDown() }
        return try ClipStore(directory: directory, settings: settings)
      }
      environment.makeCapture = { store, current in
        CaptureService(store: store, captureCurrentOnStart: current, defaults: self.defaults, pasteboard: self.board)
      }
      environment.startCapture = { self.started.append("capture"); self.captures.append($0); $0.start() }
      environment.startDrops = { _ in self.started.append("drops") }
      environment.registerHotkey = { _ in self.started.append("hotkey") }
      environment.requestAccessibility = { welcome.showIfNeeded() }
      environment.dismissAccessibilityWelcome = { self.events.append("dismiss"); welcome.dismiss() }
      environment.explainUnavailable = { _ in false }
      let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in self.events.append("paste") })
      apps.append(app)
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      return (app, welcome)
    }
  }

  static func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
    guard let view else { return [] }
    return [view as? T].compactMap { $0 } + view.subviews.flatMap { views(type, in: $0) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  // MARK: Checks

  static func verifyFirstLaunch() async throws {
    let user = try User()
    defer { user.cleanUp() }
    let (_, welcome) = user.launch()
    try require(user.presented == 1 && welcome.panel != nil && user.isMarked, "A first launch explained nothing")
    try require(user.started.sorted() == ["capture", "drops", "hotkey"], "Started \(user.started) without access")
    try require(user.opened.isEmpty, "Settings opened on its own")

    // Still open: a copy is captured all the same.
    let reader = try ClipStore(directory: user.folder)
    user.board.clearContents()
    user.board.setString("Synthetic copy without access", forType: .string)
    try await eventually("Nothing was captured while the explanation was open") {
      (try? reader.page(.text, limit: 5).items.contains { $0.title == "Synthetic copy without access" }) == true
    }
    welcome.showIfNeeded()
    try require(user.presented == 1, "The open explanation was shown again")

    // Quitting without choosing still counts: it never comes back by itself.
    for _ in 0..<3 { try require(user.launch().welcome.panel == nil, "A later launch explained again") }
    try require(user.presented == 1 && user.opened.isEmpty, "Later launches weren't quiet")
  }

  static func verifyQuietLaunches() async throws {
    // A new user who gave the permission already is welcomed, once.
    let granted = try User()
    defer { granted.cleanUp() }
    granted.trusted = true
    granted.launch()
    try require(granted.presented == 1 && granted.isMarked, "A granted first launch explained nothing")

    let user = try User()
    defer { user.cleanUp() }
    (user.trusted, user.bench) = (false, true)
    user.launch()
    try require(user.presented == 0 && !user.isMarked, "A bench launch explained or marked it done")

    (user.bench, user.storeFails) = (false, true)
    let before = user.started.count
    let (app, _) = user.launch()
    try require(user.presented == 0 && !user.isMarked && user.started.count == before, "A failed launch explained or marked it done")

    // Try Again, once failing and once working.
    let item = app.statusMenu.items[app.statusMenu.indexOfItem(withTitle: "Try Again")]
    NSApp.sendAction(item.action!, to: item.target, from: item)
    try require(user.presented == 0 && !user.isMarked, "A failed retry explained or marked it done")
    user.storeFails = false
    NSApp.sendAction(item.action!, to: item.target, from: item)
    try require(user.presented == 1 && user.isMarked, "The retry that worked explained nothing")
    NSApp.sendAction(item.action!, to: item.target, from: item)
    try require(user.presented == 1, "A further retry explained again")
  }

  /// The real default presentation, with AppKit's ordering, key and activation calls replaced by a
  /// recorder, so nothing appears.
  static func verifyQuietAppearance() async throws {
    let user = try User()
    defer { user.cleanUp() }
    var calls: [String] = [], originals: [(Method, IMP)] = []
    defer { for (method, original) in originals { method_setImplementation(method, original) } }
    func record(_ type: AnyClass, _ names: [String]) throws {
      for name in names {
        guard let method = class_getInstanceMethod(type, NSSelectorFromString(name)) else { throw Failure(description: "No \(name)") }
        let block: @convention(block) (AnyObject) -> Void = { _ in calls.append(name) }
        originals.append((method, method_setImplementation(method, imp_implementationWithBlock(block))))
      }
    }
    try record(NSPanel.self, ["orderFrontRegardless", "orderFront:", "makeKeyAndOrderFront:", "makeKeyWindow", "makeMainWindow"])
    try record(NSApplication.self, ["activate", "activateIgnoringOtherApps:"])

    let welcome = AccessibilityWelcome(defaults: user.defaults, isTrusted: { false }, openSettings: { user.opened.append($0) })
    let activationCount = orbitActivationRequests()
    welcome.showIfNeeded()
    guard let panel = welcome.panel else { throw Failure(description: "No explanation") }
    try require(orbitActivationRequests() == activationCount, "Appearing requested activation")
    try require(calls == ["orderFrontRegardless"], "Appearing called \(calls)")
    try require(!panel.isKeyWindow && NSApp.keyWindow == nil && !NSApp.isActive, "Appearing took the keyboard")
    try require(panel.defaultButtonCell == nil && user.opened.isEmpty, "Return would press a button")
    try require(panel.canBecomeKey && !panel.becomesKeyOnlyIfNeeded, "A click couldn't focus it")
    welcome.dismiss()
  }

  static func verifyChoices() async throws {
    let user = try User()
    defer { user.cleanUp() }
    func show() throws -> (AccessibilityWelcome, NSPanel, [NSButton]) {
      user.defaults.removeObject(forKey: AccessibilityWelcome.shownKey)
      let welcome = user.makeWelcome()
      welcome.showIfNeeded()
      guard let panel = welcome.panel else { throw Failure(description: "No explanation") }
      return (welcome, panel, views(NSButton.self, in: panel.contentView))
    }
    func press(_ title: String, _ buttons: [NSButton]) throws {
      guard let button = buttons.first(where: { $0.title == title }) else { throw Failure(description: "No \(title) button") }
      button.performClick(nil)
    }

    var (welcome, panel, buttons) = try show()
    try press("Paste Manually", buttons)
    try require(welcome.panel == nil && user.opened.isEmpty, "Paste Manually didn't just close")

    (welcome, panel, buttons) = try show()
    panel.cancelOperation(nil)
    try require(welcome.panel == nil && user.opened.isEmpty, "Esc didn't just close")

    (welcome, panel, buttons) = try show()
    panel.performClose(nil)
    try require(welcome.panel == nil && user.opened.isEmpty, "The close button didn't just close")

    (welcome, panel, buttons) = try show()
    try press(AccessibilityPasteHint.settingsButtonTitle, buttons)
    try require(welcome.panel == nil && user.opened == [AccessibilityPasteHint.accessibilitySettingsURL],
                "The Settings button didn't open the right pane once")
    welcome.dismiss()
    try require(user.isMarked, "Closing cleared the mark")
  }

  static func verifyContent() async throws {
    let user = try User()
    defer { user.cleanUp() }
    let welcome = user.makeWelcome()
    welcome.showIfNeeded()
    guard let panel = welcome.panel, let content = panel.contentView else { throw Failure(description: "No explanation") }
    try require(panel.styleMask.contains(.nonactivatingPanel) && panel.canBecomeKey && !panel.canBecomeMain,
                "The explanation would take the user's app away, or can't be used from the keyboard")
    for name in [NSAppearance.Name.aqua, .darkAqua] {
      panel.appearance = NSAppearance(named: name)
      content.layoutSubtreeIfNeeded()
      let controls = views(NSControl.self, in: content)
      try require(controls.count >= 6, "Text or buttons are missing")
      for control in controls {
        let frame = control.convert(control.bounds, to: content)
        let needed = (control as? NSTextField).map { $0.sizeThatFits(NSSize(width: frame.width, height: 10_000)) } ?? control.fittingSize
        try require(content.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame) && frame.height >= needed.height - 0.5
                      && frame.width >= needed.width - 0.5, "Something is cut off")
        try require(control.isAccessibilityElement() || control.cell?.isAccessibilityElement() == true, "VoiceOver can't reach something")
      }
    }
    let text = views(NSTextField.self, in: content).map(\.stringValue).joined(separator: " ")
    for part in ["on this Mac", "optional", "⌘V", "Accessibility"] {
      try require(text.contains(part), "The explanation never mentions \(part)")
    }
    try require(views(NSButton.self, in: content).allSatisfy { $0.keyEquivalent.isEmpty }, "Typing could press a button")
    welcome.dismiss()
  }

  static func verifyPasteCloses() async throws {
    let user = try User()
    defer { user.cleanUp() }
    let (_, welcome) = user.launch()
    let store = try ClipStore(directory: user.folder)
    guard case .stored(let id) = try store.ingest(
      RecordingSnapshot(changeCount: 900, [(PasteboardTypes.plainText, .text("Synthetic clip to choose"))]), context: CaptureContext())
    else { throw Failure(description: "Fixture was not stored") }
    let lists = NSApp.windows.flatMap { views(HistoryTableView.self, in: $0.contentView) }.compactMap { $0.delegate as? TextListController }
    guard let list = lists.last(where: { $0.onActivate != nil }) else { throw Failure(description: "No text list") }
    try require(welcome.panel != nil, "No explanation to close")
    list.onActivate?(id, [])
    try require(user.events == ["dismiss", "paste"] && welcome.panel == nil, "Order was \(user.events)")
  }

  /// The same running app, as access is denied, granted, revoked and restored.
  static func verifyPasteDecision() async throws {
    let user = try User()
    defer { user.cleanUp() }
    let store = try ClipStore(directory: user.folder)
    guard case .stored(let id) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Synthetic clip"))]), context: CaptureContext())
    else { throw Failure(description: "Fixture was not stored") }
    var posts = 0, trustReads = 0
    let decision = PasteDecision { trustReads += 1; return user.trusted }
    func paste(_ mode: WriteMode) throws -> Paster.Outcome {
      user.board.clearContents()
      var outcome: Paster.Outcome?
      Paster.paste(id, mode: mode, store: store, decision: decision, pasteboard: user.board,
                   frontmostApp: { 1 }, postCommandV: { posts += 1 }) { outcome = $0 }
      try require(user.board.string(forType: .string) == "Synthetic clip", "The clip wasn't copied")
      guard let outcome else { throw Failure(description: "No answer") }
      return outcome
    }
    for (trusted, total) in [(false, 0), (true, 1), (false, 1), (true, 2)] {
      user.trusted = trusted
      let expected = Paster.Outcome(result: trusted ? .pasted : .copiedOnlyWithHint(PasteDecision.missingAccessibilityHint))
      try require(try paste(.normal) == expected && posts == total, "Wrong result with access \(trusted)")
      let reads = trustReads
      try require(try paste(.copyOnly) == .init(result: .copiedOnly) && posts == total && trustReads == reads,
                  "⌘ copy did more than copy with access \(trusted)")
    }
  }
}
