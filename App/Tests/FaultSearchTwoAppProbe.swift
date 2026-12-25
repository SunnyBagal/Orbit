import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// The second fault search: cases where Orbit may paste, lose or misplace a clip. Each has a control.
/// Prints BAD where the app is wrong. Synthetic text, private pasteboards, own stores and defaults.
@main @MainActor
enum FaultSearchTwoAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
  static let hub = OrbitWorkspace.shared

  static func add(_ store: ClipStore, _ text: String, _ n: Int) throws -> ItemID {
    switch try store.ingest(RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic " + text))]),
                            context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(n)))) {
    case .stored(let id), .merged(let id): return id
    default: throw Failure(what: "seed")
    }
  }

  // MARK: B. The ⌘V queue and a copy that is completed in place

  enum Order: String { case before = "completed before the mode goes on", poll = "completed by a poll while the mode is on", press = "completed by the look at ⌘V" }

  /// A copy is read half written and queued, then its app writes the rest. ⌘V must paste all of it.
  static func staleQueue(_ order: Order, htmlFirst: Bool) async throws {
    let suite = "orbit-fault2-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("fault2"))
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    var environment = PasteQueueMode.Environment()
    environment.pasteboard = board
    environment.isTrusted = { true }
    environment.pasteKey = { 9 }
    environment.ownsKeyboard = { false }
    environment.startTap = { _ in true }
    let mode = PasteQueueMode(hub: hub, store: store, environment: environment)
    // As `OrbitApp.configurePasteMode` connects them.
    mode.captureNow = { [weak capture] in capture?.captureNow() }
    mode.isCapturing = { [weak capture] in capture?.isSaving == true }
    var notes: [String] = []
    mode.tell = { notes.append($0.title) }
    hub.pasteMode = mode
    defer {
      mode.turnOff(); hub.pasteMode = nil; hub.update { $0.queue = [] }
      capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
    }
    func look() async { capture.captureNow(); await capture.drain(); await pause(20); await capture.drain() }
    let html = Data("<b>synthetic</b>".utf8), late = htmlFirst ? NSPasteboard.PasteboardType.string : .html
    func complete() { if htmlFirst { board.setString("synthetic", forType: .string) } else { board.setData(html, forType: .html) } }

    board.clearContents()
    if htmlFirst { board.setData(html, forType: .html) } else { board.setString("synthetic", forType: .string) }
    await look()
    guard let half = try store.page(.text, limit: 5).items.first?.id else { throw Failure(what: "no half") }
    if order == .before { complete(); await look() }
    hub.update { $0.queue = [half.rawValue, "next"] }
    mode.turnOn()
    await pause(80) // read now, so ⌘V only has to write it
    if order != .before { complete() }
    if order == .poll { await look() }
    let count = board.changeCount
    let answer = await mode.pressed(claim: { true })
    let clip = try store.page(.text, limit: 5).items.first
    let name = "\(htmlFirst ? "formatting first, then text" : "text first, then formatting"), \(order.rawValue)"
    let whole = clip?.id == half && clip?.representationTypes.contains(late.rawValue) == true
    check(answer == .paste && board.changeCount != count && whole, "control: \(name): ⌘V pastes, and the clip in the history is whole, same ID", "notes \(notes.count)")
    check(board.data(forType: late) != nil, "\(order == .before ? "control: " : "")\(name): ⌘V pastes what came later too",
          "types pasted: \(late == .string ? "text" : "formatting") \(board.data(forType: late) != nil)")
  }

  // MARK: A. An Undo in the Library that fails

  static func sql(_ folder: URL, _ sql: String) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    guard sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK else { throw Failure(what: "open") }
    sqlite3_busy_timeout(db, 5_000)
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(what: "sql " + String(cString: sqlite3_errmsg(db))) }
  }

  static func failedUndo(fails: Bool) async throws {
    let folder = try makeTemporaryStoreDirectory("failed-undo")
    let suite = "orbit-fault2-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let name = fails ? "the store refuses Undo once" : "control: Undo works"
    var clip: ItemID?
    do {
      let store = try ClipStore(directory: folder)
      let id = try add(store, "wanted", 1)
      clip = id
      _ = try add(store, "other", 2)
      let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in },
                                   onStoreMutated: {}, onOpenSettings: {}, deleteUndoWindow: 60)
      func isShown() throws -> Bool { try store.page(.text, limit: 10).items.contains { $0.id == id } }
      guard let row = try store.page(.text, limit: 10).items.first(where: { $0.id == id }) else { throw Failure(what: "row") }
      model.delete(row)
      check(try !isShown(), "control: deleted, so not shown")
      if fails { try sql(folder, "CREATE TRIGGER refuse BEFORE DELETE ON pending_delete BEGIN SELECT RAISE(ABORT, 'refused'); END") }
      let first = model.undoPendingDelete()
      check(first != fails, "\(name): the first Undo \(fails ? "fails" : "succeeds")")
      if fails {
        try sql(folder, "DROP TRIGGER refuse")
        let again = model.undoPendingDelete()
        check(again, "\(name), then works again: “Try again” brings the clip back")
      }
      check(try isShown(), "\(name): the clip is back in the history")
      model.teardown()
      await pause(200)
    }
    let later = try ClipStore(directory: folder)
    check(try later.page(.text, limit: 10).items.contains { $0.id == clip }, "\(name): the clip is there after a restart")
  }

  // MARK: C. A drop on a shelf while the screens change

  static func shelfDrop(cancels: Bool) async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("fault2-drop")), shelf = hub.data.shelves[0]
    let drops = DropToNotchController(
      store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false },
      frontmostAppBundleID: { nil }, ingest: { ingestor, snapshot, context in
        Thread.sleep(forTimeInterval: 0.3) // a large picture
        return try ingestor.ingest(snapshot, context: context)
      })
    drops.onShelfDrop = { id, shelf in hub.update { $0.add(id.rawValue, to: shelf) } }
    defer { drops.stop(); hub.update { $0.shelves[0].ids = [] } }
    let taken = drops.handleShelfDrop(snapshot: RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic drop"))]), target: shelf)
    await pause(80)
    if cancels { drops.cancel() } // as OrbitApp.applicationDidChangeScreenParameters does
    await pause(700)
    let saved = try store.page(.text, limit: 5).items.count, name = cancels ? "screens change while a drop on a shelf is saved" : "control: a drop on a shelf"
    check(taken && saved == 1, "control: \(name): the drop is taken and the clip is in the history", "\(saved) clips")
    check(hub.data.shelves[0].ids.count == 1, "\(name): the clip is on the shelf", "\(hub.data.shelves[0].ids.count) on the shelf")
  }

  // MARK: D. A lower history limit

  static func lowerLimit() async throws {
    let suite = "orbit-fault2-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("fault2-limit"))
    for n in 1...120 { _ = try add(store, "clip \(n)", n) }
    let settings = AppSettings(defaults: defaults), hover = HoverInteraction(onLeave: {})
    settings.connect(store: store, hover: hover)
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    defer { capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite) }
    func count() throws -> Int { try store.page(.text, limit: 200).items.count }
    await capture.drain()
    let before = try count()
    settings.values.historyLimit = 100
    await pause(3_000); await capture.drain()
    let after = try count()
    check(before == 120 && store.settings.historyLimit == 100, "control: 120 clips, and the store has the new limit of 100")
    check(after == 100, "a lower history limit is applied without a new copy, 3 s later", "\(after) clips")
    board.clearContents(); board.setString("synthetic next", forType: .string)
    capture.captureNow(); await capture.drain(); await pause(50); await capture.drain()
    check(try count() == 100, "control: the next copy applies it", "\(try count()) clips")
  }

  // MARK: E. Saving a clip of several files

  static func saveFiles(refused: Bool) throws {
    let root = try makeTemporaryStoreDirectory("fault2-files"), files = FileManager.default
    let store = try ClipStore(directory: root.appendingPathComponent("store")), out = root.appendingPathComponent("out")
    let urls = ["one.txt", "two.txt"].map { root.appendingPathComponent($0) }
    for url in urls { try Data("synthetic".utf8).write(to: url) }
    let items = urls.map { RecordingItem([(PasteboardTypes.fileURL, .bytes($0.dataRepresentation))]) }
    guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 1, items: items),
      context: CaptureContext(frontmostAppBundleID: nil, now: Date())) else { throw Failure(what: "file clip") }
    if refused { try files.setAttributes([.posixPermissions: 0], ofItemAtPath: urls[1].path) }
    let saved = try? ClipBundle.save([id], from: store, images: out, texts: out)
    let folder = ClipboardExporter.ownedSecureDirectory(for: out)
    let left = ((try? files.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.count
    if refused {
      check(saved == nil, "control: the second of two files can't be read: the save says it failed")
      check(left == 0, "the second of two files can't be read: nothing half done stays behind", "\(left) of 2 files left")
    } else { check(saved != nil && left == 2, "control: a clip of two files is saved as two files", "\(left) files") }
  }

  // MARK: F. A floating shelf shown as a grid

  static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

  static func floatingGrid() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("fault2-float")), floating = FloatingShelf()
    var ids: [String] = []
    for n in 1...12 { ids.append(try add(store, "float \(n)", n).rawValue) }
    hub.update { $0.shelves[0].ids = ids; $0.shelves[0].asGrid = true }
    let shelf = hub.data.shelves[0]
    floating.show(shelf, store: store, near: NSPoint(x: -5_000, y: -5_000))
    defer { floating.close(shelf.id); hub.update { $0.shelves[0].ids = []; $0.shelves[0].asGrid = false; $0.queue = [] } }
    func strip() -> NSScrollView? { floating.probeCards[shelf.id]?.contentView.map(views)?.compactMap { $0 as? NSScrollView }.first { $0.documentView != nil } }
    await pause(500)
    guard let first = strip() else { throw Failure(what: "no strip") }
    first.contentView.scroll(to: NSPoint(x: 500, y: 0))
    await pause(300)
    check(strip()?.contentView.bounds.minX == 500, "control: a floating grid stays where it was scrolled to")
    hub.update { $0.queue = [ids[0]] } // any change of a shelf, the queue or the ⌘V mode
    floating.refresh() // as OrbitApp's hub.onChange does
    await pause(500)
    check(strip()?.contentView.bounds.minX == 500, "a floating grid stays there when the queue changes", "at \(strip()?.contentView.bounds.minX ?? -1)")
  }

  // MARK: G. ↓ on a shelf whose clips are still being read

  final class KeyPanel: NSPanel {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
  }

  static func downWhileReading(waits: Bool) async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("fault2-down"))
    var ids: [String] = []
    for n in 1...5 { ids.append(try add(store, "down \(n)", n).rawValue) }
    hub.update { $0.shelves[0].ids = ids; $0.selected = $0.shelves[0].id }
    defer { hub.update { $0.shelves[0].ids = [] } }
    let window = KeyPanel(contentRect: NSRect(x: -6_000, y: 0, width: 696, height: 350), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    let page = NotchShelfPage(store: store, queue: false)
    page.frame = NSRect(x: 0, y: 0, width: 696, height: 350)
    window.contentView?.addSubview(page)
    page.refresh()
    if waits { await pause(500) }
    page.takeKeyboard()
    let down = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)!
    let handled = page.handleShelfKey(down)
    await pause(500)
    let label = (window.firstResponder as? NSView)?.accessibilityLabel() ?? "none"
    check(handled, "control: ↓ is taken as a key of the shelf")
    check(label.hasPrefix("Select "), "\(waits ? "control: ↓ on a shelf that is there" : "↓ while the shelf's clips are still being read") goes to the first clip",
          label.hasPrefix("Select ") ? "on a clip" : label.hasSuffix(" items") ? "still on the shelf" : "elsewhere")
  }

  // MARK: I, J. Settings

  static func settingsPage(_ tab: OrbitSettingsViewController.Tab, _ settings: AppSettings) throws -> (SettingsWindow, NSWindow) {
    OrbitSettingsViewController.lastSelectedTab = tab
    let owner = SettingsWindow()
    owner.prepareWindow(settings: settings)
    guard let window = owner.window else { throw Failure(what: "no Settings window") }
    window.layoutIfNeeded()
    return (owner, window)
  }

  static func typedNumber(closes: Bool) async throws {
    let suite = "orbit-fault2-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults), (owner, window) = try settingsPage(.history, settings)
    guard let field = window.contentView.map(views)?.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Clips to keep, without pinned (100 to 100,000)" && $0.isEditable }),
          window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { throw Failure(what: "no number field") }
    editor.selectAll(nil)
    editor.insertText("250", replacementRange: editor.selectedRange())
    if closes { window.close() } else { window.makeFirstResponder(nil) }
    await pause(100)
    check(settings.values.historyLimit == 250, "\(closes ? "a number typed, then the window closed" : "control: a number typed, then the field left"): the number is kept", "\(settings.values.historyLimit)")
    withExtendedLifetime(owner) {}
    if !closes { window.close() }
  }

  /// Orbit refuses to capture only from listed apps while none is listed: it would save nothing.
  static func emptyAllowList() async throws {
    let suite = "orbit-fault2-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.ignoredApps = ["org.example.only"]
    settings.values.ignoreAllAppsExceptListed = true
    let (owner, window) = try settingsPage(.filters, settings)
    defer { window.close() }
    check(settings.values.storeSettings.permitsCapture(from: "org.example.only"), "control: with one app listed, its copies are saved")
    guard let remove = window.contentView.map(views)?.compactMap({ $0 as? OrbitPillButton }).first(where: { $0.accessibilityName == "Remove org.example.only" })
    else { throw Failure(what: "no Remove") }
    (window.contentViewController as? OrbitSettingsViewController)?.showRefusal = { _ in }
    remove.onPress?()
    await pause(100)
    let now = settings.values
    check(now.ignoreAllAppsExceptListed && now.ignoredApps == ["org.example.only"] && now.storeSettings.permitsCapture(from: "org.example.only"),
          "the last listed app stays, and its copies are still saved", "listed \(now.ignoredApps.count)")
    withExtendedLifetime(owner) {}
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let cases: [(String, @MainActor () async throws -> Void)] = [
      ("B", { for html in [false, true] { for order in [Order.before, .poll, .press] { try await staleQueue(order, htmlFirst: html) } } }),
      ("A", { try await failedUndo(fails: false); try await failedUndo(fails: true) }),
      ("C", { try await shelfDrop(cancels: false); try await shelfDrop(cancels: true) }),
      ("D", { try await lowerLimit() }),
      ("E", { try saveFiles(refused: false); try saveFiles(refused: true) }),
      ("F", { try await floatingGrid() }),
      ("G", { try await downWhileReading(waits: true); try await downWhileReading(waits: false) }),
      ("I", { try await typedNumber(closes: false); try await typedNumber(closes: true) }),
      ("J", { try await emptyAllowList() }),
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
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
