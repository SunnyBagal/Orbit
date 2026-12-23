import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// Paste next and Copy Next beside "Paste with ⌘V", through the app's own actions. A clip that ⌘V has
/// just put on the clipboard must not be given out a second time. Synthetic clips, a private
/// pasteboard, synthetic key events and no live tap.
@main @MainActor
struct PasteQueueNextAppProbe {
  struct Failure: Error {}

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    var finished = false
    Task { @MainActor in
      do { try await verify() } catch { print("Paste next beside ⌘V stopped: \(error)"); exit(1) }
      print("Paste next beside ⌘V: \(checks) checks, \(failed) failed")
      if failed > 0 { exit(1) }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
  }

  static var checks = 0, failed = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String) {
    checks += 1
    if !ok { failed += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name) | \(seen)")
  }

  static let hub = OrbitWorkspace.shared
  static let board = NSPasteboard.withUniqueName()
  static var mode: PasteQueueMode!
  static var notes: [String] = []
  /// What the stand-in app read: whose ⌘V it was, then the text.
  static var pasted: [String] = []
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  static func read(_ who: String, after ms: Int) {
    Task { @MainActor in
      await pause(ms)
      pasted.append(who + ":" + (board.string(forType: .string) ?? "nothing"))
    }
  }

  /// The person's ⌘V, on a thread of its own like the tap's. The app reads `delay` ms later.
  static func press(readAfter delay: Int) async {
    guard let tap = mode.tap else { return }
    let taken = await withCheckedContinuation { done in
      Thread.detachNewThread {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)!
        event.flags = .maskCommand
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        done.resume(returning: tap.received(.keyDown, event))
      }
    }
    if !taken { read("key", after: delay) }
  }

  static func begin(_ ids: [String]) async {
    mode.turnOff()
    await pause(600)
    hub.update { $0.queue = ids }
    pasted = []
    notes = []
    board.clearContents()
    board.setString("before", forType: .string)
    mode.turnOn()
    await pause(80)
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    defer { board.releaseGlobally() }
    let store = try ClipStore(directory: try makeTemporaryStoreDirectory())
    var ids: [String] = []
    for (n, word) in ["one", "two", "three"].enumerated() {
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n + 1, [(PasteboardTypes.plainText, .text(word))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date())) else { throw Failure() }
      ids.append(id.rawValue)
    }

    let suite = "orbit-paste-next-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    var environment = LaunchEnvironment()
    environment.makeSettings = { settings }
    environment.dismissAccessibilityWelcome = {}
    environment.makePasteMode = { store in
      var environment = PasteQueueMode.Environment()
      environment.pasteboard = board
      environment.isTrusted = { true }
      environment.pasteKey = { 9 }
      environment.ownsKeyboard = { false }
      environment.repeatDelay = { 0.3 }
      environment.startTap = { _ in true }
      return PasteQueueMode(hub: hub, store: store, environment: environment)
    }
    let app = OrbitApp(environment: environment) { id, mode, store, completion in
      Paster.paste(id, mode: mode, store: store, decision: PasteDecision { true }, pasteboard: board,
                   frontmostApp: { 1 }, postCommandV: { read("next", after: 20) }, completion: completion)
    }
    defer { withExtendedLifetime(app) {} }
    app.configureHistoryPanels(store: store, geometry: NotchGeometry(
      screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200))
    guard let made = hub.pasteMode else { throw Failure() }
    mode = made
    mode.tell = { notes.append($0.title) }
    func left() -> [Int] { hub.data.queue.compactMap { ids.firstIndex(of: $0) } }

    await begin(ids)
    await press(readAfter: 200)
    hub.pasteNext?()
    await pause(500)
    check(pasted == ["key:one"] && left() == [1, 2] && notes.count == 1, "Paste next before the app has read ⌘V's clip: not pasted twice, and a note", "\(pasted), left \(left()), \(notes)")
    hub.pasteNext?()
    await pause(500)
    check(pasted == ["key:one", "next:two"] && left() == [2], "Paste next afterwards: the next clip", "\(pasted), left \(left())")
    await press(readAfter: 5)
    await pause(60)
    check(pasted.last == "key:three" && left().isEmpty, "then ⌘V: the one after it", "\(pasted), left \(left())")

    await begin(ids)
    await press(readAfter: 200)
    hub.copyNext?()
    await pause(500)
    check(pasted == ["key:one"] && left() == [1, 2] && notes.count == 1, "Copy Next before the app has read: the queue moves on by one, with a note", "\(pasted), left \(left()), \(notes)")

    await begin(ids)
    await press(readAfter: 200)
    mode.turnOff()
    hub.pasteNext?()
    await pause(500)
    check(pasted == ["key:one"] && left() == [1, 2], "Paste next after Stop, before the app has read: not pasted twice", "\(pasted), left \(left())")

    // Nothing has read it for this long, so it wasn't pasted.
    await begin(ids)
    await press(readAfter: 60_000)
    await pause(1_600)
    hub.pasteNext?()
    await pause(200)
    check(pasted == ["next:one"] && left() == [1, 2], "Paste next when no app has read the clip in 1.6 s: that clip", "\(pasted), left \(left())")

    // Without a ⌘V of the queue nothing has to wait.
    await begin(ids)
    hub.pasteNext?()
    await pause(100)
    hub.pasteNext?()
    await pause(100)
    check(pasted == ["next:one", "next:two"] && left() == [2] && notes.isEmpty, "Paste next twice, without ⌘V: two clips", "\(pasted), left \(left()), \(notes)")
    mode.turnOff()
  }
}
