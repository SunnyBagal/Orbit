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
    standIns()
    /// One part that can't go on doesn't hide the others.
    func part(_ name: String, _ run: () async throws -> Void) async {
      do { try await run() } catch { check(false, "\(name) stopped", "\(error)") }
    }
    await part("Settings without a history") { try await settingsAlone() }
    await part("the Library and Settings") { try await twoWindows() }
  }

  // MARK: Stand-ins

  /// The guard lets no window become key and never brings Orbit to the front, so the probe says what is.
  static var keyed: NSWindow?, inFront = false
  static func standIns() {
    let isKey: @convention(block) (AnyObject) -> Bool = { window in MainActor.assumeIsolated { window === keyed } }
    method_setImplementation(class_getInstanceMethod(NSWindow.self, NSSelectorFromString("isKeyWindow"))!, imp_implementationWithBlock(isKey))
    let isActive: @convention(block) (AnyObject) -> Bool = { _ in MainActor.assumeIsolated { inFront } }
    method_setImplementation(class_getInstanceMethod(NSApplication.self, NSSelectorFromString("isActive"))!, imp_implementationWithBlock(isActive))
  }

  /// Orbit as it launches, with Keep in Dock off, so the icon is there only for a window.
  @MainActor final class Person {
    struct NoHistory: Error {}
    var policies: [NSApplication.ActivationPolicy] = [], pasted = 0, bench = true
    let app: OrbitApp
    private(set) var clip: ItemID?

    init(_ defaults: UserDefaults, history: Bool, from front: NSRunningApplication?) throws {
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
      environment.frontmostApp = { front }
      environment.mayStayInDock = true
      environment.applyPolicy = { policy, _ in me?.policies.append(policy); return true }
      app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in me?.pasted += 1 })
      me = self
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      bench = false
      clip = saved
    }

    var library: NSWindow? { NSApp.windows.first { $0.title == "Orbit" && $0.isVisible } }
    var settings: NSWindow? { NSApp.windows.first { $0.toolbar?.identifier == "OrbitSettingsToolbar" && $0.isVisible } }
    /// As Settings… in the menu does.
    func openSettings() { app.perform(NSSelectorFromString("showSettings")) }
  }

  static func with(history: Bool, from front: NSRunningApplication? = nil, _ body: (Person) async throws -> Void) async throws {
    let suite = "focus-stays-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(what: "no defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let person = try Person(defaults, history: history, from: front)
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
    // Only its identity is used. It is never brought forward: Orbit counts as active only for the one call below.
    guard let other = NSWorkspace.shared.runningApplications.first(where: { $0 != .current && !$0.isTerminated && $0.activationPolicy == .regular }) else { throw Failure(what: "no other app") }
    try await with(history: true, from: other) { person in
      person.openSettings()
      await pause(200)
      guard let library = person.library, let open = all(library.contentView).compactMap({ $0 as? OrbitPillButton }).first(where: { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == "Open in Window" }) else { throw Failure(what: "no Open in Window") }
      open.onPress?()
      await pause(100)
      guard let settings = person.settings, let clip = person.clip else { throw Failure(what: "no second window") }

      // Paste next goes back to the other app by closing the Library, which it can't while Settings is open too.
      let hub = OrbitWorkspace.shared
      hub.update { $0.queue = [clip.rawValue] }
      keyed = library
      inFront = true
      hub.pasteNext?()
      inFront = false
      keyed = nil
      await pause(100)
      check(library.isVisible && settings.isVisible && person.pasted == 0 && hub.data.queue == [clip.rawValue],
            "2 Paste next with Settings open too closes and pastes nothing, and the queue stays", "\(library.isVisible) \(settings.isVisible) \(person.pasted) \(hub.data.queue.count)")
      check(NSApp.windows.contains { $0.isVisible && $0.accessibilityLabel()?.hasPrefix("Close Settings first.") == true }, "2 and says what to do")
      hub.update { $0.queue = [] }

      library.close()
      await pause(100)
      check(settings.isVisible && person.policies == [.regular], "2 closing the Library leaves Settings its icon", "\(person.policies.map(\.rawValue))")
      settings.close()
      await pause(100)
      check(person.policies == [.regular, .accessory], "2 and the icon goes with the last window", "\(person.policies.map(\.rawValue))")
    }
  }
}
