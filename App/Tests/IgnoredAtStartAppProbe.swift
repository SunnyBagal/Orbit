import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// Someone copies while Orbit isn't running, then another app comes to the front and Orbit starts. Nobody
/// can know where that copy was made: it stays out if the user ignores an app of their own choice, and is
/// saved without an app if not. A copy that Orbit saw before it ended keeps its app.
/// Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum IgnoredAtStartAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  nonisolated static let secret = "org.example.secrets", editor = "org.example.editor", browser = "org.example.browser"
  typealias Edit = @Sendable (inout Settings) -> Void
  static let ignoring: Edit = { $0.ignoredApps.append(secret) }

  final class Front: NSRunningApplication, @unchecked Sendable {
    nonisolated(unsafe) static var bundle: String? = editor
    nonisolated(unsafe) static let one = Front()
    override var bundleIdentifier: String? { Self.bundle }
  }
  static func swapFrontmost() throws {
    guard let old = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.frontmostApplication))
    else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> NSRunningApplication? = { _ in Front.one }
    method_setImplementation(old, imp_implementationWithBlock(block))
  }
  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false, room = 0
    /// `room`: how many copies still fit.
    func set(_ value: Bool, room: Int = 0) { lock.withLock { on = value; self.room = room } }
    func check() throws {
      try lock.withLock {
        guard on else { return }
        if room == 0 { throw POSIXError(.ENOSPC) }
        room -= 1
      }
    }
  }

  @MainActor final class Rig {
    let suite = "orbit-start-" + UUID().uuidString, defaults: UserDefaults, folder: URL
    let board = NSPasteboard.withUniqueName(), fault = Fault()
    private(set) var store: ClipStore, capture: CaptureService
    private let edit: Edit
    private var held: [(CaptureService, DispatchSemaphore)] = []
    /// Orbit has run before and dealt with one copy.
    init(_ edit: @escaping Edit = IgnoredAtStartAppProbe.ignoring) async throws {
      Front.bundle = editor
      self.edit = edit
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("start")
      store = try ClipStore(directory: folder)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      capture.start()
      copy("older"); await look()
      try store.update(settings: edit)
    }
    func copy(_ text: String, in app: String? = nil, marked marker: String? = nil, _ value: String = "") {
      if let app { Front.bundle = app }
      board.clearContents(); board.setString("synthetic " + text, forType: .string)
      if let marker { board.setString(value, forType: NSPasteboard.PasteboardType(marker)) }
    }
    func look() async {
      capture.captureNow(); await capture.drain()
      try? await Task.sleep(for: .milliseconds(20)); await capture.drain()
    }
    /// Orbit ends without another look at the clipboard.
    func close() { capture.stop() }
    /// What a new process finds: the store, the preferences and the clipboard.
    func open(in app: String = editor, _ edit: Edit? = nil) async throws {
      Front.bundle = app
      store = try ClipStore(directory: folder)
      try store.update(settings: edit ?? self.edit)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board,
                               beforeIngest: { [fault] in try fault.check() })
      capture.start()
      await look()
    }
    /// The process ends after it saw the copy and before it saved it.
    func crash() {
      let old = capture, hold = DispatchSemaphore(value: 0)
      old.workQueue.async { hold.wait() }
      old.captureNow(); old.stop()
      held.append((old, hold))
    }
    var clips: [ItemSummary] { (try? store.page(.text, limit: 50).items) ?? [] }
    var seen: String { clips.map { "\($0.title.dropFirst(10)) from \($0.sourceApp ?? "nobody")" }.sorted().joined(separator: ", ") }
    func has(_ text: String, from app: String?) -> Bool { clips.contains { $0.title == "synthetic " + text && $0.sourceApp == app } }
    var isOnlyOlder: Bool { clips.map(\.title) == ["synthetic older"] }
    /// Everything Orbit wrote in its preferences.
    var preferences: [String: Any] { defaults.persistentDomain(forName: suite) ?? [:] }
    func end() async {
      capture.stop()
      board.clearContents() // so what an old queue still holds is dropped
      for (old, hold) in held { hold.signal(); await old.drain() }
      board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
  }

  static func unknown() async throws {
    var rig = try await Rig()
    rig.close(); rig.copy("password", in: secret); try await rig.open()
    check(rig.isOnlyOlder, "copied in an ignored app while closed, another app in front at the start: not saved", rig.seen)
    rig.close(); try await rig.open { _ in }
    check(rig.isOnlyOlder, "…nor at the start after that, with the app no longer ignored", rig.seen)
    rig.copy("next"); await rig.look()
    check(rig.has("next", from: editor), "…and the next copy is saved", rig.seen)
    await rig.end()

    rig = try await Rig()
    rig.copy("seen", in: browser); rig.crash()
    rig.copy("password", in: secret); try await rig.open()
    check(rig.isOnlyOlder, "a crash, then a copy in an ignored app: not saved", rig.seen)
    await rig.end()

    rig = try await Rig { $0.ignoreAllAppsExceptListed = true; $0.ignoredApps = [editor] }
    rig.close(); rig.copy("password", in: secret); try await rig.open()
    check(rig.isOnlyOlder, "only listed apps are saved, and one of them is in front at the start: not saved", rig.seen)
    await rig.end()

    // Nobody ignored by choice: Orbit's own two entries don't count.
    rig = try await Rig { _ in }
    rig.close(); rig.copy("new", in: browser); try await rig.open()
    check(rig.has("new", from: nil), "no app ignored: saved, without an app", rig.seen)
    await rig.end()
    rig = try await Rig { $0.ignoredApps = [] }
    rig.close(); rig.copy("new", in: browser); try await rig.open()
    check(rig.has("new", from: nil), "an empty list: saved, without an app", rig.seen)
    rig.close(); try await rig.open()
    check(rig.clips.count == 2, "…once", rig.seen)
    await rig.end()
    rig = try await Rig { $0.ignoredApps = ["com.apple.Passwords"] }
    rig.close(); rig.copy("new", in: browser); try await rig.open()
    check(rig.has("new", from: nil), "one of Orbit’s own entries taken out: saved, without an app", rig.seen)
    await rig.end()

    // A copy can name its app itself.
    rig = try await Rig()
    rig.close(); rig.copy("named", in: browser, marked: PasteboardTypes.source, browser); try await rig.open()
    check(rig.has("named", from: browser), "a copy that names its app: saved from that app", rig.seen)
    rig.close(); rig.copy("password", in: secret, marked: PasteboardTypes.source, secret); try await rig.open()
    check(!rig.clips.contains { $0.title.hasSuffix("password") }, "a copy that names an ignored app: not saved", rig.seen)
    await rig.end()

    rig = try await Rig { _ in }
    rig.close(); rig.copy("password", in: browser, marked: PasteboardTypes.concealed); try await rig.open()
    check(rig.isOnlyOlder, "no app ignored, a secret copy: not saved", rig.seen)
    await rig.end()
    rig = try await Rig { $0.regexRules = ["number [0-9]+"] }
    rig.close(); rig.copy("number 42", in: browser); try await rig.open()
    check(rig.isOnlyOlder, "no app ignored, a text rule: not saved", rig.seen)
    await rig.end()
  }

  static func known() async throws {
    var rig = try await Rig()
    rig.copy("seen", in: browser); rig.crash(); try await rig.open()
    check(rig.has("seen", from: browser), "seen before a crash: saved from the app it was made in", rig.seen)
    await rig.end()

    rig = try await Rig()
    rig.fault.set(true); rig.copy("seen", in: browser); await rig.look(); rig.close(); try await rig.open()
    check(rig.isOnlyOlder, "control: a full disk, also at the next start: not saved", rig.seen)
    rig.fault.set(false); rig.close(); try await rig.open()
    check(rig.has("seen", from: browser), "…with room again: saved from the app it was made in", rig.seen)
    await rig.end()

    // Two copies wait. The older one is saved, and the newer one is still the one to remember.
    rig = try await Rig()
    let hold = DispatchSemaphore(value: 0)
    rig.capture.workQueue.async { hold.wait() }
    rig.copy("first", in: editor); rig.capture.captureNow()
    try? await Task.sleep(for: .milliseconds(100)) // it is read
    rig.fault.set(true, room: 1)
    rig.copy("second", in: browser); rig.capture.captureNow()
    hold.signal(); await rig.look()
    check(rig.clips.count == 2 && !rig.has("second", from: browser), "control: the first of two copies fits on the disk", rig.seen)
    rig.fault.set(false); rig.close(); try await rig.open()
    check(rig.has("second", from: browser), "…and the second is saved at the next start, from its app", rig.seen)
    await rig.end()

    rig = try await Rig { _ in }
    rig.copy("password", in: secret); rig.crash(); try await rig.open(ignoring)
    check(rig.isOnlyOlder, "seen before a crash, and its app ignored since: not saved", rig.seen)
    await rig.end()

    rig = try await Rig()
    rig.copy("password", in: secret); rig.crash(); try await rig.open()
    check(rig.isOnlyOlder, "seen in an ignored app before a crash: not saved", rig.seen)
    await rig.end()

    // After a new login the clipboard counts from the start again, so the same number can be another copy.
    rig = try await Rig()
    rig.copy("password", in: browser); rig.crash()
    if var note = rig.defaults.dictionary(forKey: key) { note["session"] = "another"; rig.defaults.set(note, forKey: key) }
    try await rig.open()
    check(rig.isOnlyOlder, "the same number in another login: not taken for the copy Orbit saw", rig.seen)
    await rig.end()
  }
  static let key = "OrbitUnsavedCopySource"

  static func pauseAndSleep() async throws {
    var rig = try await Rig { $0.paused = true }
    rig.close(); rig.copy("password", in: secret); try await rig.open()
    check(rig.isOnlyOlder, "Pause left on: not saved at the start", rig.seen)
    try rig.store.update { $0.paused = false }; await rig.look()
    check(rig.isOnlyOlder, "…nor when it is switched off", rig.seen)
    rig.close(); try await rig.open(ignoring)
    check(rig.isOnlyOlder, "…nor at the next start", rig.seen)
    await rig.end()

    rig = try await Rig()
    let center = NSWorkspace.shared.notificationCenter
    center.post(name: NSWorkspace.didActivateApplicationNotification, object: NSWorkspace.shared,
                userInfo: [NSWorkspace.applicationUserInfoKey: Front.one])
    Front.bundle = secret
    center.post(name: NSWorkspace.didActivateApplicationNotification, object: NSWorkspace.shared,
                userInfo: [NSWorkspace.applicationUserInfoKey: Front.one])
    rig.copy("password")
    center.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
    Front.bundle = editor
    center.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
    await rig.look()
    check(rig.isOnlyOlder, "copied in an ignored app just before sleep, another in front at the wake: not saved", rig.seen)
    rig.close(); try await rig.open()
    check(rig.isOnlyOlder, "…nor at the next start", rig.seen)
    await rig.end()
  }

  /// The launched app. Its history can't be opened at first; then the user presses Try Again.
  static func historyBack() async throws {
    for ignores in [true, false] {
      let suite = "orbit-start-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
      let board = NSPasteboard.withUniqueName(), folder = try makeTemporaryStoreDirectory("start-app")
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-start-probe"))
      if ignores { settings.addIgnoredApps([secret]) }
      defaults.set(board.changeCount, forKey: CaptureService.lastHandledChangeCountKey)
      var store: ClipStore?, capture: CaptureService?, tries = 0
      var e = LaunchEnvironment()
      e.makeStatusItem = { nil }; e.makeSettings = { settings }; e.ordinaryStore = folder
      e.openBenchStore = { nil }; e.isBenchLaunch = { false }
      e.openStore = {
        tries += 1
        if tries == 1 { throw POSIXError(.EIO) }
        let made = try ClipStore(directory: $0, settings: $1); store = made; return made
      }
      e.makeCapture = { let made = CaptureService(store: $0, captureCurrentOnStart: $1, defaults: defaults, pasteboard: board); capture = made; return made }
      e.startCapture = { $0.start() }
      e.makeDrops = { store in DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil }) }
      e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
      e.runClearAlert = { _ in .alertSecondButtonReturn }
      e.explainUnavailable = { _ in false }
      let app = OrbitApp(environment: e, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      let item = app.statusMenu.indexOfItem(withTitle: "Try Again")
      guard store == nil, item >= 0 else { throw Failure(what: "history off") }
      Front.bundle = secret
      board.clearContents(); board.setString("synthetic password", forType: .string)
      Front.bundle = editor
      app.statusMenu.performActionForItem(at: item)
      guard let store, let capture else { throw Failure(what: "history back on") }
      await capture.drain()
      let clips = try store.page(.text, limit: 9).items
      if ignores {
        check(clips.isEmpty, "copied in an ignored app while the history was off, then Try Again: not saved", "\(clips.count) saved")
      } else {
        check(clips.count == 1 && clips[0].sourceApp == nil, "…with no app ignored: saved, without an app", "\(clips.map { $0.sourceApp ?? "nobody" })")
      }
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
  }

  /// The preferences hold a number and an app for a copy that waits, and never what was copied.
  static func preferences() async throws {
    let rig = try await Rig()
    check(rig.preferences[key] == nil, "nothing waits: no app in the preferences")
    rig.copy("private words", in: browser); rig.crash()
    let note = rig.preferences[key] as? [String: Any]
    check(note?["app"] as? String == browser && note.map { Set($0.keys) } == ["app", "count", "session"], "a copy waits: its app, its number and the login")
    check(!"\(rig.preferences)".contains("private words"), "…and not its text")
    try await rig.open()
    check(rig.preferences[key] == nil, "…and nothing once it is saved")
    rig.copy("own", in: browser); rig.capture.wrote(rig.board.changeCount); await rig.look()
    check(rig.preferences[key] == nil, "…nor after a write of Orbit’s own")
    rig.copy("password", in: secret); rig.crash()
    check(!"\(rig.preferences)".contains(secret), "a copy in an ignored app leaves no trace of the app")
    await rig.end()
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try requireOrbitGuard()
      try swapFrontmost()
      try await unknown()
      try await known()
      try await pauseAndSleep()
      try await historyBack()
      try await preferences()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
