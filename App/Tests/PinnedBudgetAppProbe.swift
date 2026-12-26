import AppKit
import ClipCore
import ClipCoreTestSupport

/// Pinned clips fill the disk budget: Settings says so, and a new copy still stays.
/// Synthetic data, a private pasteboard, own store and defaults.
@main @MainActor
enum PinnedBudgetAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
  static func all(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(all) }

  static func run() async throws {
    let suite = "orbit-pinned-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let board = NSPasteboard.withUniqueName(), store = try ClipStore(directory: makeTemporaryStoreDirectory("pinned"))
    let settings = AppSettings(defaults: defaults), hover = HoverInteraction(onLeave: {}), page = SettingsWindow()
    settings.connect(store: store, hover: hover)
    // 24 pins of 3.9 MB: more than nine tenths of 100 MB, the lowest budget in Settings.
    var pins: [ItemID] = []
    for n in 0..<24 {
      let parts = (0..<4).map { ("com.example.big.\($0)", Provider.bytes(Synthetic.bytes(count: 975_000, seed: UInt64(n * 10 + $0)))) }
      let snapshot = RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("synthetic pin \(n)"))] + parts)
      if let id = try store.ingest(snapshot, context: CaptureContext(now: Date(timeIntervalSinceNow: Double(n - 100)))).savedID {
        try store.pin(id)
        pins.append(id)
      }
    }
    let capture = CaptureService(store: store, captureCurrentOnStart: true, defaults: defaults, pasteboard: board)
    capture.start()
    OrbitSettingsViewController.lastSelectedTab = .history
    page.prepareWindow(settings: settings)
    guard let window = page.window, let controller = window.contentViewController as? OrbitSettingsViewController else {
      return check(false, "setup: no Settings page")
    }
    window.setFrameOrigin(NSPoint(x: -5_000, y: -5_000))
    window.setContentSize(NSSize(width: 640, height: 560))
    func line() -> NSTextField? {
      all(controller.view).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("Pinned clips fill the allowed space on disk.") }
    }
    /// The line, once Settings had time to ask.
    func notice() async -> NSTextField? {
      controller.refresh()
      await pause(1)
      window.layoutIfNeeded()
      return line()
    }
    let quiet = await notice()
    check(pins.count == 24 && quiet == nil, "control: far below the budget, Settings says nothing", "\(pins.count) pins")

    settings.values.diskBudgetMB = 100
    await pause(3); await capture.drain()
    controller.refresh()
    check(line() == nil, "the page doesn't wait for the answer")
    let row = await notice()
    check(row != nil, "pins fill the budget: Settings says so")
    if let row {
      let needs = row.sizeThatFits(NSSize(width: row.frame.width, height: .greatestFiniteMagnitude)).height
      check(row.frame.height >= needs.rounded(.down) && !row.isHiddenOrHasHiddenAncestor, "…and all of it can be read", "\(row.frame.height) of \(needs)")
    }
    for n in 0..<3 {
      board.clearContents(); board.setString("synthetic copy \(n)", forType: .string)
      capture.captureNow(); await capture.drain(); await pause(0.05); await capture.drain()
    }
    let clips = try store.page(.text, limit: 200).items
    check(clips.filter { !$0.isPinned }.count == 3 && clips.filter(\.isPinned).count == 24, "three new copies stay, and so do the pins", "\(clips.count) clips")

    for id in pins.prefix(4) { try store.unpin(id) }
    let after = await notice()
    check(after == nil, "after unpinning some, Settings says nothing again")
    window.close(); capture.stop(); board.releaseGlobally(); defaults.removePersistentDomain(forName: suite)
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try await run() } catch { print("STOPPED \(type(of: error))"); exit(2) }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}

private extension IngestOutcome {
  var savedID: ItemID? { if case .stored(let id) = self { id } else { nil } }
}
