import AppKit
import ClipCore
import ClipCoreTestSupport

/// Orbit must not look healthy when its history won't open. Runs the real launch path with a
/// store that can't open, then opens it again:
/// - the status item and the menu's first lines say so, Quit stays, and history items are hidden;
/// - nothing is captured, and the store's files are untouched;
/// - asking for the Library explains the problem;
/// - Try Again starts everything once, and later retries start nothing again.
/// Disposable folders, a private pasteboard, and no hotkey, prompt, drag monitor or status item.
@main
@MainActor
enum HistoryUnavailableAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await verify()
      print("History unavailable: visible state, untouched store, explained Library, and a retry that starts everything once passed.")
    } catch {
      print("History unavailable probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  /// Every file in `folder`, by relative path, with its bytes.
  static func contents(of folder: URL) throws -> [String: Data] {
    var files: [String: Data] = [:]
    for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
      var isFolder: ObjCBool = false
      let url = folder.appendingPathComponent(path)
      guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue else { continue }
      files[path] = try Data(contentsOf: url)
    }
    return files
  }

  static func visibleTitles(_ menu: NSMenu) -> [String] {
    menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
  }

  static func choose(_ title: String, in menu: NSMenu) throws {
    let index = menu.indexOfItem(withTitle: title)
    try require(index >= 0 && !menu.items[index].isHidden, "The menu has no visible \(title)")
    menu.performActionForItem(at: index)
  }

  static func copy(_ text: String, to pasteboard: NSPasteboard) {
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("history-unavailable")
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "history-unavailable-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    // A real store with one clip, whose database is then swapped for bytes SQLite can't open.
    do {
      let seeded = try ClipStore(directory: folder)
      _ = try seeded.ingest(
        RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text(String(repeating: "Earlier synthetic note. ", count: 400)))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.notes"))
      try await seeded.drainBackgroundWork()
    }
    let database = folder.appendingPathComponent("orbit.sqlite")
    let healthy = try contents(of: folder)
    guard let goodDatabase = healthy["orbit.sqlite"] else { throw Failure(description: "No database to damage") }
    for sidecar in ["orbit.sqlite-wal", "orbit.sqlite-shm"] {
      try? FileManager.default.removeItem(at: folder.appendingPathComponent(sidecar))
    }
    let damaged = Data("not a database, on purpose ".utf8) + Data(repeating: 0x5A, count: 8_192)
    try damaged.write(to: database)
    let before = try contents(of: folder)
    try require(before.keys.contains { $0.hasPrefix("blobs/") }, "The fixture needs a blob on disk")

    var opened: [URL] = []
    var started: [String] = []
    var explanations: [HistoryUnavailableAlert] = []
    var answerTryAgain = { false }
    var injected: (any Error)?
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = { AppSettings(defaults: defaults) }
    environment.ordinaryStore = folder
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.openStore = { directory, settings in
      opened.append(directory)
      if let injected { throw injected }
      return try ClipStore(directory: directory, settings: settings)
    }
    environment.makeCapture = { store, current in
      CaptureService(store: store, captureCurrentOnStart: current, defaults: defaults, pasteboard: pasteboard)
    }
    var captures: [CaptureService] = []
    environment.startCapture = { started.append("capture"); captures.append($0); $0.start() }
    environment.startDrops = { _ in started.append("drops") }
    environment.registerHotkey = { _ in started.append("hotkey") }
    environment.requestAccessibility = { started.append("accessibility") }
    environment.explainUnavailable = { explanations.append($0); return answerTryAgain() }
    defer { captures.forEach { $0.stop() } }

    copy("Synthetic copy made while history is unavailable", to: pasteboard)
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    let menu = app.statusMenu
    let healthyImage = BrandIcons.menuBar(accessibilityDescription: "Soltro")
      ?? NSImage(systemSymbolName: "circle.dotted", accessibilityDescription: "Soltro")

    func checkUnavailable(_ step: String) throws {
      try require(app.indicator.problem == .historyUnavailable(.other), "\(step): the status item doesn't show the problem")
      try require(app.indicator.image?.accessibilityDescription == "Soltro (History Unavailable)"
                    && app.indicator.image?.tiffRepresentation != healthyImage?.tiffRepresentation,
                  "\(step): the status item still looks healthy")
      try require(app.indicator.toolTip == "History unavailable. Soltro isn’t saving copies.", "\(step): wrong tooltip")
      app.menuNeedsUpdate(menu)
      try require(visibleTitles(menu) == ["History unavailable. Soltro isn’t saving copies.", "Try Again",
                                          "Open Soltro Library…", "Settings…", "About Soltro", "Quit Soltro"],
                  "\(step): unexpected menu \(visibleTitles(menu))")
      try require(menu.items.last?.action == #selector(NSApplication.terminate(_:)), "\(step): Quit is gone")
      try require(started.isEmpty, "\(step): started \(started) without history")
      for (path, bytes) in before {
        let now = try? Data(contentsOf: folder.appendingPathComponent(path))
        try require(now == bytes, "\(step): \(path) changed or was removed")
      }
    }
    try checkUnavailable("Launch")
    try await Task.sleep(for: .milliseconds(700)) // longer than one capture poll
    try checkUnavailable("After a copy")

    // The Library: from the menu, and from a Dock or Spotlight reopen.
    try choose("Open Soltro Library…", in: menu)
    try require(explanations.count == 1, "Opening the Library from the menu explained nothing")
    _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    try require(explanations.count == 2, "A Dock or Spotlight reopen explained nothing")
    try require(explanations[0].title == "Soltro can’t open its history" && explanations[0].message.contains("isn’t saving copies"),
                "The explanation doesn't say what is wrong")

    // A retry that fails says so, and starts nothing.
    try choose("Try Again", in: menu)
    try require(opened.count == 2 && explanations.count == 3, "A failed retry gave no answer")
    try checkUnavailable("Failed retry")
    for (error, text) in [(POSIXError(.ENOSPC) as any Error, "disk is full"), (POSIXError(.EACCES), "permission")] {
      injected = error
      try choose("Try Again", in: menu)
      try require(explanations.last?.message.contains(text) == true, "The explanation doesn't mention: \(text)")
    }
    injected = nil

    // The cause is fixed while the explanation is open: Try Again there opens the Library too.
    answerTryAgain = {
      try? goodDatabase.write(to: database)
      for sidecar in ["orbit.sqlite-wal", "orbit.sqlite-shm"] where healthy[sidecar] != nil {
        try? healthy[sidecar]?.write(to: folder.appendingPathComponent(sidecar))
      }
      return true
    }
    try choose("Open Soltro Library…", in: menu)
    let library = NSApp.windows.first { $0.title == "Soltro" && $0.isVisible }
    defer { library?.close() }
    try require(library != nil, "The Library didn't open after a successful retry")
    try require(app.indicator.problem == nil && app.indicator.image?.accessibilityDescription == "Soltro",
                "The status item still shows a problem")
    try require(started.sorted() == ["accessibility", "capture", "drops", "hotkey"], "Started \(started)")
    try require(Set(opened) == [folder], "Orbit tried another store")
    app.menuNeedsUpdate(menu)
    let titles = visibleTitles(menu)
    try require(titles.first == "Open Soltro Library…" && !titles.contains("Try Again") && titles.contains("Clear History…")
                  && titles.contains("Pause Capture") && titles.contains("Open on Hover"), "Unexpected healthy menu \(titles)")
    try require(Set(titles).count == titles.count, "Duplicate menu items \(titles)")

    // Asking again is harmless: nothing opens or starts twice.
    let opens = opened.count
    let tryAgain = menu.items[menu.indexOfItem(withTitle: "Try Again")]
    NSApp.sendAction(tryAgain.action!, to: tryAgain.target, from: tryAgain)
    _ = app.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
    try require(opened.count == opens && started.count == 4, "A second retry started things again")

    // Capture works, through the recovered store that still holds the earlier clip. A copy is
    // stored once, so there is one poller.
    let reader = try ClipStore(directory: folder)
    copy("Synthetic copy after recovery", to: pasteboard)
    try await eventually("No capture after recovery") {
      (try? reader.page(.text, limit: 10).items.contains { $0.title == "Synthetic copy after recovery" }) == true
    }
    let items = try reader.page(.text, limit: 10).items
    try require(items.contains { $0.title.hasPrefix("Earlier synthetic note") }, "The earlier clip is gone")
    try require(items.first { $0.title == "Synthetic copy after recovery" }?.numberOfCopies == 1, "The copy was captured twice")
  }
}
