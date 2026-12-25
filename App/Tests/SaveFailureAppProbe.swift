import AppKit
import ClipCore
import ClipCoreTestSupport

/// A copy or drop that can't be saved says so. Runs the launched app on a disposable store and a
/// private pasteboard, with a full disk and an unexpected error injected, and a real permission error:
/// - the status item and the menu name the cause, and the drop card shows its own message;
/// - nothing partial is stored, the lost copy is never retried, and repeated failures open nothing;
/// - the next copy or drop that is saved clears the state.
@main
@MainActor
enum SaveFailureAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  /// The error the next saves throw, read on the capture and drop queues.
  final class Fault: @unchecked Sendable {
    private let lock = NSLock()
    private var error: (any Error)?
    func set(_ error: (any Error)?) { lock.withLock { self.error = error } }
    func check() throws { if let error = lock.withLock({ error }) { throw error } }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await verify()
      print("Save failures: cause shown for copies and drops, nothing partial, no retry, no pop-ups, cleared by the next save passed.")
    } catch {
      print("Save failure probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  static let geometry = NotchGeometry(screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), menuBarHeight: 37, notchWidth: 200)
  /// Over 4 KB, so it is written to the blobs folder.
  static let longText = String(repeating: "Synthetic long text. ", count: 600)

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("save-failure")
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "save-failure-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    HoverPreferences(defaults: defaults).setEnabled(false, hasNotch: true)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let fault = Fault()
    var explained = 0
    var capture: CaptureService?
    var drops: DropToNotchController?
    var dragCount = 0
    var environment = LaunchEnvironment()
    environment.makeStatusItem = { nil }
    environment.makeSettings = { AppSettings(defaults: defaults) }
    environment.ordinaryStore = folder
    environment.openBenchStore = { nil }
    environment.isBenchLaunch = { false }
    environment.makeCapture = { store, current in
      CaptureService(store: store, captureCurrentOnStart: current, defaults: defaults, pasteboard: pasteboard,
                     beforeIngest: { try fault.check() })
    }
    environment.startCapture = { capture = $0; $0.start() }
    environment.makeDrops = { store in
      DropToNotchController(
        store: store, dragChangeCount: { dragCount }, dragAdvertisedTypes: { [PasteboardTypes.plainText] },
        screenForPoint: { _ in .init(geometry: geometry, hasPhysicalNotch: true) }, isMouseButtonDown: { true },
        savedDismissDuration: 30, rejectedDismissDuration: 30, watchdogInterval: 0,
        ingest: { try fault.check(); return try $0.ingest($1, context: $2) })
    }
    environment.startDrops = { drops = $0 }
    environment.registerHotkey = { _ in }
    environment.requestAccessibility = {}
    environment.explainUnavailable = { _ in explained += 1; return false }
    let app = OrbitApp(environment: environment, performPaste: { _, _, _, _ in })
    app.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
    defer { capture?.stop(); drops?.stop() }
    guard let capture, let drops else { throw Failure(description: "Capture and drops did not start") }
    let store = try ClipStore(directory: folder)
    let menu = app.statusMenu

    func titles() throws -> [String] {
      try Panel.allCases.flatMap { try store.page($0, limit: 20).items.map(\.title) }
    }
    /// Files a save would leave behind: blobs, including unfinished ones.
    func blobs() throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("blobs").path)
    }
    func copy(_ text: String) {
      pasteboard.clearContents()
      pasteboard.setString(text, forType: .string)
      capture.captureNow()
    }
    func checkShown(_ line: String, label: String) throws {
      try require(app.indicator.image?.accessibilityDescription == label, "\(line): the status item says \(app.indicator.image?.accessibilityDescription ?? "nothing")")
      try require(app.indicator.toolTip == line, "\(line): wrong tooltip")
      app.menuNeedsUpdate(menu)
      let visible = menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.map(\.title)
      try require(visible.first == line && !visible.contains("Try Again") && visible.contains("Clear History…"),
                  "\(line): unexpected menu \(visible)")
    }
    func checkClear(_ step: String) throws {
      try require(app.indicator.problem == nil && app.indicator.image?.accessibilityDescription == "Soltro", "\(step): the problem is still shown")
      try require(menu.items.first?.isHidden == true, "\(step): the problem line is still in the menu")
    }
    try checkClear("Launch")
    // The first poll can be the launch capture of an empty pasteboard; let it finish.
    try await Task.sleep(for: .milliseconds(100))

    let blobFolder = folder.appendingPathComponent("blobs")
    func setWritable(_ writable: Bool) throws {
      try FileManager.default.setAttributes([.posixPermissions: writable ? 0o700 : 0o500], ofItemAtPath: blobFolder.path)
    }
    defer { try? setWritable(true) }
    let cases: [(StorageFailure, String, () throws -> Void, () throws -> Void)] = [
      (.diskFull, "disk full", { fault.set(POSIXError(.ENOSPC)) }, { fault.set(nil) }),
      (.noPermission, "no permission", { try setWritable(false) }, { try setWritable(true) }),
      (.other, "unexpected error", { fault.set(POSIXError(.EIO)) }, { fault.set(nil) }),
    ]
    let cardTexts: [StorageFailure: String] = [
      .diskFull: "The disk is full", .noPermission: "No permission to write history", .other: "Unexpected error. Try again",
    ]

    // MARK: Copies
    var saved: [String] = []
    for (failure, reason, inject, repair) in cases {
      let windows = NSApp.windows.count
      try inject()
      for attempt in 1...3 {
        copy("\(reason) copy \(attempt) " + longText)
        try await eventually("No state after a copy failed: \(reason)") { app.indicator.problem == .notSaved(.copy, failure) }
        await capture.drain()
      }
      try checkShown("Last copy wasn’t saved: \(reason)", label: "Soltro (Last Copy Not Saved)")
      try require(NSApp.windows.count == windows && explained == 0, "\(reason): a failed copy opened a window")
      try require(try titles().count == saved.count, "\(reason): a failed copy left a row")
      try require(try blobs().filter { !$0.hasPrefix(".") }.count == 0 && blobs().count == 0, "\(reason): a failed copy left a file")

      // The cause is gone, but the lost copy isn't saved later.
      try repair()
      try await Task.sleep(for: .milliseconds(700))
      await capture.drain()
      try require(try titles().count == saved.count, "\(reason): the lost copy was retried")
      try checkShown("Last copy wasn’t saved: \(reason)", label: "Soltro (Last Copy Not Saved)")

      let good = "Good copy after \(reason)"
      copy(good)
      try await eventually("\(reason): the next good copy did not clear the state") { app.indicator.problem == nil }
      saved.append(good)
      try checkClear("Good copy after \(reason)")
      try require(Set(try titles()) == Set(saved), "\(reason): unexpected history \(try titles().count) rows")
    }

    // MARK: Drops
    func drop(_ text: String) throws {
      dragCount += 1
      drops.handleDragMoved(at: NSPoint(x: geometry.notchRect.midX, y: geometry.notchRect.minY - 12))
      try require(drops.cardPanel != nil, "No drop card")
      try require(drops.handleDrop(snapshot: RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text(text))])), "The drop was refused")
    }
    for (failure, reason, inject, repair) in cases {
      try inject()
      try drop("\(reason) drop " + longText)
      try await eventually("\(reason): the drop did not fail") { drops.state == .rejected(.saveFailed(failure)) }
      guard let card = drops.cardPanel?.cardView else { throw Failure(description: "No card after a failed drop") }
      try require(card.titleText == "Couldn't save drop" && card.subtitleText == cardTexts[failure],
                  "\(reason): the card says \(card.titleText) / \(card.subtitleText)")
      try checkShown("Last drop wasn’t saved: \(reason)", label: "Soltro (Last Drop Not Saved)")
      try require(try titles().count == saved.count && blobs().isEmpty, "\(reason): a failed drop left something")
      drops.cancel()
      try repair()
      let good = "Good drop after \(reason)"
      try drop(good)
      try await eventually("\(reason): the next good drop did not clear the state") { app.indicator.problem == nil }
      saved.append(good)
      try checkClear("Good drop after \(reason)")
      drops.cancel()
    }
    try require(Set(try titles()) == Set(saved), "Unexpected history after the drops")

    // Paused says what Orbit is doing now; the menu still has the line about the failed save.
    app.indicator.problem = .notSaved(.copy, .diskFull)
    app.indicator.isPaused = true
    try require(app.indicator.image?.accessibilityDescription == "Soltro (Paused)" && menu.items.first?.isHidden == false,
                "Paused and a failed save hide each other")
    app.indicator.isPaused = false
    try checkShown("Last copy wasn’t saved: disk full", label: "Soltro (Last Copy Not Saved)")
  }
}
