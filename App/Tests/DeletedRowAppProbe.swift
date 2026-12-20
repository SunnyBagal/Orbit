import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import SQLite3

/// Synthetic component and app regression. A committed delete makes subsequent reads fail.
/// Run only through an offscreen guard in a task-owned app bundle; no live services start.
@MainActor
final class DeletedRowApplication: NSApplication {
  override func terminate(_ sender: Any?) { fatalError("Live termination is forbidden") }
}

private struct DeletedRowFailure: Error { let stage: String }
private func need(_ ok: Bool, _ stage: String) throws { if !ok { throw DeletedRowFailure(stage: stage) } }
private func execute(_ folder: URL, _ sql: String) throws {
  var db: OpaquePointer?; defer { sqlite3_close(db) }
  try need(sqlite3_open(folder.appendingPathComponent("orbit.sqlite").path, &db) == SQLITE_OK, "fault-open")
  try need(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "fault-exec")
}

@main @MainActor
enum DeletedRowAppProbe {
  static func until(_ seconds: Double, _ stage: String, _ ok: () throws -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: seconds)
    while try !ok() { try need(Date() < end, stage); try await Task.sleep(for: .milliseconds(10)) }
  }

  @MainActor final class Rig {
    let app: OrbitApp, defaults: UserDefaults
    var store: ClipStore!, capture: CaptureService!
    init(_ folder: URL, _ suite: String) throws {
      let defaults = UserDefaults(suiteName: suite)!
      self.defaults = defaults
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("orbit-t71-probe"))
      settings.values.clearOnQuit = false
      var e = LaunchEnvironment()
      e.makeStatusItem = { nil }; e.makeSettings = { settings }; e.ordinaryStore = folder
      e.openBenchStore = { nil }; e.isBenchLaunch = { false }
      var opened: ClipStore?, made: CaptureService?
      let board = NSPasteboard.withUniqueName()
      e.openStore = { let s = try ClipStore(directory: $0, settings: $1); opened = s; return s }
      e.makeCapture = { store, _ in let c = CaptureService(store: store, defaults: defaults, pasteboard: board); made = c; return c }
      e.startCapture = { _ in }
      e.makeDrops = { store in DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil }) }
      e.startDrops = { _ in }; e.registerHotkey = { _ in }; e.requestAccessibility = {}; e.dismissAccessibilityWelcome = {}
      e.explainUnavailable = { _ in false }; e.runClearAlert = { _ in .alertSecondButtonReturn }
      app = OrbitApp(environment: e, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let opened, let made else { throw DeletedRowFailure(stage: "launch") }
      store = opened; capture = made
    }
    func child<T>(_ name: String, _ type: T.Type) throws -> T {
      guard let value = Mirror(reflecting: app).children.first(where: { $0.label == name || $0.label == "$__lazy_storage_$_" + name })?.value as? T else { throw DeletedRowFailure(stage: "member-" + name) }
      return value
    }
    func commandDelete() throws {
      let bar = try child("searchBar", SearchBar.self)
      guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
        characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: UInt16(kVK_Delete)) else { throw DeletedRowFailure(stage: "key") }
      try need(bar.handleKeyDown(key), "chord-not-handled")
    }
  }
  final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    let gate = DispatchSemaphore(value: 0)
    var reached: Bool { lock.withLock { entered } }
    func block() { lock.withLock { entered = true }; _ = gate.wait(timeout: .now() + 5) }
  }

  static func component(_ image: Bool, _ fails: Bool, hovering: Bool = false) async throws {
    let folder = try makeTemporaryStoreDirectory("t71-component")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let suite = "orbit-t71-component-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite); _ = defaults.synchronize() }
    let settings = AppSettings(defaults: defaults)
    let expectedCount = hovering ? 1 : 0
    if hovering {
      _ = try store.ingest(RecordingSnapshot(changeCount: 0, [(PasteboardTypes.plainText, .text("synthetic t71 survivor"))]), context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSinceNow: -100)))
    }
    let snapshot: RecordingSnapshot
    if image {
      snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.png, .bytes(Synthetic.image(width: 32, height: 24, format: .png, seed: 71)))])
    } else { snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic t71 text"))]) }
    guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: nil)) else { throw DeletedRowFailure(stage: "seed") }
    try await store.drainBackgroundWork()
    var copies = 0, mutated = false, immediate = false
    var model: LibraryViewModel!
    model = LibraryViewModel(store: store, settings: settings, onCopy: { _, _, done in copies += 1; done(Paster.Outcome(result: .copiedOnly)) },
      onStoreMutated: {
        mutated = true
        immediate = model.items.count == expectedCount && model.selectedID != id && (!hovering ? model.selectedTextPreview == nil && model.selectedImagePreview == nil : true)
      }, onOpenSettings: {})
    model.reloadAll()
    try await until(5, "load") { model.items.count == expectedCount + 1 && !model.isLoadingDetail && (model.selectedTextPreview != nil || model.selectedImagePreview != nil) }
    let item = model.items.first { $0.id == id }!
    if hovering {
      model.selectItem(model.items.first { $0.id != id }!)
      try await until(5, "survivor-preview") { model.selectedID != id && model.selectedTextPreview != nil }
    }
    let hold = Hold()
    defer { hold.gate.signal() }
    if fails { try execute(folder, "CREATE TRIGGER t71_refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'synthetic'); END") }
    else {
      store.setSingleDeleteHandler {
        // Delete has committed. Make both subsequent page and snapshot reads fail.
        try! execute(folder, "ALTER TABLE item RENAME TO t71_held_item")
        hold.block()
      }
    }
    model.hoverItem(item)
    model.delete(item)
    var beforeReturn = fails
    if !fails {
      try await until(5, "committed-hold") { hold.reached }
      try await Task.sleep(for: .milliseconds(100))
      beforeReturn = model.items.count == expectedCount && model.selectedID != id && !mutated
      hold.gate.signal()
    }
    try await until(5, "delete-callback") { mutated }
    try await until(5, "page-complete") { !model.isLoadingPage }
    if fails {
      try need(model.items.count == 1 && model.selectedID == id && (model.selectedTextPreview != nil || model.selectedImagePreview != nil), "failed-delete-changed-model")
    } else {
      let gone = model.items.count == expectedCount && model.selectedID != id && (!hovering ? model.selectedTextPreview == nil && model.selectedImagePreview == nil : true)
      model.selectItem(item); model.hoverItem(item)
      model.copy(item); model.togglePin(item)
      try await Task.sleep(for: .milliseconds(150))
      try need(beforeReturn && immediate && gone && model.items.count == expectedCount && model.selectedID != id && copies == 0 && model.statusBanner?.isError != true, "deleted-row-retained-or-actionable")
    }
    print("PASS component image=\(image) failedDelete=\(fails) pendingHover=\(hovering)")
  }

  static func panel(_ path: String, _ fails: Bool, _ sender: DeletedRowApplication) async throws {
    let folder = try makeTemporaryStoreDirectory("t71-panel")
    defer { try? FileManager.default.removeItem(at: folder) }
    let seedStore = try ClipStore(directory: folder)
    for i in 0..<2 {
      _ = try seedStore.ingest(RecordingSnapshot(changeCount: i + 1, [(PasteboardTypes.plainText, .text("synthetic t71 " + String(i)))]), context: CaptureContext(frontmostAppBundleID: nil, now: Date(timeIntervalSince1970: 1_800_000_000 + Double(i))))
    }
    let suite = "orbit-t71-panel-" + UUID().uuidString
    let rig = try Rig(folder, suite)
    defer { rig.defaults.removePersistentDomain(forName: suite); _ = rig.defaults.synchronize() }
    guard let screen = NSScreen.main else { throw DeletedRowFailure(stage: "screen") }
    _ = rig.app.applicationShouldHandleReopen(sender, hasVisibleWindows: false)
    let library = try rig.child("libraryWindow", LibraryWindow.self)
    guard let model = library.activeModel else { throw DeletedRowFailure(stage: "library") }
    rig.app.open(.keyboard, in: NotchGeometry(screen: screen))
    let target = try rig.store.libraryPage(filter: LibraryFilter(), after: nil, limit: 2).items[0].id
    let list = try rig.child("textList", TextListController.self)
    try await until(6, "loaded") { list.selectedItemID == target && model.items.count == 2 && model.selectedID == target && model.selectedTextPreview != nil }
    let item = model.items.first { $0.id == target }!
    guard let menu = list.table.onContextMenu?(target) else { throw DeletedRowFailure(stage: "menu") }
    menu.performActionForItem(at: menu.indexOfItem(withTitle: "Preview"))
    let preview = try rig.child("preview", PreviewPopover.self)
    try await until(5, "preview-open") { preview.target == target }
    let tracker = try rig.child("userDeletes", PendingUserDeletes.self)
    if fails { try execute(folder, "CREATE TRIGGER t71_refuse BEFORE DELETE ON item BEGIN SELECT RAISE(ABORT, 'synthetic'); END") }
    let hold = Hold()
    defer { hold.gate.signal() }
    var beforeReturn = fails
    if !fails { rig.store.setSingleDeleteHandler {
      try! execute(folder, "ALTER TABLE item RENAME TO t71_held_item")
      hold.block()
    } }
    if path == "library" {
      model.delete(item)
      // Library delete holds for the shared undo window before committing; measure handler/drain bounds from then.
      try await Task.sleep(for: .seconds(LibraryWindow.deleteUndoWindow))
    }
    else if path == "chord" { try rig.commandDelete() }
    else { menu.performActionForItem(at: menu.indexOfItem(withTitle: "Delete")) }
    if !fails {
      try await until(5, "committed-hold") { hold.reached }
      try await Task.sleep(for: .milliseconds(100))
      beforeReturn = !model.items.contains { $0.id == target } && model.selectedID != target && list.selectedItemID != target && preview.target == nil && !tracker.isEmpty
      hold.gate.signal()
    }
    try await until(6, "completion") { tracker.isEmpty }
    // Check again after the failed refresh; the earlier check was before delete returned.
    let immediate = !model.items.contains { $0.id == target } && model.selectedID != target && model.selectedTextPreview == nil && list.selectedItemID != target && preview.target == nil
    try await Task.sleep(for: .milliseconds(250))
    if fails {
      try need(model.items.contains { $0.id == target } && model.selectedID == target && list.selectedItemID == target, "failed-delete-changed-panel")
    } else {
      try need(beforeReturn && immediate && !model.items.contains { $0.id == target } && list.selectedItemID != target && list.table.numberOfRows == 0, "cross-window-row-retained")
    }
    library.close()
    print("PASS panel path=\(path) failedDelete=\(fails)")
  }

  static func main() async {
    guard ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"]?.contains("orbit-probe-offscreen") == true else { exit(2) }
    let args = Array(CommandLine.arguments.dropFirst())
    if args.isEmpty {
      var failures = 0
      let cases = ["component-text", "component-image", "component-failed", "component-image-failed", "component-hover", "library", "chord", "context", "panel-failed"]
      var completed = Set<String>()
      for name in cases {
        let p = Process(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = [name]
        let output = Pipe()
        p.standardOutput = output
        try! p.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        print(text, terminator: "")
        let results = text.split(separator: "\n").filter { $0.hasPrefix("PASS case=") }.map(String.init)
        if p.terminationReason != .exit || p.terminationStatus != 0
          || results != ["PASS case=\(name) stage=run"] || !completed.insert(name).inserted {
          failures += 1
        }
      }
      print("COMPLETE cases=\(cases.count) passed=\(cases.count - failures) failed=\(failures)")
      if failures != 0 || completed != Set(cases) { exit(1) }
      return
    }
    let sender = DeletedRowApplication.shared as! DeletedRowApplication
    sender.setActivationPolicy(.prohibited); LibraryWindow.benchOffscreen = true
    do {
      let name = args[0]
      if name.hasPrefix("component") { try await component(name.contains("image"), name.contains("failed"), hovering: name == "component-hover") }
      else { try await panel(name, name == "panel-failed", sender) }
      print("PASS case=\(name) stage=run")
      fflush(stdout); orbitProbeFinished(); _exit(0)
    } catch let e as DeletedRowFailure { print("FAIL \(args[0]) \(e.stage)") }
      catch { print("FAIL \(args[0]) category=\(type(of: error))") }
    fflush(stdout); _exit(1)
  }
}
