import AppKit
import ClipCore
import ClipCoreTestSupport

/// The launched app moves a resting timer on its clipboard check, stops with the screens and is right
/// when they wake. A made-up timer, a private pasteboard and an empty store.
@main
@MainActor
enum TimerClockLaunchAppProbe {
  private static var failures: [String] = []

  private static func check(_ passed: Bool, _ what: String) {
    if !passed { failures.append(what) }
  }

  private static func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "OrbitTimerLaunch." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!, board = NSPasteboard.withUniqueName()
    let directory = try makeTemporaryStoreDirectory("timer-launch")
    defer {
      defaults.removePersistentDomain(forName: suite)
      board.releaseGlobally()
      try? FileManager.default.removeItem(at: directory)
    }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)

    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = { AppSettings(defaults: defaults) }
    environment.ordinaryStore = directory
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { true }  // No agent sweep.
    environment.makeCapture = { store, _ in CaptureService(store: store, defaults: defaults, pasteboard: board) }
    environment.makeDrops = { store in
      DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                            isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    }
    environment.startDrops = { _ in }
    environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}
    environment.dismissAccessibilityWelcome = {}
    environment.explainUnavailable = { _ in false }
    var capture: CaptureService?
    environment.startCapture = { capture = $0; $0.start() }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    guard let capture else { fatalError("no capture") }

    let rest = app.workspaceNotch.rest
    hub.onChange = nil  // The badges stay on the made-up screen below.
    let started = Date()
    hub.update(activity: true) {
      $0.sessions = [WatchSession(app: "Editor", bundle: "example.editor", agent: nil, started: started, resumed: started)]
    }
    rest.configure([NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)])
    check(rest.current?.timer == "00:00", "the timer shows beside the notch, found \(rest.current?.timer ?? "nothing")")
    check(capture.isPolling && rest.polled(), "the notch knows that the clipboard check runs")

    /// The seconds shown, and those really gone.
    func seconds() -> (shown: Int, gone: Int) {
      let parts = (rest.current?.timer ?? "").split(separator: ":").compactMap { Int($0) }
      return (parts.count == 2 ? parts[0] * 60 + parts[1] : -1, Int(Date().timeIntervalSince(started)))
    }
    run(5.2)
    var now = seconds()
    check(now.shown >= 2 && now.shown <= now.gone && now.gone - now.shown <= 3, "the clipboard check moves the clock, found \(now)")

    let center = NSWorkspace.shared.notificationCenter
    center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    check(capture.isPaused && !capture.isPolling, "nothing checks the clipboard while the screens sleep")
    rest.refresh()
    let asleep = seconds().shown
    run(3.2)
    check(seconds().shown == asleep, "the clock rests while the screens sleep")
    center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    run(0.1)
    now = seconds()
    check(now.gone - now.shown <= 1 && now.shown > asleep, "the clock is right when the screens wake, found \(now)")

    rest.configure([])
    hub.update(activity: true) { $0.sessions = [] }
    capture.stop()
    guard failures.isEmpty else {
      FileHandle.standardError.write(Data(failures.map { "FAIL " + $0 + "\n" }.joined().utf8))
      exit(1)
    }
    print("PASS The launched app's resting timer moves on the clipboard check and rests with the screens")
  }
}
