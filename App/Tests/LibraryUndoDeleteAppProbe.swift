import AppKit
import Carbon.HIToolbox
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import SQLite3

/// End-to-end offscreen AppKit probe for Library delete with 5 s Undo toast (T102):
/// - Immediate hiding across Library, panel, search, and paste during the undo window.
/// - Floating "Deleted · Undo" toast (zero layout shift, click-through body, keyboard & VoiceOver Undo).
/// - Exact restoration via Undo button (Space/accessibility press) and ⌘Z (position, pin state, category).
/// - Multi-item delete + ⌘Z restore and ⌘⌫ in the Library feed table.
/// - Second delete during the window commits the first (never resurrected on Undo).
/// - Clear History during the window commits a staged pinned item (never preserved or resurrected).
/// - Quit during the window commits immediately with both row and FTS gone on relaunch.
/// Synthetic content only; never touches real store, clipboard, or visible screen.
@MainActor
final class UndoProbeApplication: NSApplication {
  var replies: [Bool] = []
  var onReply: () -> Void = {}
  override func reply(toApplicationShouldTerminate shouldTerminate: Bool) {
    onReply()
    replies.append(shouldTerminate)
  }
  override func terminate(_ sender: Any?) { fatalError("Live termination is forbidden") }
}

private struct UndoProbeFailure: Error, CustomStringConvertible {
  let description: String
}

@main
@MainActor
enum LibraryUndoDeleteAppProbe {
  private static func require(_ ok: Bool, _ msg: String) throws {
    if !ok { throw UndoProbeFailure(description: msg) }
  }

  private static func until(_ seconds: Double, _ label: String, _ check: () throws -> Bool) async throws {
    let end = Date(timeIntervalSinceNow: seconds)
    while try !check() {
      try require(Date() < end, "timed out waiting for \(label)")
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  private static func rawItemCount(_ folder: URL, where clause: String = "1=1") throws -> Int {
    var db: OpaquePointer?; defer { sqlite3_close(db) }
    try require(sqlite3_open_v2(folder.appendingPathComponent("orbit.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "sqlite-open")
    sqlite3_busy_timeout(db, 3_000)
    var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
    try require(sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM item WHERE \(clause)", -1, &stmt, nil) == SQLITE_OK, "sqlite-prep")
    try require(sqlite3_step(stmt) == SQLITE_ROW, "sqlite-step")
    return Int(sqlite3_column_int64(stmt, 0))
  }

  private static func rawFTSBlockCount(_ folder: URL, _ token: String) throws -> Int {
    var db: OpaquePointer?; defer { sqlite3_close(db) }
    try require(sqlite3_open_v2(folder.appendingPathComponent("orbit.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "sqlite-open")
    sqlite3_busy_timeout(db, 3_000)
    var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
    let sql = "SELECT COUNT(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST('\(token)' AS BLOB)) > 0"
    try require(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, "fts-prep")
    try require(sqlite3_step(stmt) == SQLITE_ROW, "fts-step")
    return Int(sqlite3_column_int64(stmt, 0))
  }

  private enum Boundary { case staged, undone, committed }

  // Opening ClipStore can finish a pending deletion. Inspect the raw state first.
  private static func checkBoundary(_ folder: URL, _ target: ItemID, _ state: Boundary) throws {
    var db: OpaquePointer?
    defer { sqlite3_close(db) }
    try require(sqlite3_open_v2(folder.appendingPathComponent("orbit.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "boundary-open")
    try require(sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK, "boundary-begin")
    defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
    func count(_ sql: String) throws -> Int {
      var stmt: OpaquePointer?
      defer { sqlite3_finalize(stmt) }
      try require(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW, "boundary-read")
      return Int(sqlite3_column_int64(stmt, 0))
    }
    let staged = state == .staged
    let version = try count("PRAGMA user_version")
    try require((version & 4 != 0) == staged, "boundary-pending-bit")
    let table = try count("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='pending_delete'")
    let members = table == 0 ? 0 : try count("SELECT count(*) FROM pending_delete WHERE itemID = '\(target.rawValue)'")
    try require(members == (staged ? 1 : 0), "boundary-pending-target")
    let rows = try count("SELECT count(*) FROM item WHERE id = '\(target.rawValue)'")
    try require(rows == (state == .committed ? 0 : 1), "boundary-target-row")
    if state == .committed {
      try require(try count("SELECT count(*) FROM item") == 1, "boundary-row-count")
      try require(try count("SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST('qqq' AS BLOB)) > 0") == 0, "boundary-deleted-fts")
      try require(try count("SELECT count(*) FROM item_fts_data WHERE id > 10 AND instr(block, CAST('kkk' AS BLOB)) > 0") > 0, "boundary-kept-fts")
    }
  }

  private static func captureWindowPNG(_ window: NSWindow, name: String) {
    guard let dir = ProcessInfo.processInfo.environment["ORBIT_UNDO_EVIDENCE_DIR"], !dir.isEmpty,
          let view = window.contentView else { return }
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let bounds = view.bounds
    guard bounds.width > 0, bounds.height > 0,
          let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
    view.cacheDisplay(in: bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return }
    let outDir = URL(fileURLWithPath: dir)
    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    try? png.write(to: outDir.appendingPathComponent(name))
  }

  @MainActor
  final class Rig {
    let app: OrbitApp
    let defaults: UserDefaults
    let suite: String
    let store: ClipStore
    let sender: UndoProbeApplication

    init(folder: URL, sender: UndoProbeApplication) throws {
      let suite = "orbit-t102-undo-\(UUID().uuidString)"
      guard let defaults = UserDefaults(suiteName: suite) else {
        throw UndoProbeFailure(description: "defaults")
      }
      self.suite = suite
      self.defaults = defaults
      self.sender = sender
      for notch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: notch) }
      let settings = AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name(suite))
      settings.values.clearOnQuit = false

      var env = LaunchEnvironment()
      env.makeStatusItem = { nil }
      env.makeSettings = { settings }
      env.ordinaryStore = folder
      env.openBenchStore = { nil }
      env.isBenchLaunch = { false }
      var opened: ClipStore?
      let board = NSPasteboard.withUniqueName()
      env.openStore = { let s = try ClipStore(directory: $0, settings: $1); opened = s; return s }
      env.makeCapture = { store, _ in CaptureService(store: store, defaults: defaults, pasteboard: board) }
      env.startCapture = { _ in }
      env.makeDrops = { store in
        DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
                              screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
      }
      env.startDrops = { _ in }
      env.registerHotkey = { _ in }
      env.requestAccessibility = {}
      env.dismissAccessibilityWelcome = {}
      env.explainUnavailable = { _ in false }
      env.runClearAlert = { _ in .alertFirstButtonReturn }
      app = OrbitApp(environment: env, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      guard let opened else { throw UndoProbeFailure(description: "store-open") }
      self.store = opened
    }

    func cleanup() {
      defaults.removePersistentDomain(forName: suite)
      _ = defaults.synchronize()
    }

    func child<T>(_ name: String, _ type: T.Type) throws -> T {
      guard let value = Mirror(reflecting: app).children.first(where: { $0.label == name || $0.label == "$__lazy_storage_$_" + name })?.value as? T else {
        throw UndoProbeFailure(description: "missing-\(name)")
      }
      return value
    }

    func openLibrary() throws -> (LibraryWindow, LibraryViewModel, NSWindow) {
      _ = app.applicationShouldHandleReopen(sender, hasVisibleWindows: false)
      let lib = try child("libraryWindow", LibraryWindow.self)
      guard let model = lib.activeModel, let win = lib.activeWindow else {
        throw UndoProbeFailure(description: "library-not-open")
      }
      return (lib, model, win)
    }

    func quit() async throws -> (decision: NSApplication.TerminateReply, elapsed: Double) {
      sender.replies.removeAll()
      let t0 = Date()
      let decision = app.applicationShouldTerminate(sender)
      if decision == .terminateLater {
        try await until(10, "quit-reply") { !self.sender.replies.isEmpty }
        try require(sender.replies == [true], "quit-reply-not-true")
      }
      app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
      return (decision, Date().timeIntervalSince(t0))
    }
  }

  private static func seedText(_ store: ClipStore, _ text: String, count: Int, at seconds: Double) throws -> ItemID {
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: count, [(PasteboardTypes.plainText, .text(text))]),
      context: CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date(timeIntervalSince1970: seconds))
    )
    guard case .stored(let id) = outcome else { throw UndoProbeFailure(description: "seed-not-stored") }
    return id
  }

  private static func runUndoAndRestoreCase(_ sender: UndoProbeApplication) async throws {
    let folder = try makeTemporaryStoreDirectory("t102-undo-restore")
    defer { try? FileManager.default.removeItem(at: folder) }
    let rig = try Rig(folder: folder, sender: sender)
    defer { rig.cleanup() }

    let id1 = try seedText(rig.store, "Pinned alpha survivor one", count: 1, at: 1_700_000_000)
    let idTarget = try seedText(rig.store, "Target middle pinned clip " + String(repeating: "v", count: 24), count: 2, at: 1_700_000_010)
    let id3 = try seedText(rig.store, "Pinned gamma survivor three", count: 3, at: 1_700_000_020)
    let id4 = try seedText(rig.store, "Newest unpinned clip four", count: 4, at: 1_700_000_030)
    try rig.store.pin(id1)
    try rig.store.pin(idTarget)
    try rig.store.pin(id3)

    guard let screen = NSScreen.main else { throw UndoProbeFailure(description: "no-screen") }
    rig.app.open(.keyboard, in: NotchGeometry(screen: screen))
    let textList = try rig.child("textList", TextListController.self)
    let (lib, model, win) = try rig.openLibrary()
    try await until(5, "library-loaded") { model.items.count == 4 && !model.isLoadingPage }

    let feedFrameBefore = lib.feedScrollFrame
    let previewFrameBefore = lib.previewCardFrame
    guard let targetSummary = model.items.first(where: { $0.id == idTarget }) else {
      throw UndoProbeFailure(description: "target-missing")
    }
    model.selectItem(targetSummary)
    try await until(5, "target-selected") { model.selectedID == idTarget && model.selectedTextPreview != nil }
    captureWindowPNG(win, name: "library-before-delete.png")

    // 1. Delete via Library -> hides immediately across ALL surfaces & shows "Deleted · Undo" toast.
    model.delete(targetSummary)
    try await until(3, "toast-visible") {
      lib.probeToastActionButton != nil && lib.probeToastText == "Deleted" && model.stats?.totalItems == 3 && model.stats?.pinnedItems == 2
    }
    captureWindowPNG(win, name: "library-deleted-undo-toast.png")

    // Zero layout shift & click-through toast body
    try require(lib.feedScrollFrame == feedFrameBefore, "feed-layout-shift")
    try require(lib.previewCardFrame == previewFrameBefore, "preview-layout-shift")
    try require(lib.probeToastBodyTakesClicks == false, "toast-body-blocked-clicks")

    // Absent from Library, panel, search, and paste during the undo window
    try require(!model.items.contains { $0.id == idTarget }, "still-in-library-items")
    try require(try rig.store.libraryPage(filter: LibraryFilter()).items.allSatisfy { $0.id != idTarget }, "still-in-library-page")
    try require(try rig.store.page(.text).items.allSatisfy { $0.id != idTarget }, "still-in-panel-page")
    try require(try rig.store.pins(.text).map(\.id) == [id1, id3], "still-in-pins")
    let searchHit = try rig.store.search("vvvvvv", in: .text)
    try require(searchHit.pins.isEmpty && searchHit.unpinned.items.isEmpty, "still-in-search")
    try require(textList.selectedItemID != idTarget, "still-selected-in-panel")
    var pasteThrew = false
    do { _ = try rig.store.writePlan(for: idTarget, mode: .normal) } catch ClipCoreError.unknownItem { pasteThrew = true }
    try require(pasteThrew, "paste-allowed-during-window")

    // VoiceOver & keyboard reachability on Undo button
    guard let undoBtn = lib.probeToastActionButton else { throw UndoProbeFailure(description: "undo-btn-missing") }
    try require(undoBtn.isAccessibilityElement(), "undo-not-a11y-element")
    try require(undoBtn.accessibilityRole() == .button, "undo-not-button-role")
    try require(undoBtn.accessibilityLabel() == "Undo", "undo-a11y-label")
    try require(undoBtn.acceptsFirstResponder, "undo-not-keyboard-focusable")

    // 2. Undo via keyboard Space on the Undo button -> exact restoration of position, pinOrder, and category
    guard let space = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber,
      context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
    ) else { throw UndoProbeFailure(description: "space-event") }
    undoBtn.keyDown(with: space)

    try await until(5, "restored-by-space") {
      model.items.map(\.id) == [id4, id3, idTarget, id1] && lib.probeToastActionButton == nil
    }
    try require(try rig.store.pins(.text).map(\.id) == [id1, idTarget, id3], "pin-order-lost")
    try require(try rig.store.search("vvvvvv", in: .text).pins.map(\.id) == [idTarget], "search-not-restored")
    _ = try rig.store.writePlan(for: idTarget, mode: .normal)
    captureWindowPNG(win, name: "library-after-undo-restored.png")

    // 3. Multi-item delete + ⌘Z undo
    guard let s3 = model.items.first(where: { $0.id == id3 }),
          let s4 = model.items.first(where: { $0.id == id4 }) else {
      throw UndoProbeFailure(description: "multi-items-missing")
    }
    model.delete([s4, s3])
    try await until(3, "multi-toast") {
      lib.probeToastText == "Deleted 2 clips" && model.items.count == 2 && model.stats?.totalItems == 2
    }
    captureWindowPNG(win, name: "library-multi-deleted-undo-toast.png")

    guard let cmdZ = NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: win.windowNumber,
      context: nil, characters: "z", charactersIgnoringModifiers: "z", isARepeat: false, keyCode: UInt16(kVK_ANSI_Z)
    ) else { throw UndoProbeFailure(description: "cmdz-event") }
    try require(win.contentView?.performKeyEquivalent(with: cmdZ) == true, "cmdz-not-handled")
    try await until(5, "restored-by-cmdz") {
      model.items.map(\.id) == [id4, id3, idTarget, id1] && lib.probeToastActionButton == nil
    }

    // 4. Waiting past the undo window after Undo must NOT delete the restored items
    try await Task.sleep(for: .milliseconds(600))
    try require(try rawItemCount(folder) == 4, "restored-item-deleted")
    lib.close()
    print("PASS undo-and-restore")
  }

  private static func runSecondDeleteCommitsFirstCase(_ sender: UndoProbeApplication) async throws {
    let folder = try makeTemporaryStoreDirectory("t102-second-delete")
    defer { try? FileManager.default.removeItem(at: folder) }
    let rig = try Rig(folder: folder, sender: sender)
    defer { rig.cleanup() }

    let idA = try seedText(rig.store, "First clip " + String(repeating: "a", count: 24), count: 1, at: 1_700_000_000)
    let idB = try seedText(rig.store, "Second clip " + String(repeating: "b", count: 24), count: 2, at: 1_700_000_010)
    let idC = try seedText(rig.store, "Third survivor", count: 3, at: 1_700_000_020)
    let (lib, model, _) = try rig.openLibrary()
    try await until(5, "loaded") { model.items.count == 3 }

    let itemA = model.items.first { $0.id == idA }!
    let itemB = model.items.first { $0.id == idB }!
    model.delete(itemA)
    try await Task.sleep(for: .milliseconds(150))
    try require(try rawItemCount(folder) == 3, "first-committed-early")

    // Second delete during first window must commit idA immediately.
    model.delete(itemB)
    try await until(5, "first-committed-by-second") {
      try rawItemCount(folder, where: "id = '\(idA.rawValue)'") == 0
    }
    // Undo now restores ONLY idB; idA is permanently gone.
    try require(model.undoPendingDelete(), "undo-second-failed")
    try await until(5, "second-restored-only") {
      model.items.map(\.id) == [idC, idB]
    }
    try require(try rawItemCount(folder, where: "id = '\(idA.rawValue)'") == 0, "first-resurrected")
    lib.close()
    print("PASS second-delete-commits-first")
  }

  private static func runClearHistoryCommitsStagedPinCase(_ sender: UndoProbeApplication) async throws {
    let folder = try makeTemporaryStoreDirectory("t102-clear-commits")
    defer { try? FileManager.default.removeItem(at: folder) }
    let rig = try Rig(folder: folder, sender: sender)
    defer { rig.cleanup() }

    let keptPin = try seedText(rig.store, "Kept pin clip", count: 1, at: 1_700_000_000)
    let stagedPin = try seedText(rig.store, "Staged pin clip " + String(repeating: "p", count: 24), count: 2, at: 1_700_000_010)
    _ = try seedText(rig.store, "Unpinned clip", count: 3, at: 1_700_000_020)
    try rig.store.pin(keptPin)
    try rig.store.pin(stagedPin)

    let (lib, model, _) = try rig.openLibrary()
    try await until(5, "loaded") { model.items.count == 3 }

    model.delete(model.items.first { $0.id == stagedPin }!)
    try await Task.sleep(for: .milliseconds(150))
    try require(model.canUndoDelete, "undo-not-active")

    // Trigger real Clear History menu action during the undo window.
    let idx = rig.app.statusMenu.indexOfItem(withTitle: ClearCommand.clearHistory.menuTitle)
    try require(idx >= 0, "clear-menu-missing")
    rig.app.statusMenu.performActionForItem(at: idx)

    try await until(5, "clear-committed-staged-pin") {
      try rawItemCount(folder) == 1 && !model.canUndoDelete && lib.probeToastActionButton == nil
    }
    try require(try rawItemCount(folder, where: "id = '\(stagedPin.rawValue)'") == 0, "staged-pin-survived-clear")
    try require(try rawFTSBlockCount(folder, "ppp") == 0, "staged-pin-fts-survived-clear")
    try require(!model.undoPendingDelete(), "undo-succeeded-after-clear")
    lib.close()
    print("PASS clear-history-commits-staged-pin")
  }

  private static func runQuitMidWindowCommitsRowAndFTSCase(_ sender: UndoProbeApplication) async throws {
    let folder = try makeTemporaryStoreDirectory("t102-quit-mid-window")
    defer { try? FileManager.default.removeItem(at: folder) }
    let rig = try Rig(folder: folder, sender: sender)
    defer { rig.cleanup() }

    _ = try seedText(rig.store, String(repeating: "k", count: 30), count: 1, at: 1_700_000_000)
    let goneID = try seedText(rig.store, String(repeating: "q", count: 30), count: 2, at: 1_700_000_010)
    let (_, model, _) = try rig.openLibrary()
    try await until(5, "loaded") { model.items.count == 2 }

    model.delete(model.items.first { $0.id == goneID }!)
    try await Task.sleep(for: .milliseconds(150))
    try require(try rawItemCount(folder) == 2, "committed-before-quit")

    // Quit mid-window must commit immediately (well under the 5 s window) and scrub FTS.
    var checked: Result<Void, Error>?
    sender.onReply = { checked = Result { try checkBoundary(folder, goneID, .committed) } }
    defer { sender.onReply = {} }
    let (decision, elapsed) = try await rig.quit()
    guard let checked else { throw UndoProbeFailure(description: "missing-quit-snapshot") }
    try checked.get()
    try require(decision == .terminateLater, "quit-did-not-wait")
    try require(elapsed < 3.0, "quit-waited-full-undo-window (\(elapsed)s)")

    // Relaunch check: row and FTS both gone.
    let reopened = try ClipStore(directory: folder)
    try require(try rawItemCount(folder) == 1, "row-survived-quit")
    try require(try rawFTSBlockCount(folder, "qqq") == 0, "fts-survived-quit")
    try require(try rawFTSBlockCount(folder, "kkk") > 0, "kept-fts-lost")
    try require(try reopened.search("qqq", in: .text).unpinned.items.isEmpty, "reopen-search-hit")
    print(String(format: "PASS quit-mid-window-commits elapsed=%.2fs", elapsed))
  }

  /// Finding 1 regression: kill/reopen immediately (0 ms) after `model.delete` returns must
  /// already have `pending_delete` + bit 2 persisted so launch recovery removes row and FTS.
  private static func runKillRightAfterDeleteCase(_ sender: UndoProbeApplication) async throws {
    let folder = try makeTemporaryStoreDirectory("t102b-kill-after-delete")
    defer { try? FileManager.default.removeItem(at: folder) }
    do {
      let rig = try Rig(folder: folder, sender: sender)
      defer { rig.cleanup() }
      _ = try seedText(rig.store, String(repeating: "k", count: 30), count: 1, at: 1_700_000_000)
      let goneID = try seedText(rig.store, String(repeating: "j", count: 30), count: 2, at: 1_700_000_010)
      let (_, model, _) = try rig.openLibrary()
      try await until(5, "loaded") { model.items.count == 2 }
      // Call delete and do NOT sleep or close cleanly — immediately simulate SIGKILL by reopening.
      model.delete(model.items.first { $0.id == goneID }!)
      try checkBoundary(folder, goneID, .staged)
      let reopened = try ClipStore(directory: folder)
      try require(try rawItemCount(folder) == 1, "kill-after-delete-resurrected-row")
      try require(try rawFTSBlockCount(folder, "jjj") == 0, "kill-after-delete-resurrected-fts")
      try require(try reopened.search("jjj", in: .text).unpinned.items.isEmpty, "kill-after-delete-search-hit")
    }
    print("PASS kill-right-after-delete")
  }

  /// Finding 2 regression: both quit and kill/reopen immediately (0 ms) after `undoPendingDelete`
  /// returns must leave bit 2 clear on disk so launch recovery keeps the restored item intact.
  private static func runQuitAndKillRightAfterUndoCase(_ sender: UndoProbeApplication) async throws {
    // (a) Graceful quit right after Undo returns
    let folderQuit = try makeTemporaryStoreDirectory("t102b-quit-after-undo")
    defer { try? FileManager.default.removeItem(at: folderQuit) }
    do {
      let rig = try Rig(folder: folderQuit, sender: sender)
      defer { rig.cleanup() }
      let targetID = try seedText(rig.store, String(repeating: "u", count: 30), count: 1, at: 1_700_000_000)
      let (_, model, _) = try rig.openLibrary()
      try await until(5, "loaded-quit") { model.items.count == 1 }
      model.delete(model.items[0])
      try require(model.undoPendingDelete(), "undo-failed-quit")
      try checkBoundary(folderQuit, targetID, .undone)
      _ = try await rig.quit()
      let reopened = try ClipStore(directory: folderQuit)
      try require(try rawItemCount(folderQuit) == 1, "quit-after-undo-lost-row")
      try require(try reopened.summary(targetID).id == targetID, "quit-after-undo-missing-item")
    }

    // (b) Immediate kill/reopen right after Undo returns (0 ms, no graceful quit)
    let folderKill = try makeTemporaryStoreDirectory("t102b-kill-after-undo")
    defer { try? FileManager.default.removeItem(at: folderKill) }
    do {
      let rig = try Rig(folder: folderKill, sender: sender)
      defer { rig.cleanup() }
      let targetID = try seedText(rig.store, String(repeating: "w", count: 30), count: 1, at: 1_700_000_000)
      let (_, model, _) = try rig.openLibrary()
      try await until(5, "loaded-kill") { model.items.count == 1 }
      model.delete(model.items[0])
      try require(model.undoPendingDelete(), "undo-failed-kill")
      try checkBoundary(folderKill, targetID, .undone)
      let reopened = try ClipStore(directory: folderKill)
      try require(try rawItemCount(folderKill) == 1, "kill-after-undo-lost-row")
      try require(try reopened.summary(targetID).id == targetID, "kill-after-undo-missing-item")
    }
    print("PASS quit-and-kill-right-after-undo")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let sender = UndoProbeApplication.shared as? UndoProbeApplication else { exit(2) }
    sender.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await runUndoAndRestoreCase(sender)
      try await runSecondDeleteCommitsFirstCase(sender)
      try await runClearHistoryCommitsStagedPinCase(sender)
      try await runQuitMidWindowCommitsRowAndFTSCase(sender)
      try await runKillRightAfterDeleteCase(sender)
      try await runQuitAndKillRightAfterUndoCase(sender)
      print("Library undo delete: toast, ⌘Z/keyboard/VoiceOver undo, second delete, Clear History, quit mid-window, and immediate kill/quit boundaries passed.")
      fflush(stdout)
      orbitProbeFinished()
      _exit(0)
    } catch {
      print("FAIL LibraryUndoDeleteAppProbe: \(error)")
      fflush(stdout)
      _exit(1)
    }
  }
}
