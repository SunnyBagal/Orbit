import AppKit
import ClipCore
import ClipCoreTestSupport

/// Orbit itself is in front and has no window: after ⌘-Tab, or after its Library has closed. A paste
/// from a panel, the notch or the queue then sends no ⌘V, for Orbit would get it. The clip is on the
/// clipboard, and Orbit says so. The app in front is simulated, ⌘V is counted and never sent, and the
/// pasteboard is private.
@main @MainActor
enum PasteFromOrbitAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String, _ detail: String = "") {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what + (ok || detail.isEmpty ? "" : " | " + detail))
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
    print("With Orbit in front a paste only copies, and says so")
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
    let folder = try makeTemporaryStoreDirectory("paste-from-orbit")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    guard case .stored(let clip) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Synthetic clip"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw CocoaError(.fileWriteUnknown) }
    guard let other = NSWorkspace.shared.runningApplications.first(where: {
      $0 != .current && !$0.isTerminated && $0.activationPolicy == .regular
    }), let screen = NSScreen.main else { throw CocoaError(.fileNoSuchFile) }

    let suite = "orbit-paste-from-orbit-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileNoSuchFile) }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    var front: NSRunningApplication? = other, posts = 0, outcome: Paster.Outcome?
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    environment.frontmostApp = { front }
    weak var me: OrbitApp?
    let app = OrbitApp(environment: environment) { id, mode, store, completion in
      // The app's own choice of where to paste.
      Paster.paste(id, mode: mode, store: store, destination: me?.snapshotDestination(for: mode),
                   decision: PasteDecision { true }, pasteboard: pasteboard, frontmostApp: { front?.processIdentifier },
                   postCommandV: { posts += 1 }) { outcome = $0; completion($0) }
    }
    me = app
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
    func openPanel() async throws {
      hub.openClipboard?()
      guard try await wait({ panel.isVisible && table.selectedRow == 0 }) else { throw CocoaError(.fileNoSuchFile) }
    }
    func paste(_ name: String, sent: Int, _ act: () async throws -> Void) async throws {
      posts = 0
      outcome = nil
      pasteboard.clearContents()
      try await act()
      _ = try await wait { outcome != nil }
      check(posts == sent, "\(name): ⌘V is sent \(sent) times", "\(posts)")
      check(pasteboard.string(forType: .string) == "Synthetic clip", "\(name): the clip is on the clipboard")
      guard sent == 0 else { return check(outcome?.result == .pasted, "\(name): it counts as pasted") }
      check(outcome?.result == .copiedOnly, "\(name): it counts as copied only")
      check(outcome?.notice == PasteNotice(title: "Copied.", detail: "Press ⌘V to paste."), "\(name): Orbit says what to do")
    }
    func fromPanel() async throws {
      try await openPanel()
      try press(36, "\r")
    }

    try await paste("control, another app in front, panel", sent: 1, fromPanel)
    front = .current
    try await paste("Orbit in front, panel", sent: 0, fromPanel)
    try await paste("Orbit in front, notch", sent: 0) { app.workspaceNotch.paste?(clip) }
    hub.editQueue { $0 = [clip.rawValue] }
    try await paste("Orbit in front, queue", sent: 0) { hub.pasteNext?() }
    check(hub.data.queue == [clip.rawValue], "Orbit in front, queue: the clip stays in it")
    hub.editQueue { $0 = [] }

    // The Library opens over the other app and closes; Orbit stays in front.
    front = other
    hub.openLibrary?()
    front = .current
    try await openPanel()
    try press(53, "\u{1B}")
    _ = try await wait { !panel.isVisible }
    try await paste("the Library was open, panel", sent: 0, fromPanel)

    front = nil
    try await paste("no app in front, panel", sent: 0, fromPanel)
    front = other
    try await paste("control, the other app is back, panel", sent: 1, fromPanel)
  }

  static func table(in view: NSView?) -> HistoryTableView? {
    guard let view else { return nil }
    if let table = view as? HistoryTableView { return table }
    for child in view.subviews { if let found = table(in: child) { return found } }
    return nil
  }
}
