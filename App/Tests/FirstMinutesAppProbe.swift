import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// What a person meets in the first minutes: the welcome, the paste hint, what Settings says about
/// Accessibility, and Acknowledgements. Runs the real launch path with separate defaults, synthetic
/// stores and a private pasteboard, and leaves pictures of each state in its temporary folder.
@main @MainActor
enum FirstMinutesAppProbe {
  private struct Failure: Error, CustomStringConvertible { let description: String }
  private struct StoreDown: Error {}

  private static func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(description: message) }
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
    let checks: [(String, @MainActor () throws -> Void)] = [
      ("the welcome names the shortcut that is set", verifyShortcut),
      ("the welcome names the notch only where there is one", verifyNotch),
      ("the welcome says that Orbit looks for agents while it does", verifyAgents),
      ("the paste part is there only without the permission", verifyPastePart),
      ("the welcome is short, fits and can be read aloud", verifyShape),
      ("a new user sees it once, with or without the permission", verifyNewUser),
      ("an old user with the permission never sees it", verifyOldUser),
      ("someone without the permission who never saw it still does", verifyOldUserWithout),
      ("a first launch that fails still counts as new", verifyFailedFirst),
      ("the paste hint stays 5 seconds three times", verifyHint),
      ("Settings names all four uses of Accessibility", verifySettings),
      ("About shows the notices", verifyAbout),
    ]
    var failed = 0
    for (name, check) in checks {
      do { try check(); print("PASS " + name) } catch { failed += 1; print("MISS \(name): \(error)") }
    }
    print("CHECKS \(checks.count - failed) passed, \(failed) missed")
    if failed > 0 { exit(1) }
  }

  // MARK: One person

  @MainActor private final class Person {
    let folder: URL, defaults: UserDefaults
    let board = NSPasteboard(name: .init("org.example.orbit.test." + UUID().uuidString))
    var trusted = false, bench = false, storeFails = false, presented = 0
    private var apps: [OrbitApp] = [], captures: [CaptureService] = []
    private let suite = "first-minutes-" + UUID().uuidString

    init() throws {
      folder = try makeTemporaryStoreDirectory("first-minutes")
      guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
      self.defaults = defaults
    }

    func cleanUp() {
      captures.forEach { $0.stop() }
      board.releaseGlobally()
      defaults.removePersistentDomain(forName: suite)
    }

    var isMarked: Bool { defaults.bool(forKey: AccessibilityWelcome.shownKey) }

    @discardableResult
    func launch() -> (app: OrbitApp, welcome: AccessibilityWelcome) {
      let welcome = AccessibilityWelcome(defaults: defaults, isTrusted: { self.trusted }, openSettings: { _ in },
                                         present: { _ in self.presented += 1 })
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }
      environment.makeSettings = { AppSettings(defaults: self.defaults) }
      environment.ordinaryStore = folder
      environment.openBenchStore = { nil }
      environment.isBenchLaunch = { self.bench }
      environment.openStore = { directory, settings in
        let store = try ClipStore(directory: directory, settings: settings)
        // Fails late, when its file is there already.
        if self.storeFails { throw StoreDown() }
        return store
      }
      environment.makeCapture = { store, current in
        CaptureService(store: store, captureCurrentOnStart: current, defaults: self.defaults, pasteboard: self.board)
      }
      environment.startCapture = { self.captures.append($0); $0.start() }
      environment.startDrops = { _ in }
      environment.registerHotkey = { _ in }
      environment.requestAccessibility = { welcome.showIfNeeded() }
      environment.dismissAccessibilityWelcome = { welcome.dismiss() }
      environment.explainUnavailable = { _ in false }
      let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
      apps.append(app)
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      return (app, welcome)
    }
  }

  private static func with(_ body: @MainActor (Person) throws -> Void) throws {
    let person = try Person()
    defer { person.cleanUp() }
    try body(person)
  }

  // MARK: The welcome's words

  private static func panel(_ facts: AccessibilityWelcome.Facts? = nil, trusted: Bool = false,
                            _ body: @MainActor (NSPanel, [String]) throws -> Void) throws {
    try with { person in
      person.defaults.set(true, forKey: AppSettings.newUserKey)
      let defaults = person.defaults
      let welcome = AccessibilityWelcome(defaults: defaults, isTrusted: { trusted }, facts: { facts ?? .live(defaults) },
                                         openSettings: { _ in }, present: { _ in })
      welcome.showIfNeeded()
      guard let panel = welcome.panel else { throw Failure(description: "No welcome") }
      try body(panel, views(NSTextField.self, in: panel.contentView).map(\.stringValue))
      welcome.dismiss()
    }
  }

  private static func facts(_ shortcut: String? = "⌃⌘V", notch: Bool = true, agents: Bool = true) -> AccessibilityWelcome.Facts {
    .init(shortcut: shortcut, opensFromNotch: notch, looksForAgents: agents)
  }

  private static func verifyShortcut() throws {
    let before = KeyboardShortcuts.getShortcut(for: Hotkey.name)
    defer { KeyboardShortcuts.setShortcut(before, for: Hotkey.name) }
    try panel { _, texts in try require(texts.contains { $0.contains("press ⌃⌘V") }, "The first shortcut isn't named: \(texts[1])") }
    KeyboardShortcuts.setShortcut(.init(.k, modifiers: [.option, .command]), for: Hotkey.name)
    try panel { _, texts in
      let all = texts.joined(separator: " ")
      try require(all.contains("press ⌥⌘K") && !all.contains("⌃⌘V"), "A wrong shortcut: \(texts[1])")
    }
    KeyboardShortcuts.setShortcut(nil, for: Hotkey.name)
    let live = AccessibilityWelcome.Facts.live(.standard)
    try require(live.shortcut == nil, "A shortcut that was taken away is named")
    try panel(facts(nil, notch: false)) { _, texts in
      try require(texts[1].contains("icon in the menu bar"), "No way in without a shortcut: \(texts[1])")
    }
  }

  private static func verifyNotch() throws {
    for shortcut in ["⌃⌘V", nil] {
      try panel(facts(shortcut, notch: true)) { _, texts in try require(texts[1].contains("notch"), "The notch isn't named") }
      try panel(facts(shortcut, notch: false)) { _, texts in
        try require(!texts.joined().lowercased().contains("notch"), "The notch is named on a screen without one")
      }
    }
    // The real screen, and the person's own choice.
    try with { person in
      let has = (NSScreen.screens.first?.safeAreaInsets.top ?? 0) > 0
      try require(AccessibilityWelcome.Facts.live(person.defaults).opensFromNotch == has, "The screen's notch is misread")
      HoverPreferences(defaults: person.defaults).setEnabled(false, hasNotch: true)
      try require(!AccessibilityWelcome.Facts.live(person.defaults).opensFromNotch, "The notch is named though hover is off")
      print("NOTE first screen has a notch: \(has)")
    }
  }

  private static func verifyAgents() throws {
    try panel(facts()) { _, texts in
      try require(texts.contains { $0.contains("coding agents") && $0.contains("Settings, General, Agents") }, "Agents aren't mentioned")
    }
    try panel(facts(agents: false)) { _, texts in
      try require(!texts.joined().contains("agents"), "It says that Orbit looks for agents though that's off")
    }
  }

  private static func verifyPastePart() throws {
    try panel(facts()) { panel, texts in
      let all = texts.joined(separator: " ")
      try require(["optional", "Accessibility", "⌘V yourself"].allSatisfy(all.contains), "The paste part is missing")
      try require(views(NSButton.self, in: panel.contentView).map(\.title) == ["Paste Manually", AccessibilityPasteHint.settingsButtonTitle],
                  "Wrong buttons")
    }
    try panel(facts(), trusted: true) { panel, texts in
      let all = texts.joined(separator: " ")
      try require(!all.contains("Accessibility") && !all.contains("optional"), "It asks for a permission that is there")
      try require(all.contains("on this Mac") && all.contains("press ⌃⌘V") && all.contains("coding agents"), "More than the paste part is gone")
      let buttons = views(NSButton.self, in: panel.contentView)
      try require(buttons.map(\.title) == ["OK"], "Wrong buttons")
      buttons[0].performClick(nil)
      try require(panel.contentView == nil, "OK didn't close it")
    }
  }

  private static func verifyShape() throws {
    let states: [(String, AccessibilityWelcome.Facts, Bool)] = [
      ("welcome-notch", facts(), false), ("welcome-no-notch", facts(notch: false), false),
      ("welcome-with-permission", facts(), true), ("welcome-no-shortcut", facts(nil, notch: false), false),
    ]
    for (name, facts, trusted) in states {
      try panel(facts, trusted: trusted) { panel, texts in
        let words = texts.joined(separator: " ").split(separator: " ").count
        print("NOTE \(name): \(words) words, \(Int(panel.frame.width)) x \(Int(panel.frame.height))")
        for look in [NSAppearance.Name.aqua, .darkAqua] {
          panel.appearance = NSAppearance(named: look)
          try fits(panel)
          try picture(name + (look == .aqua ? "-light" : "-dark"), panel.contentView)
        }
        for label in views(NSTextField.self, in: panel.contentView) {
          let spoken = (NSAccessibility.unignoredDescendant(of: label) as? NSAccessibilityProtocol)?.accessibilityValue() as? String ?? ""
          try require(!spoken.isEmpty && spoken.allSatisfy { !"⌃⌥⇧⌘".contains($0) }, "VoiceOver would read a symbol")
        }
        // Larger text: everything grows, nothing is cut.
        for label in views(NSTextField.self, in: panel.contentView) {
          label.font = label.font.map { NSFont(descriptor: $0.fontDescriptor, size: $0.pointSize * 1.5) ?? $0 }
        }
        if let content = panel.contentView { panel.setContentSize(content.fittingSize) }
        panel.appearance = NSAppearance(named: .aqua)
        try fits(panel)
        try picture(name + "-large", panel.contentView)
        try require(words <= (trusted ? 50 : 90), "\(name) is a wall of text: \(words) words")
      }
    }
    try require(AccessibilityWelcome.spoken("press ⌃⌘V or ⌥⇧K") == "press Control-Command-V or Option-Shift-K", "Keys are misread aloud")
  }

  private static func fits(_ panel: NSPanel) throws {
    guard let content = panel.contentView else { return }
    content.layoutSubtreeIfNeeded()
    var shown = views(NSTextField.self, in: content).map { ($0 as NSControl, $0.sizeThatFits(NSSize(width: $0.frame.width, height: 10_000))) }
    shown += views(NSButton.self, in: content).map { ($0, $0.fittingSize) }
    for (control, needed) in shown {
      let frame = control.convert(control.bounds, to: content)
      try require(content.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frame) && frame.height >= needed.height - 0.5
                    && frame.width >= needed.width - 0.5, "Something is cut off")
    }
  }

  // MARK: Who sees it

  private static func verifyNewUser() throws {
    for trusted in [false, true] {
      try with { person in
        person.trusted = trusted
        let welcome = person.launch().welcome
        try require(person.presented == 1 && person.isMarked, "A new user saw nothing, permission \(trusted)")
        try require(views(NSTextField.self, in: welcome.panel?.contentView).contains { $0.stringValue.contains("optional") } == !trusted,
                    "Wrong paste part, permission \(trusted)")
        for now in [trusted, !trusted, trusted] { person.trusted = now; person.launch() }
        try require(person.presented == 1, "It came back, permission \(trusted)")
      }
    }
  }

  private static func verifyOldUser() throws {
    // A history, or settings without one.
    let before: [(String, @MainActor (Person) throws -> Void)] = [
      ("a history", { _ = try ClipStore(directory: $0.folder) }),
      ("saved settings", { AppSettings(defaults: $0.defaults).values.historyLimit = 500 }),
      ("a mark of capture", { $0.defaults.set(7, forKey: CaptureService.lastHandledChangeCountKey) }),
    ]
    for (name, prepare) in before {
      try with { person in
        try prepare(person)
        person.trusted = true
        for _ in 0..<3 { person.launch() }
        try require(person.presented == 0 && !person.isMarked, "An old user with \(name) sees the welcome")
      }
    }
  }

  private static func verifyOldUserWithout() throws {
    try with { person in
      _ = try ClipStore(directory: person.folder)
      person.launch()
      try require(person.presented == 1 && person.isMarked, "Someone without the permission saw nothing")
    }
  }

  private static func verifyFailedFirst() throws {
    // Try Again in the same launch, then a launch after a quit. The failed open leaves its file behind.
    for again in [true, false] {
      try with { person in
        (person.trusted, person.storeFails) = (true, true)
        let app = person.launch().app
        try require(ClipStore.exists(in: person.folder), "The failed open left no file, so this checks nothing")
        try require(person.presented == 0 && !person.isMarked, "A failed launch showed or marked something")
        person.storeFails = false
        if again {
          let item = app.statusMenu.items[app.statusMenu.indexOfItem(withTitle: "Try Again")]
          NSApp.sendAction(item.action!, to: item.target, from: item)
        } else {
          person.launch()
        }
        try require(person.presented == 1 && person.isMarked, "After a failed launch a new user counts as old, \(again ? "Try Again" : "next launch")")
      }
    }
    try with { person in
      (person.trusted, person.bench) = (true, true)
      person.launch()
      try require(person.presented == 0 && person.defaults.object(forKey: AppSettings.newUserKey) == nil, "A bench launch left a mark")
    }
  }

  // MARK: The hint

  private static func verifyHint() throws {
    try with { person in
      let geometry = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), menuBarHeight: 37, notchWidth: 200)
      @MainActor func seconds(_ message: String = AccessibilityPasteHint.message, launch: AccessibilityHintController) throws -> Double {
        launch.show(message: message, in: geometry)
        guard let timer = launch.hideTimer else { throw Failure(description: "No timer") }
        return timer.fireDate.timeIntervalSinceNow
      }
      let first = AccessibilityHintController(defaults: person.defaults) { _ in }
      defer { first.dismiss() }
      let other = try seconds("Copied only. Queue unchanged.", launch: first)
      try require(abs(other - 1.5) < 0.3, "Another message stays \(other) seconds")
      var stays: [Double] = []
      for _ in 0..<2 { stays.append(try seconds(launch: first)) }
      if let hint = NSApp.windows.first(where: { $0.accessibilityLabel() == AccessibilityPasteHint.messageAccessibilityLabel && $0.contentView != nil }) {
        try picture("paste-hint", hint.contentView)
      }
      // The count outlives a launch.
      let later = AccessibilityHintController(defaults: person.defaults) { _ in }
      defer { later.dismiss() }
      for _ in 0..<3 { stays.append(try seconds(launch: later)) }
      try require(zip(stays, [5, 5, 5, 1.5, 1.5]).allSatisfy { abs($0 - $1) < 0.3 }, "The hint stays \(stays.map { ($0 * 10).rounded() / 10 })")
    }
  }

  // MARK: Settings and About

  private static func verifySettings() throws {
    try with { person in
      let name = KeyboardShortcuts.Name("first-minutes-" + UUID().uuidString)
      defer { KeyboardShortcuts.reset(name) }
      OrbitSettingsViewController.lastSelectedTab = .general
      let controller = OrbitSettingsViewController(
        settings: AppSettings(defaults: person.defaults, shortcutName: name), onRevealFolder: { _ in },
        directPaste: DirectPasteAccess(isTrusted: { false }, openSettings: { _ in }))
      controller.view.setFrameSize(NSSize(width: 640, height: 640))
      controller.view.layoutSubtreeIfNeeded()
      let card = views(NSTextField.self, in: controller.view).first { $0.stringValue == "Direct Paste" }?.superview
      let said = views(NSTextField.self, in: card).map(\.stringValue).joined(separator: " ")
      for use in ["press ⌘V for you", "check your keys for ⌘V while Paste with ⌘V is on", "preview with the trackpad", "agent’s app to the front"] {
        try require(said.contains(use), "Settings leaves out: \(use)")
      }
      try picture("settings-direct-paste", card)
    }
  }

  private static func verifyAbout() throws {
    try require(AboutPanel.options(notices: nil).isEmpty, "Without the file About wouldn't open plainly")
    let text = """
      # Third-party notices

      | Part | Version |
      | --- | --- |
      | [Made Up](https://example.org/made-up) | 1.2.3 |

      ## Made Up

      ```
      # A licence's own | mark, `kept` [as it](is)
      ```
      """
    let sample = AboutPanel.credits(text).string
    try require(sample.hasPrefix(AboutPanel.heading + "\n"), "It isn't called Acknowledgements")
    try require(sample.contains("Made Up (https://example.org/made-up), 1.2.3\n") && !sample.contains("Part") && !sample.contains("---"), "The table is misread")
    try require(sample.contains("\n# A licence's own | mark, `kept` [as it](is)\n") && !sample.contains("```"), "A licence was changed")

    // The real file, from the checkout this host was built from, in the real panel.
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Package.swift")
    guard let path = try String(contentsOf: package, encoding: .utf8).firstMatch(of: /path: ?"([^"]+)\/Packages\/ClipCore"/)?.1 else {
      throw Failure(description: "The checkout wasn't found")
    }
    let file = URL(fileURLWithPath: String(path)).appendingPathComponent("THIRD_PARTY_NOTICES.md")
    let options = AboutPanel.options(notices: file)
    guard let credits = options[.credits] as? NSAttributedString else { throw Failure(description: "No notices from the real file") }
    let source = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "```")
    for index in stride(from: 1, to: source.count, by: 2) {
      try require(credits.string.contains(source[index].trimmingCharacters(in: .newlines)), "Licence \(index) isn't shown word for word")
    }
    // The guard refuses the system's About panel, so the notices are pictured in a text view like the one it uses.
    for look in [NSAppearance.Name.aqua, .darkAqua] {
      let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 284, height: 400))
      view.drawsBackground = false
      view.appearance = NSAppearance(named: look)
      view.textStorage?.setAttributedString(credits)
      view.sizeToFit()
      try require(view.string.hasPrefix(AboutPanel.heading), "The notices aren't in the text")
      try picture("acknowledgements" + (look == .aqua ? "-light" : "-dark"), view)
    }
  }

  // MARK: Tools

  private static func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
    guard let view else { return [] }
    return [view as? T].compactMap { $0 } + view.subviews.flatMap { views(type, in: $0) }
  }

  private static let pictures = FileManager.default.temporaryDirectory.appendingPathComponent("T356-pictures")
  /// On the window's own colour, which a content view doesn't draw.
  private static func picture(_ name: String, _ view: NSView?) throws {
    guard let view else { throw Failure(description: "Nothing to picture: \(name)") }
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    let image = NSImage(size: view.bounds.size, flipped: false) { rect in
      view.effectiveAppearance.performAsCurrentDrawingAppearance {
        NSColor.windowBackgroundColor.setFill()
        rect.fill()
      }
      return rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    guard let data = image.tiffRepresentation, let flat = NSBitmapImageRep(data: data) else { return }
    try flat.representation(using: .png, properties: [:])?.write(to: pictures.appendingPathComponent(name + ".png"))
  }
}
