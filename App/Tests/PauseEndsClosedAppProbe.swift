import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// Someone pauses for a time and Orbit is closed. They copy, the pause ends, and Orbit starts: that copy
/// can be from the pause, so it stays out. A copy that Orbit saw before the pause is still saved, unless
/// the store refused it until then: that one stays out for good.
/// The launched app and its menu. Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum PauseEndsClosedAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

  /// One app is always in front, so a copy that Orbit saw has an app.
  final class Front: NSRunningApplication, @unchecked Sendable {
    nonisolated(unsafe) static let one = Front()
    override var bundleIdentifier: String? { "org.example.editor" }
  }
  static func swapFrontmost() throws {
    guard let old = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.frontmostApplication))
    else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> NSRunningApplication? = { _ in Front.one }
    method_setImplementation(old, imp_implementationWithBlock(block))
  }

  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set(_ value: Bool) { lock.withLock { on = value } }
    func check() throws { try lock.withLock { if on { throw POSIXError(.ENOSPC) } } }
  }

  @MainActor final class Rig {
    static let keys = [CapturePauseController.pausedDefaultsKey, CapturePauseController.pauseUntilDefaultsKey,
                       CaptureService.lastHandledChangeCountKey, CaptureService.unsavedCopySourceKey, ignoreKey]
    let defaults = UserDefaults.standard, board = NSPasteboard.withUniqueName(), fault = Fault(), folder: URL
    let settings: AppSettings
    private(set) var drops: DropToNotchController!
    private var app: OrbitApp!, store: ClipStore!, capture: CaptureService!
    private var held: [(CaptureService, DispatchSemaphore)] = []

    /// Orbit has run before and dealt with one copy.
    init() async throws {
      let before = Set(defaults.dictionaryRepresentation().keys)
      for key in Self.keys where before.contains(key) { defaults.removeObject(forKey: key) }
      folder = try makeTemporaryStoreDirectory("pause-closed")
      settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-pause-closed-probe"))
      defaults.set(board.changeCount, forKey: CaptureService.lastHandledChangeCountKey)
      try await open()
      copy("older"); await look()
      guard titles == ["older"] else { throw Failure(what: "first copy \(titles)") }
    }
    /// A launch. What it finds is the store, the preferences and the clipboard.
    func open() async throws {
      var e = LaunchEnvironment()
      e.makeStatusItem = { nil }; e.makeSettings = { [settings] in settings }; e.ordinaryStore = folder
      e.openBenchStore = { nil }; e.isBenchLaunch = { false }
      e.openStore = { let made = try ClipStore(directory: $0, settings: $1); self.store = made; return made }
      e.makeCapture = { [board, fault] in
        let made = CaptureService(store: $0, captureCurrentOnStart: $1, defaults: .standard, pasteboard: board,
                                  beforeIngest: { try fault.check() })
        self.capture = made; return made
      }
      e.startCapture = { $0.start() }
      e.makeDrops = { store in let made = DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil }); self.drops = made; return made }
      e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
      e.runClearAlert = { _ in .alertSecondButtonReturn }
      e.explainUnavailable = { _ in false }
      app = OrbitApp(environment: e, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard store != nil, capture != nil else { throw Failure(what: "launch") }
      await look()
    }
    func copy(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    func press(_ title: String, in parent: String? = nil) throws {
      let menu = parent.flatMap { app.statusMenu.item(withTitle: $0)?.submenu } ?? app.statusMenu
      let index = menu.indexOfItem(withTitle: title)
      guard index >= 0 else { throw Failure(what: title) }
      menu.performActionForItem(at: index)
    }
    func pause(_ title: String) throws { try press(title, in: "Pause Capture") }
    /// Orbit ends without another look at the clipboard.
    func close() { capture.stop() }
    /// The process ends after it saw the copy and before it saved it.
    func hold() -> CaptureService {
      let old = capture!, hold = DispatchSemaphore(value: 0)
      old.workQueue.async { hold.wait() }
      held.append((old, hold))
      return old
    }
    /// Moves the end of the pause: time that went by, or a clock that was set.
    func pauseEnds(in seconds: TimeInterval) throws {
      guard defaults.object(forKey: CapturePauseController.pauseUntilDefaultsKey) != nil else { throw Failure(what: "no end") }
      defaults.set(Date().timeIntervalSince1970 + seconds, forKey: CapturePauseController.pauseUntilDefaultsKey)
    }
    /// A drop on the notch that Ignore Next Copy covers.
    func dropIgnored() throws { try store.update { $0.ignoreNextCopy = false }; drops.onPrivacyFiltered?() }
    var isPaused: Bool { store.settings.paused }
    var titles: [String] { ((try? store.page(.text, limit: 50).items) ?? []).map { String($0.title.dropFirst(10)) }.sorted() }
    func end() async {
      capture.stop(); board.clearContents() // so what an old queue still holds is dropped
      for (old, hold) in held { hold.signal(); await old.drain() }
      board.releaseGlobally()
      for key in Self.keys { defaults.removeObject(forKey: key) }
    }
  }

  /// Copied while Orbit was closed and paused.
  static func closed() async throws {
    for (option, ago, name) in [("15 Minutes", 600.0, "a pause of 15 minutes"), ("1 Hour", 30, "a pause that ended in the last minute"),
                                ("1 Hour", 86_400 * 400, "a clock set far ahead")] {
      let rig = try await Rig()
      try rig.pause(option); rig.close(); rig.copy("password"); try rig.pauseEnds(in: -ago); try await rig.open()
      check(!rig.isPaused && rig.titles == ["older"], "\(name), over at the start: the copy isn’t saved", "\(rig.titles)")
      rig.close(); try await rig.open()
      check(rig.titles == ["older"], "…nor at the start after that", "\(rig.titles)")
      rig.copy("next"); await rig.look()
      check(rig.titles == ["next", "older"], "…and the next copy is saved", "\(rig.titles)")
      rig.close(); rig.copy("later"); try await rig.open()
      check(rig.titles == ["later", "next", "older"], "…and so is one made while closed, with no pause", "\(rig.titles)")
      await rig.end()
    }

    // Seen by nobody: Orbit crashed before it looked.
    var rig = try await Rig()
    try rig.pause("15 Minutes"); rig.copy("password"); rig.close(); try rig.pauseEnds(in: -1); try await rig.open()
    check(rig.titles == ["older"], "copied just before Orbit closed: not saved", "\(rig.titles)")
    await rig.end()

    // A clock set back, or a time zone: the end is a moment, so only the clock counts.
    rig = try await Rig()
    try rig.pause("15 Minutes"); rig.close(); rig.copy("password"); try rig.pauseEnds(in: 7_200)
    let zone = NSTimeZone.default
    NSTimeZone.default = TimeZone(secondsFromGMT: 14 * 3_600)!
    try await rig.open()
    NSTimeZone.default = zone
    check(rig.isPaused && rig.titles == ["older"], "a clock set back, in another time zone: still paused, not saved", "\(rig.titles)")
    try rig.press("Resume Capture"); await rig.look()
    check(!rig.isPaused && rig.titles == ["older"], "…nor after Resume", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    try rig.pause("Until Resumed"); rig.close(); rig.copy("password"); try await rig.open()
    check(rig.isPaused && rig.titles == ["older"], "Pause without an end: still paused, not saved", "\(rig.titles)")
    try rig.press("Resume Capture"); await rig.look(); rig.close(); try await rig.open()
    check(rig.titles == ["older"], "…nor at a start after Resume", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    try rig.pause("15 Minutes"); try rig.press("Resume Capture"); rig.close(); rig.copy("new"); try await rig.open()
    check(rig.titles == ["new", "older"], "resumed before Orbit closed: a copy made while closed is saved", "\(rig.titles)")
    await rig.end()
  }

  /// Copied before the pause.
  static func before() async throws {
    var rig = try await Rig()
    rig.fault.set(true); rig.copy("wanted"); await rig.look()
    check(rig.titles == ["older"], "control: the full disk refuses the copy", "\(rig.titles)")
    rig.close(); rig.fault.set(false); try await rig.open()
    check(rig.titles == ["older", "wanted"], "the disk was full and Orbit closed without a pause: saved at the start", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    rig.fault.set(true); rig.copy("wanted"); await rig.look(); try rig.pause("15 Minutes"); rig.close()
    try rig.pauseEnds(in: -60); rig.fault.set(false); try await rig.open()
    check(rig.titles == ["older"], "refused by a full disk, then a pause: stays out for good, also after the start", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    var old = rig.hold()
    rig.copy("wanted"); try rig.pause("15 Minutes"); old.stop()
    try rig.pauseEnds(in: -60); try await rig.open()
    check(rig.titles == ["older", "wanted"], "copied just before the pause, then a crash: saved at the start", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    old = rig.hold()
    rig.copy("wanted"); old.captureNow(); try rig.pause("15 Minutes")
    rig.copy("password"); old.captureNow(); old.stop()
    try rig.pauseEnds(in: -60); try await rig.open()
    check(!rig.titles.contains("password"), "a copy waits, then Pause, a second copy and a crash: the second isn’t saved", "\(rig.titles)")
    await rig.end()
  }

  static let ignoreKey = "OrbitIgnoreNextCopy"

  static func ignoreNext() async throws {
    var rig = try await Rig()
    try rig.press("Ignore Next Copy"); rig.close(); rig.copy("password"); try await rig.open()
    check(rig.titles == ["older"], "Ignore Next Copy left on, then a copy while closed: not saved", "\(rig.titles)")
    rig.copy("next"); await rig.look()
    check(rig.titles == ["next", "older"], "…and the next copy is saved", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    try rig.press("Ignore Next Copy")
    check(rig.defaults.object(forKey: ignoreKey) as? Bool == true, "the preferences say that it is on, and no more")
    rig.copy("password"); await rig.look()
    check(rig.defaults.object(forKey: ignoreKey) == nil, "…and nothing once it is used")
    rig.close(); rig.copy("new"); try await rig.open()
    check(rig.titles == ["new", "older"], "Ignore Next Copy used before Orbit closed: a copy made while closed is saved", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    try rig.press("Ignore Next Copy"); try rig.press("Ignore Next Copy"); rig.close(); rig.copy("new"); try await rig.open()
    check(rig.titles == ["new", "older"], "…and switched off before Orbit closed: saved", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    try rig.press("Ignore Next Copy"); try rig.dropIgnored(); rig.close(); rig.copy("new"); try await rig.open()
    check(rig.titles == ["new", "older"], "…and used up by a drop: saved", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    try rig.press("Ignore Next Copy"); rig.close(); try await rig.open()
    rig.close(); rig.copy("new"); try await rig.open()
    check(rig.titles == ["new", "older"], "left on with nothing copied, then two starts: a later copy is saved", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    rig.fault.set(true); rig.copy("wanted"); await rig.look(); try rig.press("Ignore Next Copy"); rig.close()
    rig.fault.set(false); try await rig.open()
    check(rig.titles == ["older"], "refused by a full disk, then Ignore Next Copy: stays out for good, also after the start", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    let old = rig.hold()
    rig.copy("wanted"); old.captureNow(); try rig.press("Ignore Next Copy")
    rig.copy("password"); old.captureNow(); old.stop(); try await rig.open()
    check(!rig.titles.contains("password"), "a copy waits, then Ignore Next Copy, a second copy and a crash: the second isn’t saved", "\(rig.titles)")
    await rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try requireOrbitGuard()
      try swapFrontmost()
      try await closed()
      try await before()
      try await ignoreNext()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
