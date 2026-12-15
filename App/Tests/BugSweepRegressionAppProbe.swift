import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts
import ServiceManagement

/// Synthetic regression probe for T75/T78 bug sweep.
/// Never presents a window, never reads or writes the general pasteboard, never touches SMAppService.
@main
@MainActor
enum BugSweepRegressionAppProbe {
  struct Failure: Error {}

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var passed = 0
    let checks: [(String, () async throws -> Void)] = [
      ("T75-01-search-trim", searchWhitespace),
      ("T75-03-export-pages", exportUnloadedPages),
      ("T75-04-empty-text", emptyTextHistory),
      ("T75-06-wake-pause", independentWakeReasons),
      ("T78-01-settings-number", settingsNumericField),
      ("T78-02-library-page-keys", libraryPageKeyboard),
      ("T78-03-login-stale", loginPreferenceRefresh),
      ("T78-04-slot-silent", quickSlotMiss),
    ]
    for (name, check) in checks {
      do {
        try await check()
        passed += 1
        print("BugSweep app check=\(name) status=pass")
      } catch {
        // Outcome categories only: no synthetic payloads, item identifiers, or filesystem paths.
        print("BugSweep app check=\(name) status=fail")
      }
    }
    let visibleWindows = NSApp.windows.filter(\.isVisible).count
    print("BugSweep app regressions: passed=\(passed) total=\(checks.count) visibleWindows=\(visibleWindows)")
    exit(passed == checks.count && visibleWindows == 0 ? 0 : 1)
  }

  static func require(_ condition: Bool) throws {
    guard condition else { throw Failure() }
  }

  static func searchWhitespace() async throws {
    let search = SearchInteraction { _, _, _ in throw Failure() }
    search.setQuery(" \n\t ")
    try require(search.query.isEmpty && !search.isLoading)
    try require(search.returnAction(selected: nil) == .history)

    let trimmedSearch = SearchInteraction { _, _, _ in SearchResultPage() }
    trimmedSearch.setQuery("  alpha  ")
    try require(trimmedSearch.query == "alpha")
    trimmedSearch.setQuery("alpha ")
    try require(trimmedSearch.query == "alpha")
  }

  static func exportUnloadedPages() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-export")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    let suite = "orbit-t89-export-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = folder.appendingPathComponent("export").path
    for index in 1...60 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("synthetic-export-row-\(index)"))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
    }
    let model = LibraryViewModel(store: store, settings: settings,
      onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { model.teardown() }
    model.loadFirstPage()
    for _ in 0..<500 {
      if !model.isLoadingPage { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try require(model.items.count == 50)
    guard let url = await model.exportCurrentViewToSecureText() else { throw Failure() }
    let text = try String(contentsOf: url, encoding: .utf8)
    try require(text.components(separatedBy: "synthetic-export-row-").count - 1 == 60)
    try require(model.items.count == 50)
  }

  static func emptyTextHistory() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-empty")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let list = TextListController(store: store)
    list.reload()
    try require(list.emptyStateText == "No text matches")
    _ = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic row"))]),
      context: CaptureContext())
    list.reload()
    try require(list.emptyStateText == nil)
    list.releaseWindow()
  }

  static func independentWakeReasons() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-wake")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let suite = "orbit-t89-wake-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let board = NSPasteboard(name: .init("orbit-t89-wake-\(UUID())"))
    defer { board.releaseGlobally() }
    let capture = CaptureService(store: store, defaults: defaults, pasteboard: board)
    guard let scheduler = Mirror(reflecting: capture).children.first(where: { $0.label == "scheduler" })?.value as? PollScheduler
    else { throw Failure() }
    capture.start()
    defer { capture.stop() }
    _ = scheduler.pause(reason: [.displayAsleep, .systemAsleep])
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
    try require(scheduler.pauseReasons == .displayAsleep)
    _ = scheduler.pause(reason: [.screenLocked, .sessionInactive, .systemAsleep])
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    try require(scheduler.pauseReasons == [.displayAsleep, .screenLocked, .systemAsleep])
    await capture.drain()
  }

  static func findViews<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
    var result: [T] = []
    if let match = root as? T { result.append(match) }
    for child in root.subviews { result.append(contentsOf: findViews(type, in: child)) }
    return result
  }

  static func settingsNumericField() async throws {
    let suite = "orbit-t89-settings-num-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let shortcutName = KeyboardShortcuts.Name(suite)
    defer { KeyboardShortcuts.reset(shortcutName) }

    let settings = AppSettings(defaults: defaults, shortcutName: shortcutName)
    OrbitSettingsViewController.lastSelectedTab = .general
    let controller = OrbitSettingsViewController(
      settings: settings,
      onRevealFolder: { _ in },
      directPaste: DirectPasteAccess(isTrusted: { false }, openSettings: { _ in })
    )
    let window = NSWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 640),
      styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    defer {
      window.contentViewController = nil
      window.contentView = nil
    }
    controller.view.layoutSubtreeIfNeeded()
    try require(!window.isVisible)

    func dwellField() -> NSTextField? {
      findViews(NSTextField.self, in: controller.view).first { $0.accessibilityLabel() == "Hover dwell (ms)" }
    }
    func endEditing(_ field: NSTextField) {
      let note = Notification(name: NSControl.textDidEndEditingNotification, object: field)
      field.delegate?.controlTextDidEndEditing?(note)
    }

    guard let field = dwellField() else { throw Failure() }
    try require(field.stringValue == "200")

    // Invalid input restores last committed digits without rebuilding the tab.
    field.stringValue = "abc"
    endEditing(field)
    try require(field.stringValue == "200")
    try require(settings.values.hoverDwellMilliseconds == 200)
    try require(dwellField() === field)

    // Unchanged integer normalizes display without rebuilding the tab.
    field.stringValue = " 200 "
    endEditing(field)
    try require(field.stringValue == "200")
    try require(dwellField() === field)

    // Different integer commits and updates the setting.
    field.stringValue = "350"
    endEditing(field)
    try require(settings.values.hoverDwellMilliseconds == 350)
    try require(dwellField()?.stringValue == "350")
  }

  static func libraryPageKeyboard() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-lib-keys")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store"))
    let suite = "orbit-t89-lib-keys-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    for index in 1...51 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("synthetic-page-row-\(index)"))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
    }

    LibraryWindow.benchOffscreen = true
    defer { LibraryWindow.benchOffscreen = false }
    let model = LibraryViewModel(
      store: store, settings: settings,
      onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { model.teardown() }
    let controller = OrbitLibraryViewController(model: model)
    let window = NSWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 960, height: 640),
      styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    defer {
      window.contentViewController = nil
      window.contentView = nil
    }
    controller.view.layoutSubtreeIfNeeded()
    try require(!window.isVisible)

    model.reloadAll()
    for _ in 0..<200 {
      if model.items.count == 50 && !model.isLoadingPage && model.nextCursor != nil { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try require(model.items.count == 50 && model.nextCursor != nil)
    let firstPageIDs = Set(model.items.map(\.id))

    model.selectItem(model.items[49])
    guard let feedTable = findViews(NSTableView.self, in: controller.view).first,
          let down = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{F701}",
            charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125
          ) else { throw Failure() }

    feedTable.keyDown(with: down)
    for _ in 0..<100 {
      if model.items.count > 50 && !model.isLoadingMore { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try require(model.items.count == 51)

    feedTable.keyDown(with: down)
    guard let selected = model.selectedID else { throw Failure() }
    try require(!firstPageIDs.contains(selected))
    try require(!window.isVisible)
  }

  static func loginPreferenceRefresh() async throws {
    let suite = "orbit-t89-login-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure() }
    defer { defaults.removePersistentDomain(forName: suite) }
    let shortcutName = KeyboardShortcuts.Name(suite)
    defer { KeyboardShortcuts.reset(shortcutName) }

    var currentStatus: SMAppService.Status = .notRegistered
    let settings = AppSettings(defaults: defaults, shortcutName: shortcutName, loginStatus: { currentStatus })
    OrbitSettingsViewController.lastSelectedTab = .general
    let controller = OrbitSettingsViewController(
      settings: settings,
      onRevealFolder: { _ in },
      directPaste: DirectPasteAccess(isTrusted: { false }, openSettings: { _ in })
    )
    let window = NSWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 640),
      styleMask: [.borderless], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    defer {
      window.contentViewController = nil
      window.contentView = nil
    }
    controller.view.layoutSubtreeIfNeeded()
    try require(!window.isVisible)

    func recorder() -> KeyboardShortcuts.RecorderCocoa? {
      findViews(KeyboardShortcuts.RecorderCocoa.self, in: controller.view).first
    }
    func loginSwitch() -> NSSwitch? {
      findViews(NSSwitch.self, in: controller.view).first { $0.accessibilityLabel() == "Launch at login" }
    }
    func postActive() {
      NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
    }

    try require(!settings.values.launchAtLogin && settings.loginNotice == nil)
    try require(loginSwitch()?.state == .off)

    // Unchanged status on activation does not rebuild the General tab.
    let initialRecorder = recorder()
    try require(initialRecorder != nil)
    postActive()
    try require(recorder() === initialRecorder)

    // System Settings transition to requiresApproval updates toggle, notice, and rebuilds General.
    currentStatus = .requiresApproval
    postActive()
    try require(settings.values.launchAtLogin)
    try require(settings.loginNotice == "Allow Orbit in System Settings under General → Login Items.")
    try require(loginSwitch()?.state == .on)
    let noticeShown = findViews(NSTextField.self, in: controller.view)
      .contains { $0.stringValue == "Allow Orbit in System Settings under General → Login Items." }
    try require(noticeShown)

    // Repeated activation with the same status does not rebuild again.
    let afterApprovalRecorder = recorder()
    try require(afterApprovalRecorder != nil && afterApprovalRecorder !== initialRecorder)
    postActive()
    try require(recorder() === afterApprovalRecorder)

    // Transition back to notRegistered clears the notice and turns the switch off.
    currentStatus = .notRegistered
    postActive()
    try require(!settings.values.launchAtLogin && settings.loginNotice == nil)
    try require(loginSwitch()?.state == .off)
    let noticeCleared = !findViews(NSTextField.self, in: controller.view)
      .contains { $0.stringValue == "Allow Orbit in System Settings under General → Login Items." }
    try require(noticeCleared)
  }

  static func quickSlotMiss() async throws {
    let folder = try makeTemporaryStoreDirectory("t89-slot")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    guard case .stored(let id) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("synthetic slot clip"))]),
      context: CaptureContext()
    ) else { throw Failure() }

    // Missing snapshot beeps (slot chord arrived before snapshot loaded or after failure).
    try require(OrbitApp.resolveQuickSlot(1, snapshot: nil, store: store) == .beep)

    let snapshot = try PinsPanelSnapshot(store: store, previous: nil)
    // Valid unpinned slot pastes.
    try require(OrbitApp.resolveQuickSlot(1, snapshot: snapshot, store: store) == .paste(id))
    // Empty slot stays silent.
    try require(OrbitApp.resolveQuickSlot(9, snapshot: snapshot, store: store) == .ignore)

    // Pinned item stays silent (not treated as an error).
    try store.pin(id)
    try require(OrbitApp.resolveQuickSlot(1, snapshot: snapshot, store: store) == .ignore)

    // Deleted item throws summary(id) and must beep rather than silently cancelling like a pin.
    try store.delete(id)
    try require(OrbitApp.resolveQuickSlot(1, snapshot: snapshot, store: store) == .beep)
  }
}
