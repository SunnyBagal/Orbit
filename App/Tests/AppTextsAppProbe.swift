import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// The app's words where a clip can be lost or left out: Settings, the Library, a shelf, Clear History,
/// and the menu's line for an allowlist without an app. Nothing is cut off in the narrowest windows,
/// light, dark and right to left, and VoiceOver reads the same words. Synthetic clips, off screen.
/// Pictures go to the temporary folder.
@main @MainActor
enum AppTextsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try requireOrbitGuard()
      try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
      let design = LibraryTheme.current.design
      defer { LibraryTheme.select(design, persist: false) }
      try settingsPages()
      try clearHistoryAlert()
      try await shelfHint()
      try await noMatches()
      try await savingNothing()
      try require(faults.isEmpty, "\n" + faults.joined(separator: "\n"))
      print("App texts: \(checks) checks passed")
    } catch {
      if !faults.isEmpty { print(faults.joined(separator: "\n")) }
      print("App texts probe failed: \(error)")
      exit(1)
    }
  }

  static var checks = 0, faults: [String] = []
  static func require(_ ok: Bool, _ message: String) throws {
    checks += 1
    if !ok { throw Failure(description: message) }
  }
  /// Noted and reported together at the end, so one run shows every text that is wrong.
  static func expect(_ ok: Bool, _ message: String) {
    checks += 1
    if !ok { faults.append(message) }
  }
  static func all(_ view: NSView) -> [NSView] { view.isHidden ? [] : [view] + view.subviews.flatMap(all) }
  static func labels(_ view: NSView) -> [NSTextField] {
    all(view).compactMap { $0 as? NSTextField }.filter { !$0.isEditable && !$0.stringValue.isEmpty }
  }

  /// `text` is there once, whole, inside what holds it, and spoken as written.
  static func check(_ text: String, in root: NSView, _ place: String) {
    let found = labels(root).filter { $0.stringValue == text }
    guard found.count == 1, let label = found.first else { return expect(false, "\(place): \(found.count) times “\(text)”") }
    let fit = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: label.maximumNumberOfLines == 1 || !label.cell!.wraps ? 10_000 : label.frame.width, height: 10_000))
    expect(label.frame.width + 0.5 >= fit.width && label.frame.height + 1 >= fit.height, "\(place): “\(text)” needs \(fit), has \(label.frame.size)")
    expect(label.superview!.bounds.insetBy(dx: -0.5, dy: -0.5).contains(label.frame), "\(place): “\(text)” sticks out")
    expect(label.isAccessibilityElement() || label.cell!.isAccessibilityElement(), "\(place): VoiceOver skips “\(text)”")
    let spoken = [label.accessibilityValue() as? String, label.accessibilityLabel()]
    expect(spoken.contains(text), "\(place): VoiceOver reads \(spoken) for “\(text)”")
    for other in label.superview!.subviews where other !== label && !other.isHidden && other is NSControl {
      let shared = other.frame.intersection(label.frame)
      // A one-line label may be wider than its words.
      let words = label.frame.minX + fit.width
      expect(shared.isEmpty || shared.minX >= words, "\(place): something lies on “\(text)”")
    }
  }

  static let pictures = FileManager.default.temporaryDirectory.appendingPathComponent("T419-pictures")
  static func picture(_ name: String, _ view: NSView, on back: NSColor = .windowBackgroundColor) throws {
    view.layoutSubtreeIfNeeded()
    guard let page = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure(description: "No picture: \(name)") }
    view.cacheDisplay(in: view.bounds, to: page)
    let sheet = NSImage(size: view.bounds.size)
    sheet.lockFocus()
    view.effectiveAppearance.performAsCurrentDrawingAppearance { back.setFill(); view.bounds.fill() }
    page.draw(in: view.bounds)
    sheet.unlockFocus()
    let png = sheet.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])
    try png?.write(to: pictures.appendingPathComponent(name + ".png"))
  }
  static func mirror(_ view: NSView) {
    view.userInterfaceLayoutDirection = .rightToLeft
    view.subviews.forEach(mirror)
  }

  static func makeSettings() -> AppSettings {
    let suite = "orbit-app-texts-\(UUID())"
    return AppSettings(defaults: UserDefaults(suiteName: suite)!, shortcutName: KeyboardShortcuts.Name(suite))
  }

  static let pages: [(OrbitSettingsViewController.Tab, [String])] = [
    (.history, ["Pinned clips always stay. Clips on shelves go with the limits unless pinned.",
                "Clips to keep, without pinned (100 to 100,000)", "Space on disk in MB (100 or more)",
                "Shelves and the queue lose these clips too. The current clipboard, original files and exports stay."]),
    (.exports, ["Texts go to a Soltro folder that Spotlight and Time Machine skip. Images go straight to the folder you choose.",
                "Only your account can open them"]),
    (.filters, ["Skips a copy if a rule matches in the first 64 KB of its plain text, or if checking takes too long. Copies with only formatted text aren’t checked.",
"Kinds of clipboard data that Soltro skips"]),
  ]

  /// Settings' own window at its smallest and the page inside the smallest Library, and a wide one.
  static func settingsPages() throws {
    let settings = makeSettings()
    let sizes: [(String, Bool, NSSize)] = [("window", true, NSSize(width: 540, height: 900)), ("library", false, NSSize(width: 860, height: 900)),
                                           ("wide", false, NSSize(width: 1340, height: 900))]
    for (name, own, size) in sizes {
      for dark in [true, false] {
        for rtl in [false, true] {
          let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
          NSApp.appearance = appearance
          LibraryTheme.select(dark ? .graphite : .paper, persist: false)
          for (tab, texts) in pages {
            OrbitSettingsViewController.lastSelectedTab = tab
            let directory = try makeTemporaryStoreDirectory("app-texts")
            defer { try? FileManager.default.removeItem(at: directory) }
            var model: LibraryViewModel?, library: OrbitLibraryViewController?
            let controller: NSViewController
            if own {
              let page = OrbitSettingsViewController(settings: settings, onRevealFolder: { _ in }, directPaste: .init(isTrusted: { false }, openSettings: { _ in }))
              page.usesWindowToolbar = true
              controller = page
            } else {
              model = LibraryViewModel(store: try ClipStore(directory: directory), settings: settings, initialSection: .settings,
                                       onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
              library = OrbitLibraryViewController(model: model!)
              controller = library!
            }
            let window = NSWindow(contentViewController: controller)
            window.styleMask = .borderless
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.setFrame(NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size), display: false)
            defer { library?.teardown(); model?.teardown(); window.close() }
            controller.view.layoutSubtreeIfNeeded()
            if rtl { mirror(controller.view); controller.view.needsLayout = true; controller.view.layoutSubtreeIfNeeded() }
            let place = "\(name)-\(tab.title.lowercased())-\(dark ? "dark" : "light")\(rtl ? "-rtl" : "")"
            for text in texts { check(text, in: controller.view, place) }
            for field in all(controller.view).compactMap({ $0 as? NSTextField }) where tab == .history && field.isEditable {
              guard let words = field.superview?.superview.flatMap({ labels($0).first?.stringValue }) else { continue }
              let row = field.superview!.superview!, label = labels(row)[0], box = field.superview!.frame
              expect(label.frame.maxX + 8 <= box.minX || box.maxX + 8 <= label.frame.minX, "\(place): “\(words)” touches its field: \(label.frame), \(box)")
              if name != "wide" { try picture("row-\(place)-\(words.prefix(5))", row) }
              expect(field.accessibilityLabel() == words, "\(place): a field is called \(field.accessibilityLabel() ?? "nothing") beside “\(words)”")
            }
            try picture(place, controller.view)
          }
        }
      }
    }
    NSApp.appearance = nil
  }

  static func clearHistoryAlert() throws {
    let words = ClearCommand.clearHistory.confirmation
    expect(words.message == "Deletes every unpinned clip, also those on shelves and in the queue. Pinned clips are kept.", "Clear History says something else")
    for dark in [true, false] {
      let alert = NSAlert()
      alert.messageText = words.title
      alert.informativeText = words.message
      alert.addButton(withTitle: words.confirmButtonTitle)
      alert.addButton(withTitle: words.cancelButtonTitle)
      alert.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      alert.layout()
      let content = alert.window.contentView!
      check(words.message, in: content, "alert")
      try picture("clear-history-\(dark ? "dark" : "light")", content)
    }
  }

  /// The notch is black in light and dark, and one width everywhere.
  static func shelfHint() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("app-texts-shelf"))
    var ids: [String] = []
    for i in 0..<4 {
      if case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("Synthetic note \(i + 1)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) { ids.append(id.rawValue) }
    }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: UserDefaults(suiteName: "orbit-app-texts-shelf-\(UUID())")!)
    guard let shelf = hub.data.current else { throw Failure(description: "Setup: no shelf") }
    for filled in [false, true] {
      if filled { hub.update { record in for id in ids { record.add(id, to: shelf.id) } } }
      for rtl in [false, true] {
        let page = NotchShelfPage(store: store, queue: false), width = WorkspaceNotch.Destination.tool(.shelves).width
        page.frame = NSRect(x: 0, y: 0, width: width, height: page.height(for: width))
        if rtl { page.userInterfaceLayoutDirection = .rightToLeft }
        let window = NSWindow(contentRect: page.frame.offsetBy(dx: -10_000, dy: -10_000), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        defer { window.close() }
        page.refresh()
        try await Task.sleep(for: .milliseconds(300))
        let place = "shelf-\(filled ? "filled" : "empty")\(rtl ? "-rtl" : "")"
        check("Click or Space selects, double-click or Return pastes, ⌘C copies. ←→ move, ↓ clips, ↑ shelf.", in: page, place)
        try picture(place, page, on: .black)
      }
    }
  }

  static func noMatches() async throws {
    let directory = try makeTemporaryStoreDirectory("app-texts-search")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory)
    _ = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Synthetic note"))]), context: CaptureContext())
    for dark in [true, false] {
      LibraryTheme.select(dark ? .graphite : .paper, persist: false)
      let model = LibraryViewModel(store: store, settings: makeSettings(), initialSection: .library, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
      let controller = OrbitLibraryViewController(model: model), window = NSWindow(contentViewController: controller)
      window.styleMask = .borderless
      window.isReleasedWhenClosed = false
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      window.setFrame(NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: LibraryWindow.minimumContentSize), display: false)
      defer { controller.teardown(); model.teardown(); window.close() }
      model.reloadAll()
      model.updateQuery("zzqqxx")
      let deadline = ContinuousClock.now + .seconds(4)
      while !labels(controller.view).contains(where: { $0.stringValue.hasPrefix("No matches") }) {
        try require(ContinuousClock.now < deadline, "The search never said that nothing matches")
        try await Task.sleep(for: .milliseconds(30))
      }
      controller.view.layoutSubtreeIfNeeded()
      check("Try fewer words, or clear the search.", in: controller.view, "no matches")
      expect(all(controller.view).contains { $0 is NSButton || $0 is OrbitPillButton ? ($0.accessibilityLabel() ?? "").localizedCaseInsensitiveContains("clear") : false },
             "The words say clear, and no button does")
      try picture("no-matches-\(dark ? "dark" : "light")", controller.view)
    }
  }

  /// The menu's line: only with the switch on and no app, and it leads to Settings, Filters.
  static func savingNothing() async throws {
    for unavailable in [false, true] {
      let folder = try makeTemporaryStoreDirectory("app-texts-menu")
      defer { try? FileManager.default.removeItem(at: folder) }
      let settings = makeSettings(), board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }
      environment.makeSettings = { settings }
      environment.ordinaryStore = folder
      environment.openBenchStore = { nil }
      environment.isBenchLaunch = { false }
      environment.openStore = { directory, values in
        if unavailable { throw Failure(description: "synthetic") }
        return try ClipStore(directory: directory, settings: values)
      }
      environment.makeCapture = { store, current in CaptureService(store: store, captureCurrentOnStart: current, defaults: UserDefaults(suiteName: "orbit-app-texts-capture-\(UUID())")!, pasteboard: board) }
      environment.startCapture = { _ in }
      environment.startDrops = { _ in }
      environment.registerHotkey = { _ in }
      environment.requestAccessibility = {}
      environment.explainUnavailable = { _ in false }
      let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      let menu = app.statusMenu, title = "Saving nothing: no app is allowed", state = unavailable ? "no history" : "history"
      /// Opens the menu, as AppKit does.
      func shown() -> Bool {
        app.menuNeedsUpdate(menu); menu.update()
        return menu.items.contains { $0.title == title && !$0.isHidden && $0.isEnabled }
      }
      try require(!shown(), "\(state): the line shows with the settings of a new user")
      settings.values.ignoredApps = []
      try require(!shown(), "\(state): the line shows with the switch off")
      settings.values.ignoreAllAppsExceptListed = true
      try require(!settings.initialStoreSettings.permitsCapture(from: "com.example.any") && !settings.initialStoreSettings.permitsCapture(from: nil), "\(state): something is saved after all")
      try require(shown(), "\(state): no line, though nothing is saved")
      settings.addIgnoredApps(["com.example.allowed"])
      try require(!shown(), "\(state): the line stays after an app was added")
      settings.values.ignoredApps = []
      try require(shown(), "\(state): the line doesn't come back")
      settings.values.ignoreAllAppsExceptListed = false
      try require(!shown(), "\(state): the line stays after the switch went off")
      settings.values.ignoreAllAppsExceptListed = true
      try require(shown(), "\(state): the line doesn't come back")

      func filtersWindow() -> NSWindow? {
        NSApp.windows.first { window in
          window.isVisible && window.contentView.map { labels($0).contains { $0.stringValue == "Allowed Applications" } } == true
        }
      }
      func filtersAreOpen() -> Bool { filtersWindow() != nil }
      OrbitSettingsViewController.lastSelectedTab = .general
      menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
      try await Task.sleep(for: .milliseconds(300))
      try require(filtersAreOpen() && OrbitSettingsViewController.lastSelectedTab == .filters, "\(state): the line doesn't open Settings, Filters")
      // Settings is open at another tab.
      guard let page = settingsPage(in: filtersWindow()?.contentViewController) else { throw Failure(description: "\(state): no Settings page") }
      page.select(.history)
      try require(!filtersAreOpen(), "Setup: still on Filters")
      menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
      try await Task.sleep(for: .milliseconds(300))
      try require(filtersAreOpen(), "\(state): the line leaves an open Settings page at History")
      // The ordinary item keeps the tab that was used last.
      page.select(.history)
      menu.performActionForItem(at: menu.indexOfItem(withTitle: "Settings…"))
      try require(OrbitSettingsViewController.lastSelectedTab == .history, "\(state): Settings… changed the tab")
      NSApp.windows.filter(\.isVisible).forEach { $0.close() }
    }
  }
  static func settingsPage(in controller: NSViewController?) -> OrbitSettingsViewController? {
    (controller as? OrbitSettingsViewController) ?? controller?.children.lazy.compactMap { settingsPage(in: $0) }.first
  }
}
