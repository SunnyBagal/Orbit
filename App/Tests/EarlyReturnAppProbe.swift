import AppKit
import ClipCore
import ClipCoreTestSupport

/// An early Return waits for the app the person came from. A paste made meanwhile replaces it, so the
/// clipboard ends on the newer clip. The frontmost app is simulated and the pasteboard is private.
@main @MainActor
enum EarlyReturnAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() async {
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      LibraryWindow.benchOffscreen = true
      try await verify()
    } catch {
      print("FAIL setup: \(error)")
      exit(1)
    }
    if failures > 0 { exit(1) }
    print("A later paste replaces a Return that still waits for its app")
  }

  /// Waits up to five seconds. Only a failure uses all of it.
  static func wait(_ done: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !done() {
      guard ContinuousClock.now < deadline else { return false }
      try await Task.sleep(for: .milliseconds(10))
    }
    return true
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("early-return")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    func ingest(_ count: Int, _ text: String) throws -> ItemID {
      guard case .stored(let id) = try store.ingest(
        RecordingSnapshot(changeCount: count, [(PasteboardTypes.plainText, .text(text))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date(timeIntervalSinceNow: Double(count - 10))))
      else { throw CocoaError(.fileWriteUnknown) }
      return id
    }
    let older = try ingest(1, "Synthetic older"), newer = try ingest(2, "Synthetic newer")
    guard let editor = NSWorkspace.shared.runningApplications.first(where: {
      $0 != .current && !$0.isTerminated && $0.activationPolicy == .regular
    }), let screen = NSScreen.main else { throw CocoaError(.fileNoSuchFile) }

    let suite = "orbit-early-return-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileNoSuchFile) }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var front: NSRunningApplication? = editor
    var writes: [ItemID] = [], posts = 0
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    environment.frontmostApp = { front }
    let app = OrbitApp(environment: environment) { id, mode, store, completion in
      writes.append(id)
      Paster.paste(id, mode: mode, store: store, destination: Paster.Destination(pid: editor.processIdentifier),
                   decision: PasteDecision { true }, pasteboard: pasteboard, frontmostApp: { front?.processIdentifier },
                   postCommandV: { posts += 1 }, completion: completion)
    }
    defer { withExtendedLifetime(app) {} }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(screen: screen))
    guard let panel = NSApp.windows.first(where: { $0.accessibilityLabel() == "Soltro Text History" }),
          let table = table(in: panel.contentView) else { throw CocoaError(.fileNoSuchFile) }
    let hub = OrbitWorkspace.shared

    func press(_ key: UInt16, _ characters: String) throws {
      guard let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: panel.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
        isARepeat: false, keyCode: key) else { throw CocoaError(.fileNoSuchFile) }
      panel.sendEvent(event)
    }
    /// Open in notch from the Library, with Orbit still the app in front.
    func openInNotch() async throws {
      front = editor
      hub.openLibrary?()
      front = .current
      hub.openClipboard?()
      guard try await wait({ panel.isVisible && table.selectedRow == 0 }) else { throw CocoaError(.fileNoSuchFile) }
    }
    /// Return on the older clip, before its app is back.
    func earlyReturn() async throws {
      writes = []
      posts = 0
      try await openInNotch()
      try press(125, "\u{F701}")
      guard table.selectedRow == 1 else { throw CocoaError(.fileNoSuchFile) }
      try press(36, "\r")
      check(writes.isEmpty, "the early Return waits")
    }
    /// The app comes back. The old Return would act within its half second.
    func settle(_ name: String, posts expected: Int) async throws {
      front = editor
      _ = try await wait { !writes.isEmpty }
      try await Task.sleep(for: .milliseconds(800))
      check(writes == [newer], "\(name): only the newer clip is written")
      check(pasteboard.string(forType: .string) == "Synthetic newer", "\(name): the clipboard ends on it")
      check(posts == expected, "\(name): ⌘V is sent \(expected) times")
    }

    // Nothing is awaited between the two pastes, so the first is still waiting at the second.
    try await earlyReturn()
    app.workspaceNotch.paste?(newer)
    try await settle("a clip on the notch", posts: 0)

    try await earlyReturn()
    hub.editQueue { $0 = [newer.rawValue] }
    hub.pasteNext?()
    try await settle("the queue", posts: 0)

    // Reopening takes a moment. If the first Return gave up before the second came, try again.
    var raced = false
    for _ in 0..<10 where !raced {
      try await earlyReturn()
      try await openInNotch()
      raced = writes.isEmpty
      if raced { try press(36, "\r") } else { try press(53, "\u{1B}") }
    }
    check(raced, "the second Return came while the first waited")
    try await settle("a second early Return", posts: 1)

    // Alone, it still pastes.
    try await earlyReturn()
    front = editor
    check(try await wait { !writes.isEmpty } && writes == [older] && posts == 1, "a lone early Return still pastes once")
  }

  static func table(in view: NSView?) -> HistoryTableView? {
    guard let view else { return nil }
    if let table = view as? HistoryTableView { return table }
    for child in view.subviews { if let found = table(in: child) { return found } }
    return nil
  }
}
