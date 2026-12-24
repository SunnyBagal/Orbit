import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// ⌘1–9 while a copy is still being saved: they wait for its row, as Return does. The launched app on a
/// disposable store and a private pasteboard; the paste itself is a stand-in.
@main @MainActor
enum UnsavedSlotAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  @MainActor final class Rig {
    let suite = "orbit-slot-" + UUID().uuidString, defaults: UserDefaults, board = NSPasteboard.withUniqueName()
    let app: OrbitApp, store: ClipStore, capture: CaptureService, bar: SearchBar, screen: NSScreen
    var pasted: [ItemID] { log.ids }
    final class Log { var ids: [ItemID] = []; var writes = false }
    let log = Log()

    init() async throws {
      defaults = UserDefaults(suiteName: suite)!
      let folder = try makeTemporaryStoreDirectory("slot"), defaults = defaults, board = board, log = log
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-slot-probe"))
      var madeStore: ClipStore?, madeCapture: CaptureService?
      var e = LaunchEnvironment()
      e.makeStatusItem = { nil }; e.makeSettings = { settings }; e.ordinaryStore = folder
      e.openBenchStore = { nil }; e.isBenchLaunch = { false }
      e.openStore = { let s = try ClipStore(directory: $0, settings: $1); madeStore = s; return s }
      e.makeCapture = { s, _ in let c = CaptureService(store: s, defaults: defaults, pasteboard: board); madeCapture = c; return c }
      e.startCapture = { $0.start() }
      e.makeDrops = { store in DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil }) }
      e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
      e.explainUnavailable = { _ in false }; e.runClearAlert = { _ in .alertSecondButtonReturn }
      app = OrbitApp(environment: e, performPaste: { id, _, store, done in
        log.ids.append(id)
        if log.writes { Paster.paste(id, mode: .copyOnly, store: store, pasteboard: board, completion: done) }
      })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let madeStore, let madeCapture, let main = NSScreen.main else { throw Failure(what: "launch") }
      store = madeStore; capture = madeCapture; screen = main
      guard let found = Mirror(reflecting: app).children.first(where: { $0.label == "searchBar" || $0.label == "$__lazy_storage_$_searchBar" })?.value as? SearchBar
      else { throw Failure(what: "bar") }
      bar = found
      for text in ["synthetic oldest", "synthetic older"] { copy(text); capture.captureNow(); await capture.drain() }
      open(); await UnsavedSlotAppProbe.pause(400) // once, as in everyday use
      press(kVK_Escape, "\u{1b}"); await UnsavedSlotAppProbe.pause(300)
    }
    func copy(_ text: String, _ marker: String? = nil) {
      board.clearContents(); board.setString(text, forType: .string)
      if let marker { board.setString("", forType: NSPasteboard.PasteboardType(marker)) }
    }
    func open() { app.open(.keyboard, in: NotchGeometry(screen: screen)) }
    func press(_ code: Int, _ characters: String, _ flags: NSEvent.ModifierFlags = []) {
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code)) else { return }
      _ = bar.handleKeyDown(event)
    }
    func slot(_ n: Int = 1) { press([kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3][n - 1], "\(n)", .command) }
    func hold() -> DispatchSemaphore {
      let hold = DispatchSemaphore(value: 0)
      capture.workQueue.async { hold.wait() }
      return hold
    }
    var titles: [String] { pasted.map { (try? store.summary($0).title) ?? "?" } }
    func settle(_ ms: Int = 250) async { await capture.drain(); await UnsavedSlotAppProbe.pause(ms) }
    func end() async {
      press(kVK_Escape, "\u{1b}"); await UnsavedSlotAppProbe.pause(50)
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
  }

  static func waits() async throws {
    for n in 1...3 {
      let rig = try await Rig(), hold = rig.hold()
      rig.copy("synthetic newest"); rig.open(); await pause(300)
      rig.slot(n); await pause(100)
      check(rig.pasted.isEmpty, "⌘\(n) waits while the copy is saved", "\(rig.titles)")
      hold.signal(); await rig.settle()
      let expected = ["synthetic newest", "synthetic older", "synthetic oldest"][n - 1]
      check(rig.titles == [expected], "⌘\(n) then pastes the row it stands for", "\(rig.titles)")
      await rig.end()
    }
    for ms in [0, 5, 20, 50, 100, 200] {
      let rig = try await Rig()
      rig.copy("synthetic newest"); rig.open()
      if ms > 0 { await pause(ms) }
      rig.slot(); await rig.settle()
      check(rig.titles == ["synthetic newest"], "⌘1 \(ms) ms after the shortcut pastes the new copy", "\(rig.titles)")
      await rig.end()
    }
    let rig = try await Rig()
    rig.copy("synthetic newest"); rig.capture.captureNow(); await rig.capture.drain() // saved while the panel is closed
    rig.open(); rig.slot(); await rig.settle()
    check(rig.titles == ["synthetic newest"], "⌘1 at once, with a copy saved before the panel opened", "\(rig.titles)")
    await rig.end()
  }

  static func atOnce() async throws {
    let rig = try await Rig()
    rig.open(); await pause(300)
    rig.slot()
    check(rig.titles == ["synthetic older"], "nothing on its way: ⌘1 pastes within the key press", "\(rig.titles)")
    await rig.end()
    let next = try await Rig()
    next.copy("synthetic newest"); next.open(); await next.settle(300)
    next.slot()
    check(next.titles == ["synthetic newest"], "the new row is shown: ⌘1 pastes within the key press", "\(next.titles)")
    await next.end()
  }

  static func stops() async throws {
    var rig = try await Rig(), hold = rig.hold()
    rig.copy("synthetic newest"); rig.open(); await pause(50)
    rig.slot(); rig.slot(); hold.signal(); await rig.settle()
    check(rig.titles == ["synthetic newest"], "⌘1 twice while waiting pastes once", "\(rig.titles)")
    await rig.end()

    rig = try await Rig(); hold = rig.hold()
    rig.copy("synthetic newest"); rig.open(); await pause(50)
    rig.slot(1); rig.slot(2); hold.signal(); await rig.settle()
    check(rig.titles == ["synthetic older"], "⌘1 then ⌘2 while waiting: the later press counts", "\(rig.titles)")
    await rig.end()

    rig = try await Rig(); hold = rig.hold()
    rig.copy("synthetic newest"); rig.open(); await pause(50)
    rig.slot(2); rig.press(kVK_Return, "\r"); hold.signal(); await rig.settle()
    check(rig.titles == ["synthetic newest"], "⌘2 then Return while waiting: only Return counts", "\(rig.titles)")
    await rig.end()

    rig = try await Rig(); hold = rig.hold()
    rig.copy("synthetic newest"); rig.open(); await pause(50)
    rig.slot(); rig.press(kVK_Escape, "\u{1b}"); hold.signal(); await rig.settle(400)
    check(rig.pasted.isEmpty, "Escape while waiting: nothing is pasted later", "\(rig.titles)")
    await rig.end()

    rig = try await Rig(); hold = rig.hold()
    rig.copy("synthetic newest"); rig.open(); await pause(50)
    rig.slot(); await pause(20)
    rig.copy("synthetic even newer"); rig.capture.captureNow()
    hold.signal(); await rig.settle()
    check(rig.titles == ["synthetic even newer"], "another copy while waiting: ⌘1 is the newest", "\(rig.titles)")
    await rig.end()

    rig = try await Rig(); hold = rig.hold()
    rig.copy("synthetic newest"); rig.open(); await pause(50)
    rig.slot(); await pause(2_400)
    hold.signal(); await rig.settle(400)
    check(rig.pasted.isEmpty, "a copy that takes longer than the limit: the press is dropped", "\(rig.titles)")
    rig.slot(); await rig.settle()
    check(rig.titles == ["synthetic newest"], "…and the next ⌘1 works", "\(rig.titles)")
    await rig.end()

    rig = try await Rig()
    rig.copy("synthetic secret", PasteboardTypes.concealed); rig.open(); await pause(100)
    rig.slot(); await rig.settle()
    check(rig.titles == ["synthetic older"], "a secret copy isn't saved and ⌘1 pastes the row that is shown", "\(rig.titles)")
    await rig.end()
  }

  /// Paste next, Copy next and a clip in the notch, before the poll saw the copy.
  static func otherPastes() async throws {
    for way in ["Paste next", "Copy next", "a clip in the notch"] {
      let rig = try await Rig(), hub = OrbitWorkspace.shared
      guard let older = try rig.store.page(.text, limit: 1).items.first?.id else { throw Failure(what: "older") }
      rig.log.writes = true
      if way.hasSuffix("next") { hub.update { $0.queue = [older.rawValue] } }
      rig.copy("synthetic fresh")
      switch way {
      case "Paste next": hub.pasteNext?()
      case "Copy next": hub.copyNext?()
      default: rig.app.workspaceNotch.paste?(older)
      }
      await pause(100); await rig.settle()
      let saved = try rig.store.page(.text, limit: 9).items.contains { $0.title == "synthetic fresh" }
      check(rig.pasted == [older] && saved, "\(way) right after a copy: the copy is in the history")
      hub.update { $0.queue = [] }
      await rig.end()
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      LibraryWindow.benchOffscreen = true
      try await waits()
      try await atOnce()
      try await stops()
      try await otherPastes()
    } catch { print("STOPPED \(error)"); exit(2) }
    print("Unsaved slot: \(good) ok, \(bad) BAD")
    if bad > 0 { exit(1) }
  }
}
