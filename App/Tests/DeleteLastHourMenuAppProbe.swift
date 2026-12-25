import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// Delete Last Hour in the menu bar menu, and what Settings > History says about deleting.
///
/// Menu cases launch the real `OrbitApp` with every outside service replaced, then choose its real menu
/// items. `runClearAlert` receives the app's own alerts and answers them, so none is ever shown.
/// Settings cases lay out both hosts in windows that are never ordered in.
/// Generated text, a fixed clock, in-memory preferences and private pasteboards. Output is names only.
@main
@MainActor
enum DeleteLastHourMenuAppProbe {
  struct Failure: Error { let stage: String }
  nonisolated static let instant = Date(timeIntervalSince1970: 1_900_000_000)
  static func require(_ value: Bool, _ stage: String) throws { if !value { throw Failure(stage: stage) } }

  final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) {
      if let value { values[key] = value } else { values.removeValue(forKey: key) }
    }
    override func removeObject(forKey key: String) { set(nil, forKey: key) }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? Bool) ?? false }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? Int) ?? 0 }
    override func dictionaryRepresentation() -> [String: Any] { values }
  }
  final class Event: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?
    func resolve(_ value: Bool = true) {
      let pending: CheckedContinuation<Bool, Never>? = lock.withLock {
        guard result == nil else { return nil }
        result = value
        defer { waiter = nil }
        return waiter
      }
      pending?.resume(returning: value)
    }
    func value() async -> Bool {
      DispatchQueue.global().asyncAfter(deadline: .now() + 10) { self.resolve(false) }
      return await withCheckedContinuation { continuation in
        let ready: Bool? = lock.withLock { if result == nil { waiter = continuation }; return result }
        if let ready { continuation.resume(returning: ready) }
      }
    }
  }
  final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var reads: Int { lock.withLock { count } }
    func read() -> Date { lock.withLock { count += 1 }; return instant }
  }

  static func settings() -> AppSettings {
    let defaults = MemoryDefaults()
    for hasNotch in [true, false] { HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: hasNotch) }
    return AppSettings(defaults: defaults, shortcutName: KeyboardShortcuts.Name("delete-last-hour-" + UUID().uuidString))
  }

  // MARK: Menu

  static let seeds: [(String, [TimeInterval])] = [
    ("seedrecent", [-100]), ("seedcutoff", [-3_600]), ("seedrecopied", [-7_200, -30]),
    ("seedolder", [-3_601]), ("seedpinned", [-50]), ("seedfuture", [60]),
  ]
  static let all = Set(seeds.map(\.0)), hourGone: Set = ["seedolder", "seedpinned", "seedfuture"]

  static func ingest(_ token: String, at seconds: TimeInterval, to store: ClipStore) throws {
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text(body(token)))]),
      context: CaptureContext(frontmostAppBundleID: nil, now: instant.addingTimeInterval(seconds)))
    if token == "seedpinned", case .stored(let id) = outcome { try store.pin(id) }
  }
  /// Long enough to be a file of its own.
  static func body(_ token: String) -> String { String(repeating: token + " ", count: 1_500) }
  static func found(_ store: ClipStore) throws -> Set<String> {
    Set(try (Array(all) + ["latercopy"]).filter {
      let hits = try store.search($0, in: .text)
      return !hits.pins.isEmpty || !hits.unpinned.items.isEmpty
    })
  }

  @MainActor
  final class Rig {
    let directory: URL, app: OrbitApp, clock = Clock(), board = NSPasteboard.withUniqueName()
    private(set) var store: ClipStore!, capture: CaptureService!
    var alerts: [NSAlert] = [], answers: [NSApplication.ModalResponse] = []
    var onAlert: () throws -> Void = {}
    var alertFailure: (any Error)?, problems = 0
    var menu: NSMenu { app.statusMenu }

    /// `unavailable`: the first open fails, then Try Again in the menu succeeds.
    init(unavailable: Bool = false) throws {
      let directory = try makeTemporaryStoreDirectory("delete-last-hour-menu")
      self.directory = directory
      do {
        let seeded = try ClipStore(directory: directory)
        for (token, times) in seeds { for seconds in times { try ingest(token, at: seconds, to: seeded) } }
      }
      let clock = self.clock, board = self.board, settings = DeleteLastHourMenuAppProbe.settings()
      var environment = LaunchEnvironment()
      environment.makeStatusItem = { nil }
      environment.makeSettings = { settings }
      environment.ordinaryStore = directory
      environment.openBenchStore = { nil }
      environment.isBenchLaunch = { false }
      environment.makeCapture = { store, _ in CaptureService(store: store, defaults: MemoryDefaults(), pasteboard: board) }
      environment.makeDrops = { store in
        DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] }, screenForPoint: { _ in nil },
                              isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
      }
      environment.startDrops = { _ in }
      environment.registerHotkey = { _ in }
      environment.requestAccessibility = {}
      environment.dismissAccessibilityWelcome = {}
      environment.explainUnavailable = { _ in false }
      environment.now = { clock.read() }
      var opened: ClipStore?, started: CaptureService?
      var refuseOpen = unavailable
      environment.openStore = {
        if refuseOpen { throw Failure(stage: "synthetic") }
        opened = try ClipStore(directory: $0, settings: $1)
        return opened!
      }
      environment.startCapture = { started = $0 }  // Never polls.
      var answer: ((NSAlert) -> NSApplication.ModalResponse)?
      environment.runClearAlert = { answer?($0) ?? .alertSecondButtonReturn }
      app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
      app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
      if unavailable {
        app.menuNeedsUpdate(app.statusMenu); app.statusMenu.update()
        for command in ClearCommand.allCases {
          guard let item = app.statusMenu.item(withTitle: command.menuTitle) else { throw Failure(stage: "\(command.rawValue)-missing") }
          try require(item.isHidden && !item.isEnabled, "offered-without-history")
        }
        refuseOpen = false
        app.statusMenu.performActionForItem(at: app.statusMenu.indexOfItem(withTitle: "Try Again"))
      }
      guard let opened, let started else { throw Failure(stage: "launch") }
      store = opened; capture = started
      answer = { [unowned self] alert in
        alerts.append(alert)
        do { try onAlert() } catch { alertFailure = error }
        if answers.isEmpty { problems += 1; return .alertSecondButtonReturn }
        return answers.removeFirst()
      }
      try require(try found(store) == all, "seeds")
    }

    func item(_ command: ClearCommand) throws -> NSMenuItem {
      guard let item = menu.item(withTitle: command.menuTitle) else { throw Failure(stage: "\(command.rawValue)-missing") }
      return item
    }
    func choose(_ command: ClearCommand) throws { menu.performActionForItem(at: menu.index(of: try item(command))) }
    /// Runs the action even if the item is disabled.
    func force(_ command: ClearCommand) throws { let item = try item(command); NSApp.sendAction(item.action!, to: item.target, from: item) }
    /// What opening the menu does: the delegate updates it, then AppKit validates its items.
    func enabled(_ commands: [ClearCommand] = ClearCommand.allCases) throws -> [Bool] {
      app.menuNeedsUpdate(menu); menu.update()
      return try commands.map { try item($0).isEnabled }
    }
    /// Waits for everything queued on the shared queue and its main-thread callbacks.
    func settle() async throws {
      let event = Event()
      capture.workQueue.async { DispatchQueue.main.async { event.resolve() } }
      try require(await event.value(), "settle")
      if let alertFailure { throw alertFailure }
      try require(problems == 0 && answers.isEmpty, "unexpected-alert-count")
    }
    func close() {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.appendingPathComponent("blobs").path)
      board.releaseGlobally()
      try? FileManager.default.removeItem(at: directory)
    }
  }
  static var keep: [Rig] = []
  static func withRig(unavailable: Bool = false, _ body: (Rig) async throws -> Void) async throws {
    let rig = try Rig(unavailable: unavailable)
    keep.append(rig)
    defer { rig.close() }
    try await body(rig)
    try require(NSApp.windows.allSatisfy { !$0.isVisible } && NSApp.modalWindow == nil, "window-shown")
  }

  static func placement() async throws {
    try await withRig { rig in
      let items = [ClearCommand.deleteLastHour, .clearHistory, .clearAll], menu = rig.menu
      let first = menu.index(of: try rig.item(items[0]))
      try require(menu.items[first - 1].isSeparatorItem && menu.items[first + 3].isSeparatorItem, "group")
      for (offset, command) in items.enumerated() {
        let item = menu.items[first + offset]
        try require(item.title == command.menuTitle && item.target === rig.app && item.action != nil, "order")
        try require(item.keyEquivalent.isEmpty && !item.isHidden, "shortcut-or-hidden")
      }
      try require(Set(items.map { menu.items[menu.indexOfItem(withTitle: $0.menuTitle)].action }).count == 3, "shared-action")
      try require(try rig.enabled() == [true, true, true], "disabled")
      try require(menu.items.last?.action == #selector(NSApplication.terminate(_:)), "quit-moved")
    }
  }

  static func unavailable() async throws {
    try await withRig(unavailable: true) { rig in
      try require(try rig.enabled() == [true, true, true], "disabled-after-recovery")
      try require(try ClearCommand.allCases.allSatisfy { !(try rig.item($0)).isHidden }, "hidden-after-recovery")
    }
  }

  /// The app's own prompt, unshown: what it says, no Return default, Escape cancels, and Cancel does nothing.
  static func cancel(_ command: ClearCommand) async throws {
    try await withRig { rig in
      rig.answers = [.alertSecondButtonReturn]
      try rig.choose(command)
      try await rig.settle()
      let prompt = command.confirmation
      guard rig.alerts.count == 1, let alert = rig.alerts.first, alert.buttons.count == 2 else { throw Failure(stage: "prompt") }
      try require(alert.messageText == prompt.title && alert.informativeText == prompt.message, "text")
      try require(alert.buttons.map(\.title) == [prompt.confirmButtonTitle, prompt.cancelButtonTitle], "buttons")
      try require(alert.buttons.map(\.keyEquivalent) == ["", "\u{1b}"] && alert.buttons[0].hasDestructiveAction, "keys")
      try require(alert.window.defaultButtonCell == nil, "return-default")
      try require(alert.buttons.allSatisfy { $0.accessibilityLabel() == $0.title || $0.accessibilityTitle() == $0.title }, "button-names")
      try require(try found(rig.store) == all && rig.clock.reads == 0, "cancel-effect")
      try require(try rig.enabled([command]) == [true], "not-restored")
    }
  }

  /// While one prompt is open, no command opens another or runs.
  static func reentry() async throws {
    try await withRig { rig in
      rig.answers = [.alertSecondButtonReturn]
      rig.onAlert = {
        guard rig.alerts.count == 1 else { return }
        try require(try rig.enabled() == [false, false, false], "enabled-during-prompt")
        for command in ClearCommand.allCases { try rig.force(command) }
      }
      try rig.choose(.deleteLastHour)
      try await rig.settle()
      try require(rig.alerts.count == 1 && rig.clock.reads == 0, "nested-prompt")
      try require(try found(rig.store) == all && rig.enabled() == [true, true, true], "after")
    }
  }

  static func confirmed() async throws {
    try await withRig { rig in
      let hold = DispatchSemaphore(value: 0), copies = rig.board.changeCount
      defer { hold.signal() }
      rig.capture.workQueue.async { _ = hold.wait(timeout: .now() + 30) }
      rig.answers = [.alertFirstButtonReturn]
      rig.onAlert = { try require(rig.clock.reads == 0, "clock-before-yes") }
      try rig.choose(.deleteLastHour)
      // The choice returned while the queue is held, so nothing ran on the main thread.
      try require(rig.alerts.count == 1 && rig.clock.reads == 1 && (try found(rig.store)) == all, "ran-on-main")
      try require(try rig.enabled() == [false, false, false], "enabled-while-busy")
      for command in ClearCommand.allCases { try rig.force(command) }
      try require(rig.alerts.count == 1 && rig.clock.reads == 1, "second-dispatch")
      hold.signal()
      try await rig.settle()
      try require(try found(rig.store) == hourGone && (try rig.store.pins(.text)).count == 1, "scope")
      try require(rig.clock.reads == 1 && rig.alerts.count == 1 && rig.board.changeCount == copies, "side-effect")
      try require(try rig.enabled() == [true, true, true], "not-restored")

      rig.board.clearContents()
      rig.board.setString(body("latercopy"), forType: .string)
      rig.capture.submit(PolledCapture(changeCount: rig.board.changeCount,
        context: CaptureContext(frontmostAppBundleID: nil, now: instant.addingTimeInterval(5))))
      await rig.capture.drain()
      try await rig.settle()
      try require(try found(ClipStore(directory: rig.directory)) == hourGone.union(["latercopy"]), "later-copy-or-reopen")
    }
  }

  static func existing(_ command: ClearCommand, left: Set<String>) async throws {
    try await withRig { rig in
      let hold = DispatchSemaphore(value: 0), existing = [ClearCommand.clearHistory, .clearAll]
      defer { hold.signal() }
      rig.capture.workQueue.async { _ = hold.wait(timeout: .now() + 30) }
      rig.answers = [.alertFirstButtonReturn]
      try rig.choose(command)
      let busy = try rig.enabled(existing)
      for other in existing { try rig.force(other) }
      hold.signal()
      try await rig.settle()
      try require(rig.alerts.count == 1 && rig.clock.reads == 0, "alerts-or-clock")
      try require(busy == [false, false], "enabled-while-busy")
      try require(try rig.enabled(existing) == [true, true], "not-restored")
      try require(try found(ClipStore(directory: rig.directory)) == left, "scope")
    }
  }

  /// The rows are gone but their files can't be removed. The app refreshes, then reports it once.
  static func failure() async throws {
    try await withRig { rig in
      try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rig.directory.appendingPathComponent("blobs").path)
      // A waiting Return is dropped by the app's refresh, which shows the refresh came first.
      rig.capture.gate.captureStarted()
      try require(rig.capture.gate.returnPressed(userHasMoved: false, activate: {}) == .waiting, "gate")
      rig.answers = [.alertFirstButtonReturn, .alertFirstButtonReturn]
      rig.onAlert = {
        if rig.alerts.count == 1 { try require(rig.capture.gate.isWaiting, "refreshed-before-yes") }
        else { try require(!rig.capture.gate.isWaiting && (try found(rig.store)) == hourGone, "error-before-refresh") }
      }
      try rig.choose(.deleteLastHour)
      try await rig.settle()
      try require(rig.alerts.count == 2 && rig.alerts[1].messageText == ClearCommand.deleteLastHour.failureTitle, "error-alert")
      try require(rig.alerts[1].buttons.map(\.title) == ["OK"] && rig.clock.reads == 1, "error-buttons")
      try require(try rig.enabled() == [true, true, true], "not-restored")
    }
  }

  // MARK: Settings

  static func descendants<T: NSView>(_ type: T.Type, of view: NSView) -> [T] {
    view.subviews.flatMap { (($0 as? T).map { [$0] } ?? []) + descendants(type, of: $0) }
  }
  /// Every view stays inside its parent, siblings don't overlap, and no control is clipped.
  static func checkLayout(_ view: NSView) throws {
    for (index, child) in view.subviews.enumerated() {
      try require(view.bounds.insetBy(dx: -0.5, dy: -0.5).contains(child.frame), "outside-parent")
      for other in view.subviews.dropFirst(index + 1).map({ $0.frame.intersection(child.frame) }) {
        try require(other.width <= 0.5 || other.height <= 0.5, "overlap")
      }
      guard let control = child as? NSControl else { try checkLayout(child); continue }
      let fit = control.sizeThatFits(NSSize(width: control.frame.width, height: .greatestFiniteMagnitude))
      try require(control.frame.width + 1 >= fit.width && control.frame.height + 1 >= fit.height, "clipped")
    }
  }
  static func window(_ controller: NSViewController, _ size: NSSize) -> NSWindow {
    let window = NSWindow(contentViewController: controller)
    window.styleMask = .borderless
    window.isReleasedWhenClosed = false
    window.setFrame(NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size), display: false)
    controller.view.layoutSubtreeIfNeeded()
    return window
  }

  static func history(_ view: NSView, in window: NSWindow, settings: AppSettings) throws {
    guard let document = descendants(NSScrollView.self, of: view).first?.documentView else { throw Failure(stage: "no-history-tab") }
    let labels = descendants(NSTextField.self, of: document), text = labels.map(\.stringValue).joined(separator: "\n")
    let expected = [
      "Clips to keep, without pinned (100 to 100,000)", "Space on disk in MB (100 or more)", "Expire older unpinned items", "Clear all history when quitting",
      "Exclude clipboard history from Time Machine",  // Labels that must not change.
      "in the hour before you confirm", "copied again in that hour is deleted entirely", "Pinned clips stay",
      "Clear History deletes every unpinned clip", "Clear All also deletes pinned clips",
      "The current clipboard, original files and exports stay",
      "including pinned clips", "when you first ask to quit", "applies to the next quit",
    ]
    for (index, phrase) in expected.enumerated() { try require(text.contains(phrase), "text-\(index)") }
    for word in ["erase", "wipe", "shred", "unrecoverable"] { try require(!text.lowercased().contains(word), "claims-erasure") }
    for label in labels where !label.isEditable && !label.stringValue.isEmpty {
      try require(label.accessibilityValue() == label.stringValue || label.accessibilityLabel() == label.stringValue, "spoken-text")
    }
    for card in document.subviews { try checkLayout(card) }

    for (name, value) in [("Expire older unpinned items", false), ("Clear all history when quitting", false),
                          ("Exclude clipboard history from Time Machine", true)] {
      guard let toggle = descendants(NSSwitch.self, of: document).first(where: { $0.accessibilityLabel() == name }) else { throw Failure(stage: "switch-name") }
      try require((toggle.state == .on) == value, "default-changed")
      try require(!toggle.refusesFirstResponder && window.makeFirstResponder(toggle), "switch-focus")
    }
    for name in ["Clips to keep, without pinned (100 to 100,000)", "Space on disk in MB (100 or more)"] {
      try require(labels.contains { $0.isEditable && $0.accessibilityLabel() == name }, "field-name")
    }
    let before = settings.values
    for on in [true, false] {
      let toggle = descendants(NSSwitch.self, of: document).first { $0.accessibilityLabel() == "Clear all history when quitting" }!
      toggle.performClick(nil)
      var expected = before
      expected.clearOnQuit = on
      try require(settings.values == expected, "toggle")
    }
    window.makeFirstResponder(nil)
  }

  static func standaloneSettings(_ size: NSSize) throws {
    OrbitSettingsViewController.lastSelectedTab = .history
    let settings = settings()
    let controller = OrbitSettingsViewController(settings: settings, onRevealFolder: { _ in },
                                                 directPaste: .init(isTrusted: { false }, openSettings: { _ in }))
    let window = window(controller, size)
    defer { window.close() }
    try history(controller.view, in: window, settings: settings)
    try require(!window.isVisible, "window-shown")
  }
  static func librarySettings(_ size: NSSize) throws {
    OrbitSettingsViewController.lastSelectedTab = .history
    let directory = try makeTemporaryStoreDirectory("delete-last-hour-settings")
    defer { try? FileManager.default.removeItem(at: directory) }
    let settings = settings()
    let model = LibraryViewModel(store: try ClipStore(directory: directory), settings: settings, initialSection: .settings,
                                 onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    let controller = OrbitLibraryViewController(model: model)
    let window = window(controller, size)
    defer { controller.teardown(); model.teardown(); window.close() }
    guard let embedded = controller.children.compactMap({ $0 as? OrbitSettingsViewController }).first else { throw Failure(stage: "not-embedded") }
    embedded.view.layoutSubtreeIfNeeded()
    try history(embedded.view, in: window, settings: settings)
    try require(!window.isVisible, "window-shown")
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var passed = 0, failed = 0
    func check(_ name: String, _ body: () async throws -> Void) async {
      do { try await body(); passed += 1; print("ok \(name)") }
      catch { failed += 1; print("FAIL \(name) stage=\((error as? Failure)?.stage ?? "unexpected-\(type(of: error))")") }
    }
    await check("menu existing clearHistory") { try await existing(.clearHistory, left: ["seedpinned"]) }
    await check("menu existing clearAll") { try await existing(.clearAll, left: []) }
    for command in ClearCommand.allCases { await check("menu cancel \(command.rawValue)") { try await cancel(command) } }
    await check("menu placement", placement)
    await check("menu historyUnavailable", unavailable)
    await check("menu reentry", reentry)
    await check("menu confirmed", confirmed)
    await check("menu failureAfterDelete", failure)
    for size in [NSSize(width: 540, height: 420), NSSize(width: 640, height: 560), NSSize(width: 820, height: 640)] {
      await check("settings standalone \(Int(size.width))") { try standaloneSettings(size) }
    }
    for size in [LibraryWindow.minimumContentSize, LibraryWindow.targetContentSize] {
      await check("settings library \(Int(size.width))") { try librarySettings(size) }
    }
    print("COMPLETE cases=\(passed + failed) passed=\(passed) failed=\(failed)")
    if failed != 0 { exit(1) }
  }
}
