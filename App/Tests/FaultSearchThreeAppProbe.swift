import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import SQLite3

@_silgen_name("orbit_guard_complete") private func orbitProbeFinished()

/// The third fault search: a store that refuses a write for a moment, a quit while typing, a crash, and
/// strange names. Each case has a control. Prints BAD where the app is wrong, "info" where it only looks.
/// Synthetic text, private pasteboards, own stores and defaults. Nothing is shown.
@main @MainActor
enum FaultSearchThreeAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

  /// Another connection that holds the store's write lock.
  @MainActor final class Lock {
    private var db: OpaquePointer?
    init(_ folder: URL) throws {
      guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
      sqlite3_busy_timeout(db, 5_000)
      guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw Failure(what: "lock") }
    }
    func release() { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); sqlite3_close(db); db = nil }
  }

  @MainActor final class Rig {
    let suite = "orbit-fault3-" + UUID().uuidString, defaults: UserDefaults, folder: URL
    let board = NSPasteboard.withUniqueName(), store: ClipStore
    private(set) var capture: CaptureService
    private(set) var failures: [StorageFailure] = []
    init() throws {
      defaults = UserDefaults(suiteName: suite)!
      folder = try makeTemporaryStoreDirectory("fault3")
      store = try ClipStore(directory: folder)
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      begin()
    }
    private func begin() { capture.onSaveFailed = { [weak self] in self?.failures.append($0) }; capture.start() }
    /// A second launch: a new capture on the same preferences, clipboard and history.
    func restart() async {
      capture.stop()
      capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
      begin()
      await polls()
    }
    func copy(_ text: String) { board.clearContents(); board.setString("synthetic " + text, forType: .string) }
    func look() async { capture.captureNow(); await capture.drain(); await FaultSearchThreeAppProbe.pause(20); await capture.drain() }
    /// 0.5 s apart, or 2 s and a fifth when nobody is at the Mac.
    func polls() async { await FaultSearchThreeAppProbe.pause(3_000); await capture.drain() }
    /// The test's own text is looked for, so Orbit's own write can't pass for it.
    func has(_ text: String) -> Bool { ((try? store.page(.text, limit: 50).items) ?? []).contains { $0.title == "synthetic " + text } }
    var clips: Int { ((try? store.page(.text, limit: 50).items) ?? []).count }
    func end() { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
  }

  // MARK: S. A copy marked as secret after it was read, while the store refuses the delete

  static func lateSecret(refused: Bool) async throws {
    let rig = try Rig(); defer { rig.end() }
    await rig.look()
    rig.copy("password"); await rig.look(); await pause(150)
    check(rig.clips == 1, "control: a copy without a mark is saved")
    let lock = refused ? try Lock(rig.folder) : nil
    rig.board.setString("", forType: NSPasteboard.PasteboardType(PasteboardTypes.concealed))
    await rig.look()
    lock?.release()
    guard refused else { return check(rig.clips == 0, "control: marked as secret late: taken back", "\(rig.clips) clips") }
    print("info told: \(rig.failures.map(\.rawValue)); right after: \(rig.clips) clips")
    await rig.look(); await rig.polls()
    check(rig.clips == 0, "marked as secret late, the store locked at that moment: gone after the next looks", "\(rig.clips) clips")
    await rig.restart()
    check(rig.clips == 0, "the same: gone after the next start", "\(rig.clips) clips")
    rig.copy("next"); await rig.look()
    check(rig.clips == 1, "the same: gone after the next copy", "\(rig.clips) clips, 1 expected")
  }

  // MARK: L. A copy made while the store is locked for a moment

  enum After { case nothing, restart, sameAgain, orbitWrites }

  static func shortLock(_ after: After, locked: Bool = true) async throws {
    let rig = try Rig(); defer { rig.end() }
    await rig.look()
    let lock = locked ? try Lock(rig.folder) : nil
    rig.copy("wanted"); let count = rig.board.changeCount
    await rig.look()
    lock?.release()
    if !locked { return check(rig.has("wanted") && rig.failures.isEmpty, "control: no lock: the copy is saved") }
    check(rig.clips == 0 && rig.failures.count == 1, "control: the locked store refuses the copy and Orbit says so once", "\(rig.failures.map(\.rawValue))")
    switch after {
    case .nothing:
      await rig.look(); await rig.polls()
      check(rig.clips == 1, "locked for a moment, the copy still on the clipboard: saved by a later look", "\(rig.clips) clips, clipboard unchanged \(rig.board.changeCount == count)")
    case .restart:
      await rig.restart()
      print("info the same, then a new start of Orbit: \(rig.clips) clips")
    case .sameAgain:
      rig.capture.submit(PolledCapture(changeCount: count, context: CaptureContext(frontmostAppBundleID: "org.example.editor", now: Date())))
      await rig.capture.drain()
      let app = try rig.store.page(.text, limit: 5).items.first?.sourceApp
      print("info the same change handed in again: \(rig.clips) clips, app kept \(app == "org.example.editor")")
      await rig.look(); await rig.polls()
      print("info …and later polls add nothing: \(rig.clips) clips, copies \(try rig.store.page(.text, limit: 5).items.map(\.numberOfCopies))")
    case .orbitWrites:
      var wrote = false
      for _ in 1...2 where !wrote {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
          ClipboardDoor.look(rig.board) { pass in
            if let pass { wrote = ClipboardDoor.write(pass) { $0.setString("synthetic queue", forType: .string) } != nil }
            done.resume()
          }
        }
      }
      await rig.look()
      await rig.restart()
      let onBoard = rig.board.string(forType: .string) == "synthetic wanted"
      check(rig.has("wanted") || onBoard, "locked for a moment: Orbit's own next write doesn't destroy the unsaved copy",
            "wrote \(wrote), in the history \(rig.has("wanted")), still on the clipboard \(onBoard)")
    }
  }

  // MARK: W. A watch and a crash

  static func watch(quits: Bool) async throws {
    let suite = "orbit-fault3-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = OrbitWorkspace(adapters: { _ in [] }, usage: nil)
    first.connect(defaults: defaults)
    let now = Date()
    first.update(activity: true) { $0.sessions = [WatchSession(app: "Editor", bundle: "example.editor", agent: nil, started: now, resumed: now)] }
    await pause(300)
    if quits { first.stopAll() } // as applicationWillTerminate does
    await pause(4_000) // Orbit isn't running
    let second = OrbitWorkspace(adapters: { _ in [] }, usage: nil)
    second.connect(defaults: defaults)
    guard let session = second.data.sessions.first else { throw Failure(what: "no session") }
    check(session.finished != nil && session.accumulated < 2,
          "\(quits ? "control: a quit" : "a crash"), then 4 s without Orbit: the watch doesn't count them", String(format: "%.1f s, %@", session.accumulated, session.state.rawValue))
  }

  // MARK: N. Saving files with long and strange names

  static func names() throws {
    let root = try makeTemporaryStoreDirectory("fault3-names"), files = FileManager.default
    let store = try ClipStore(directory: root.appendingPathComponent("store"))
    let list = [("control: a short name", "short.txt"), ("a name of 255 letters", String(repeating: "a", count: 251) + ".txt"),
                ("a name of 252 letters", String(repeating: "b", count: 248) + ".txt"), ("emoji", "👩‍👩‍👧 report.txt"), ("right to left", "דוח.txt"),
                ("a direction mark in the ending", "x.\u{202E}txt"), ("a new line", "two\nlines.txt"), ("a leading dot", ".hidden.txt"),
                ("a trailing dot", "end."), ("a blank in the ending", "v1. final draft"), ("a number with a dot", "Meeting 12.5 notes")]
    for (n, (what, name)) in list.enumerated() {
      let from = root.appendingPathComponent("from\(n)"), out = root.appendingPathComponent("out\(n)"), url = from.appendingPathComponent(name)
      try files.createDirectory(at: from, withIntermediateDirectories: true)
      do { try Data("synthetic".utf8).write(to: url) } catch { print("info \(what): macOS refuses the name"); continue }
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n + 1, [(PasteboardTypes.fileURL, .bytes(url.dataRepresentation))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: Date())) else { throw Failure(what: "file clip") }
      func save() -> String { do { return try ClipBundle.save([id], from: store, images: out, texts: out).lastPathComponent } catch { return "error \((error as NSError).domain) \((error as NSError).code)" } }
      let first = save(), second = save()
      let there = ((try? files.contentsOfDirectory(atPath: ClipboardExporter.ownedSecureDirectory(for: out).path)) ?? []).filter { !$0.hasSuffix(".orbit-partial") && $0 != ".metadata_never_index" }.count
      check(!first.hasPrefix("error") && first == name, "\(what): saved under its own name", first == name ? "" : "saved as \(first.debugDescription)")
      check(!second.hasPrefix("error") && second != first, "\(what): saved a second time beside it", "\(second.hasPrefix("error") ? second : "saved"), \(there) files")
    }
  }

  // MARK: M. Saving to a disk that is gone

  static func goneDisk() throws {
    let root = try makeTemporaryStoreDirectory("fault3-gone"), store = try ClipStore(directory: root.appendingPathComponent("store"))
    guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic"))]),
      context: CaptureContext(frontmostAppBundleID: nil, now: Date())) else { throw Failure(what: "clip") }
    let here = root.appendingPathComponent("out"), gone = URL(fileURLWithPath: "/Volumes/orbit-fault3-gone")
    check((try? ClipBundle.save([id], from: store, images: here, texts: here)) != nil, "control: a text is saved to a folder that is there")
    var said = "saved"
    do { _ = try ClipBundle.save([id], from: store, images: gone, texts: gone) } catch { said = "\((error as NSError).domain) \((error as NSError).code)" }
    check(said != "saved" && ClipBundle.present([id], in: store).count == 1, "control: a disk that is gone: an error, and the clip is still there", said)
  }

  // MARK: T. A text that starts with many blanks

  static func blankTitle() throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("fault3-blank"))
    for (n, blanks) in [10, 1_100].enumerated() {
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: n + 1, [(PasteboardTypes.plainText, .text(String(repeating: " ", count: blanks) + "synthetic"))]),
        context: CaptureContext(frontmostAppBundleID: nil, now: Date())), let clip = try store.summary(id) as ItemSummary? else { throw Failure(what: "clip") }
      let row = PanelPresentationHelpers.singleLineRowTitle(clip.title).trimmingCharacters(in: .whitespacesAndNewlines)
      check(!row.isEmpty, "\(blanks == 10 ? "control: " : "")a text after \(blanks) blanks: its row says something", "\(row.count) letters")
    }
  }

  // MARK: F, R. A floating card

  static var lessMotion = false
  static func floating() async throws {
    guard let getter = class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion)) else { throw Failure(what: "swizzle") }
    let block: @convention(block) (AnyObject) -> Bool = { _ in MainActor.assumeIsolated { lessMotion } }
    let old = method_setImplementation(getter, imp_implementationWithBlock(block))
    defer { method_setImplementation(getter, old) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("fault3-float")), hub = OrbitWorkspace.shared, shelf = hub.data.shelves[0]
    for less in [false, true] {
      lessMotion = less
      let cards = FloatingShelf()
      cards.show(shelf, store: store, near: .zero)
      let moves = (cards.probeCards[shelf.id]?.contentView?.subviews ?? []).contains { $0.layer?.animation(forKey: "notch-enter-transform") != nil }
      check(moves != less, less ? "Reduce Motion: a floating card appears without moving or zooming" : "control: a floating card moves in", "moves \(moves)")
      if !less, let card = cards.probeCards[shelf.id], let main = NSScreen.main {
        func isOn() -> Bool { NSScreen.screens.contains { $0.frame.intersects(card.frame) } }
        let new = isOn()
        card.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        let off = !isOn()
        cards.show(shelf, store: store, near: NSPoint(x: main.frame.midX, y: main.frame.midY))
        print("info a card off every screen, asked for again: new card on a screen \(new), moved off \(off), back on a screen \(isOn())")
      }
      cards.close(shelf.id)
    }
  }

  // MARK: D, Q. Numbers in Settings

  static func typed(_ text: String, in label: String, of window: NSWindow) throws {
    guard let field = window.contentView.map(views)?.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == label && $0.isEditable }),
          window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { throw Failure(what: "no field") }
    editor.selectAll(nil)
    editor.insertText(text, replacementRange: editor.selectedRange())
  }

  static func historyPage(_ settings: AppSettings) throws -> (SettingsWindow, NSWindow) {
    OrbitSettingsViewController.lastSelectedTab = .history
    let owner = SettingsWindow()
    owner.prepareWindow(settings: settings)
    guard let window = owner.window else { throw Failure(what: "no Settings window") }
    window.layoutIfNeeded()
    return (owner, window)
  }

  static func grouped() throws {
    let suite = "orbit-fault3-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    for (text, wanted) in [("4000", 4_000), ("5,000", 5_000), ("٦٠٠٠", 6_000)] {
      let (owner, window) = try historyPage(settings)
      try typed(text, in: "Clips to keep, without pinned (100 to 100,000)", of: window)
      window.makeFirstResponder(nil)
      check(settings.values.historyLimit == wanted, "\(wanted == 4_000 ? "control: " : "")typed as \(text): taken", "\(settings.values.historyLimit)")
      window.close()
      withExtendedLifetime(owner) {}
    }
  }

  @MainActor final class AtQuit: NSObject {
    private let work: () -> Void
    init(_ work: @escaping () -> Void) { self.work = work }
    @objc func run() { work() }
  }

  /// The real app's delegate and the real `terminate`, so this is the last case: it ends the process.
  static func quitWhileTyping() async throws {
    let suite = "orbit-fault3-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!, board = NSPasteboard.withUniqueName()
    let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }; environment.makeSettings = { settings }
    environment.ordinaryStore = try makeTemporaryStoreDirectory("fault3-quit"); environment.openBenchStore = { nil }
    environment.isBenchLaunch = { true }
    environment.makeCapture = { store, _ in CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board) }
    environment.makeDrops = { store in
      DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                            isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    }
    environment.startDrops = { _ in }; environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}; environment.dismissAccessibilityWelcome = {}
    environment.explainUnavailable = { _ in false }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    NSApp.delegate = app
    await pause(300)
    let (owner, window) = try historyPage(settings)
    let budget = settings.values.diskBudgetMB
    try typed("777", in: "Space on disk in MB (100 or more)", of: window)
    window.makeFirstResponder(nil)
    await pause(100)
    guard let again = owner.window else { throw Failure(what: "window") }
    let left = AppSettings(defaults: defaults).values.diskBudgetMB
    check(budget != 777 && left == 777, "control: a number typed and the field left: kept", "\(left)")
    try typed("2500", in: "Space on disk in MB (100 or more)", of: again)
    // A lower limit is dropped at Quit on purpose: it may be half typed, and the next start would delete by it.
    let (second, other) = try historyPage(settings)
    try typed("250", in: "Clips to keep, without pinned (100 to 100,000)", of: other)
    // Registered after the delegate, so it runs after the delegate's own applicationWillTerminate.
    let last = AtQuit {
      let kept = AppSettings(defaults: defaults).values
      check(kept.diskBudgetMB == 2_500, "a higher limit typed, then Quit: kept", "\(kept.diskBudgetMB)")
      check(kept.historyLimit == 1_000, "a lower limit typed, then Quit: the saved one stays", "\(kept.historyLimit)")
      defaults.removePersistentDomain(forName: suite); board.releaseGlobally()
      withExtendedLifetime((owner, second, app)) {}
      print("\(good) of \(good + bad) ok")
      fflush(stdout)
      if bad > 0 { exit(1) }
      orbitProbeFinished()
    }
    NotificationCenter.default.addObserver(last, selector: #selector(AtQuit.run), name: NSApplication.willTerminateNotification, object: nil)
    NSApp.terminate(nil)
    await pause(4_000)
    withExtendedLifetime(last) {}
    throw Failure(what: "still running after Quit")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("S", { try await lateSecret(refused: false); try await lateSecret(refused: true) }),
      ("L", { try await shortLock(.nothing, locked: false); for after in [After.nothing, .restart, .sameAgain, .orbitWrites] { try await shortLock(after) } }),
      ("W", { try await watch(quits: true); try await watch(quits: false) }),
      ("N", { try names() }),
      ("M", { try goneDisk() }),
      ("T", { try blankTitle() }),
      ("F R", { try await floating() }),
      ("D", { try grouped() }),
      ("Q", { try await quitWhileTyping() }),
    ]
    var finished = false
    Task { @MainActor in
      for (name, run) in cases {
        print("== \(name)")
        do { try await run() } catch { check(false, "case \(name) stopped", "\(error)") }
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    // Only if Quit didn't end the process.
    print("\(good) of \(good + bad) ok")
    exit(1)
  }
}
