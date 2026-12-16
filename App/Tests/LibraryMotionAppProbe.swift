import AppKit
import ClipCore
import ClipCoreTestSupport

/// Library motion (T85a), offscreen with synthetic clips:
/// - a copy that flashes a check raises no toast; one that doesn't gets a short toast;
/// - a pin toast leaves after about 1.5 s, not 5 s;
/// - the toast body does not take clicks;
/// - the feed staggers rows only when they are scrolled into view or added by load more:
///   not on the first page, not on a search or a reload;
/// - OrbitMotion replaces its own in-flight animation keys.
@main
@MainActor
enum LibraryMotionAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verify()
      print("Library motion: copy flash without toast, short toast hold, click-through toast, scroll/load-more stagger only and key replacement passed.")
    } catch {
      print("Library motion probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, within ms: Int = 2_000, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .milliseconds(ms)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("library-motion-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-library-motion-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)

    for index in 0..<130 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text("Synthetic clip number \(index)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app\(index % 3)",
                                now: Date(timeIntervalSince1970: 1_765_300_000 + Double(index) * 60)))
    }
    try await store.drainBackgroundWork()

    let controller = LibraryWindow()
    controller.show(
      store: store, settings: settings,
      onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly, notice: nil)) },
      onStoreMutated: {}, onOpenSettings: {})
    defer { controller.close() }
    guard let window = controller.activeWindow, let model = controller.activeModel else {
      throw Failure(description: "Library did not open")
    }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000)) // never on the owner's screen
    window.setContentSize(NSSize(width: 1340, height: 820))
    try await eventually("Library did not load", within: 4_000) { model.items.count == 50 }
    window.contentView?.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(100))

    let reduce = OrbitMotion.reduceMotion

    // 1. First page: nothing on screen staggers.
    for row in 0..<8 {
      try require(!controller.probeRowIsStaggering(row), "Row \(row) staggered on the first page")
    }

    // 2. Copy: a flashed copy raises no toast; a plain copy gets the short one.
    let first = model.items[0]
    var flashed = 0
    model.copy(first) { flashed += 1 }
    try await Task.sleep(for: .milliseconds(100))
    try require(flashed == 1, "The flash did not run")
    try require(model.statusBanner == nil, "A flashed copy still raised a toast")
    model.copy(first)
    try await eventually("A plain copy raised no toast") { model.statusBanner != nil }
    try await eventually("The plain copy toast outlived 2.5 s", within: 2_500) { model.statusBanner == nil }

    // 3. Pin toast: present at 1.2 s, gone by 2.2 s. Body does not take clicks.
    model.togglePin(model.items[3])
    try await eventually("No pin toast") { model.statusBanner != nil }
    window.contentView?.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(100))
    if let takes = controller.probeToastBodyTakesClicks {
      try require(!takes, "The toast body took a click")
    }
    try await Task.sleep(for: .milliseconds(1_100))
    try require(model.statusBanner != nil, "The pin toast left before 1.2 s")
    try await eventually("The pin toast outlived 2.2 s", within: 1_100) { model.statusBanner == nil }

    // 4. Reload and search never stagger what is on screen.
    controller.probeReloadFeed()
    try await Task.sleep(for: .milliseconds(50))
    for row in 0..<8 { try require(!controller.probeRowIsStaggering(row), "Row \(row) staggered on reload") }

    // 5. Scrolling to rows never seen staggers them (not under Reduce Motion).
    controller.probeScrollFeed(toRow: 40)
    try await Task.sleep(for: .milliseconds(60))
    let staggering = (30...49).filter { controller.probeRowIsStaggering($0) }.count
    if reduce {
      try require(staggering == 0, "Rows staggered under Reduce Motion")
    } else {
      try require(staggering >= 1, "Rows scrolled into view did not stagger")
      try require(staggering <= OrbitMotion.staggerMaxBurst, "A burst staggered \(staggering) rows (max \(OrbitMotion.staggerMaxBurst))")
    }
    // Scrolling back to rows already seen does not stagger them again.
    try await Task.sleep(for: .milliseconds(400))
    controller.probeScrollFeed(toRow: 0)
    try await Task.sleep(for: .milliseconds(60))
    for row in 0..<8 { try require(!controller.probeRowIsStaggering(row), "A seen row \(row) staggered again") }

    // 6. Load more: the rows it adds stagger in.
    controller.probeScrollFeed(toRow: model.items.count) // the load-more row
    model.loadMore()
    try await eventually("Load more did not add rows", within: 3_000) { model.items.count > 50 }
    try await Task.sleep(for: .milliseconds(60))
    let added = (50..<min(model.items.count, 60)).filter { controller.probeRowIsStaggering($0) }.count
    if reduce {
      try require(added == 0, "Load-more rows staggered under Reduce Motion")
    } else {
      try require(added >= 1 && added <= OrbitMotion.staggerMaxBurst, "Load-more rows staggered: \(added)")
    }

    // 7. A search resets the feed without a stagger.
    model.updateQuery("number 1")
    try await eventually("Search did not settle", within: 3_000) { !model.isLoadingPage && model.items.count != 100 }
    try await Task.sleep(for: .milliseconds(80))
    for row in 0..<6 { try require(!controller.probeRowIsStaggering(row), "Row \(row) staggered on search") }

    // 8. OrbitMotion replaces its own keys.
    let layer = CALayer()
    layer.bounds = CGRect(x: 0, y: 0, width: 40, height: 20)
    OrbitMotion.animateScale(layer, to: 0.9, duration: 0.3)
    let firstAnim = layer.animation(forKey: "orbit.scale")
    OrbitMotion.animateScale(layer, to: 1, duration: 0.3)
    if !reduce {
      try require(firstAnim != nil && layer.animation(forKey: "orbit.scale") !== firstAnim, "animateScale did not replace its in-flight key")
    }
    OrbitMotion.animateEntrance(layer, fromOffsetY: 6)
    let enter = layer.animation(forKey: "orbit.enter.opacity")
    OrbitMotion.animateEntrance(layer, fromOffsetY: 6)
    try require(enter != nil && layer.animation(forKey: "orbit.enter.opacity") !== enter, "animateEntrance did not replace its key")
  }
}
