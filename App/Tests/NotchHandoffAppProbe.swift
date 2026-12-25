import AppKit
import ClipCore
import ClipCoreTestSupport

/// P2: Open in notch from the Library, then Return before the previous app is back in front.
/// The frontmost app is simulated, the pasteboard is private and ⌘V is only counted. Running apps
/// are used as identities and never activated.
@main
@MainActor
enum NotchHandoffAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
      guard ContinuousClock.now < deadline else { throw Failure(description: message) }
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  static func main() async {
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      LibraryWindow.benchOffscreen = true
      try await verify()
    } catch {
      print("NotchHandoffAppProbe: \(error)")
      exit(1)
    }
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("notch-handoff")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    guard case .stored(let id) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Synthetic handoff"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date()))
    else { throw Failure(description: "The fixture was not stored") }

    let apps = NSWorkspace.shared.runningApplications.filter {
      $0 != .current && !$0.isTerminated && $0.activationPolicy == .regular
    }
    try require(apps.count >= 2, "P2 needs two ordinary app identities")
    let editor = apps[0], other = apps[1]

    let suite = "orbit-notch-handoff-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No scratch defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    var front: NSRunningApplication? = editor
    var chosen: Paster.Destination?
    var writes: [ItemID] = []
    var posts = 0
    var outcome: Paster.Outcome?
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    environment.frontmostApp = { front }
    let app = OrbitApp(environment: environment) { id, mode, store, completion in
      writes.append(id)
      Paster.paste(id, mode: mode, store: store, destination: chosen, decision: PasteDecision { true },
                   pasteboard: pasteboard, frontmostApp: { front?.processIdentifier },
                   postCommandV: { posts += 1 }) { outcome = $0; completion($0) }
    }
    defer { withExtendedLifetime(app) {} }
    guard let screen = NSScreen.main else { throw Failure(description: "No backing screen") }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(screen: screen))
    guard let panel = NSApp.windows.first(where: { $0.accessibilityLabel() == "Soltro Text History" }),
          let table = table(in: panel.contentView) else { throw Failure(description: "No text panel") }
    let hub = OrbitWorkspace.shared

    /// The Library over `editor`, then Open in notch, with Orbit still the app in front.
    func openInNotch() async throws {
      writes = []
      posts = 0
      outcome = nil
      front = editor
      hub.openLibrary?()
      front = .current
      hub.openClipboard?()
      try await eventually("Open in notch showed no selected row") { panel.isVisible && table.selectedRow == 0 }
      chosen = app.snapshotDestination(for: .normal)
    }
    func pressReturn() throws {
      guard let event = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
        isARepeat: false, keyCode: 36) else { throw Failure(description: "No Return event") }
      panel.sendEvent(event)
    }

    // Return comes first, then the editor.
    try await openInNotch()
    try require(chosen?.pid == editor.processIdentifier, "P2 Return did not aim at the app the person came from")
    try pressReturn()
    try await Task.sleep(for: .milliseconds(80))
    try require(writes.isEmpty && posts == 0, "P2 Return acted before the editor was back")
    front = editor
    try await eventually("P2 the waiting Return never pasted") { outcome != nil }
    try require(writes == [id] && posts == 1 && outcome?.result == .pasted, "P2 the waiting Return did not paste once")

    // Nothing in front for a moment, as while macOS switches apps, is still a switch under way.
    try await openInNotch()
    front = nil
    try pressReturn()
    try await Task.sleep(for: .milliseconds(80))
    try require(writes.isEmpty, "P2 Return gave up while no app was in front")
    front = editor
    try await eventually("P2 Return never pasted after a gap") { outcome != nil }
    try require(posts == 1, "P2 Return after a gap posted \(posts) times")

    // Another app comes forward instead, or none does: the clip is copied and nothing is posted.
    for (name, arrival) in [("another app", other), ("Orbit", NSRunningApplication.current)] {
      try await openInNotch()
      try pressReturn()
      front = arrival
      try await eventually("P2 Return never ended with \(name) in front") { outcome != nil }
      try require(posts == 0 && writes == [id] && outcome?.result == .copiedOnly, "P2 pasted into \(name)")
    }

    // The editor is back before Return: no wait. An app the person moved to since is where it goes.
    for current in [editor, other] {
      try await openInNotch()
      front = current
      chosen = app.snapshotDestination(for: .normal)
      try require(chosen?.pid == current.processIdentifier, "P2 the handoff outlived the switch")
      try pressReturn()
      try require(posts == 1 && outcome?.result == .pasted, "P2 a settled Return did not paste at once")
    }

    // Closed without pasting: a later paste from Orbit must not reuse the old handoff.
    try await openInNotch()
    panel.onEscape()
    try require(app.snapshotDestination(for: .normal)?.pid == ProcessInfo.processInfo.processIdentifier,
                "P2 a closed notch kept its handoff")
    try require(app.snapshotDestination(for: .copyOnly) == nil, "Copy only has no destination")
    print("Open in notch: early Return waits, pastes once, and never into Orbit or another app.")
  }

  static func table(in view: NSView?) -> HistoryTableView? {
    guard let view else { return nil }
    if let table = view as? HistoryTableView { return table }
    for child in view.subviews { if let found = table(in: child) { return found } }
    return nil
  }
}

private extension NSWindow {
  func onEscape() {
    guard let event = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
      windowNumber: windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
      isARepeat: false, keyCode: 53) else { return }
    sendEvent(event)
  }
}
