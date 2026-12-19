import AppKit
import ClipCore
import ClipCoreTestSupport
import Darwin
import QuartzCore

/// What each surface leaves behind after it closes: the panels (with scrolling), the side
/// preview (text and image items) and the Library window. Windows really draw (accessory
/// policy, nearly transparent), because retained renditions only appear after drawing.
///
/// Each surface is measured on its first open (catching one-time framework/backing-store bloat
/// such as drawn panel surfaces or SwiftUI graphs) and across three repeated open/close cycles
/// (catching per-open leaks such as unpurged RIP image caches or retained controllers).
/// Synthetic content only; prints sizes, never content.
@main
@MainActor
enum MemoryRetentionAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// First-open budget (includes macOS first-time AppKit/CoreText/ImageIO/CoreUI warm-up).
  /// `PanelSurface.draw(_:)` previously left +27.3 MiB; SwiftUI Library previously left +34.7 MiB.
  static let maxFirstOpenMiB = 22.0
  /// Repeated-cycle (+3 opens) budget: catches per-open leaks and RIP cache growth.
  /// SwiftUI Library previously grew +13.5 MiB across +3 opens.
  static let maxRepeatedGrowthMiB = 10.0

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    do {
      try await measure()
    } catch {
      print("Memory retention probe failed: \(error)")
      exit(1)
    }
  }

  static func measure() async throws {
    let folder = try makeTemporaryStoreDirectory("memory-retention-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let apps = ["com.apple.finder", "com.apple.Safari", "com.apple.TextEdit", "com.apple.Terminal", "com.apple.Notes"]
    for index in 1...300 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText,
                                                .text("Synthetic row \(index) " + String(repeating: "words ", count: index % 40)))]),
        context: CaptureContext(frontmostAppBundleID: apps[index % apps.count],
                                now: Date(timeIntervalSince1970: Double(index))))
    }
    var imageIDs: [ItemID] = []
    for index in 1...40 {
      if case .stored(let id) = try store.ingest(
        RecordingSnapshot(changeCount: 1_000 + index,
                          [(PasteboardTypes.png, .bytes(Synthetic.image(width: 1600, height: 1000, format: .png,
                                                                        seed: UInt64(index))))]),
        context: CaptureContext(frontmostAppBundleID: apps[index % apps.count],
                                now: Date(timeIntervalSince1970: 5_000 + Double(index)))) {
        imageIDs.append(id)
      }
    }
    try await store.drainBackgroundWork()
    let textIDs = try store.page(.text, limit: 40).items.map(\.id)

    guard let screen = NSScreen.main else { throw Failure(description: "No screen") }
    let geometry = NotchGeometry(screen: screen)
    try await settle()
    var results: [(name: String, mib: Double, budget: Double)] = []

    // 1. Panels: open, fill, scroll both, close (as OrbitApp.close does).
    let left = OrbitPanel.make(frame: geometry.leftPanelRect, background: .defaultStyle, union: geometry.panelsRect, edge: .left)
    let right = OrbitPanel.make(frame: geometry.rightPanelRect, background: .defaultStyle, union: geometry.panelsRect, edge: .right)
    for panel in [left, right] { panel.alphaValue = 0.02 }
    let grid = ImageGridController(store: store, thumbnailEvictionDelay: 0.1)
    grid.scrollView.frame = left.contentView!.bounds
    left.contentView?.addSubview(grid.scrollView)
    let list = TextListController(store: store)
    list.scrollView.frame = TextPanelLayout(bounds: right.contentView!.bounds).list
    right.contentView?.addSubview(list.scrollView)
    func panelCycle() async throws {
      list.reload()
      grid.reload()
      left.orderFrontRegardless()
      right.orderFrontRegardless()
      grid.panelDidAppear()
      for step in 0..<8 {
        for scroll in [list.scrollView, grid.scrollView] {
          let clip = scroll.contentView
          let height = scroll.documentView?.frame.height ?? 0
          clip.scroll(to: NSPoint(x: 0, y: height * CGFloat(step) / 8))
          scroll.reflectScrolledClipView(clip)
        }
        left.displayIfNeeded()
        right.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
      }
      list.releaseWindow()
      grid.panelDidClose()
      left.orderOut(nil)
      right.orderOut(nil)
    }
    results.append(("panels first", try await retained { try await panelCycle() }, maxFirstOpenMiB))
    results.append(("panels +3", try await retained { for _ in 0..<3 { try await panelCycle() } }, maxRepeatedGrowthMiB))

    // 2. Side preview: 30 retargets across text and image items, then close.
    left.orderFrontRegardless()
    right.orderFrontRegardless()
    let preview = PreviewPopover(store: store)
    func previewCycle() async throws {
      for (index, id) in zip(0..., Array(textIDs.prefix(15)) + Array(imageIDs.prefix(15))) {
        preview.show(id, beside: right, imagePanel: left.frame)
        if index == 0 { right.childWindows?.forEach { $0.alphaValue = 0.02 } }
        try await Task.sleep(for: .milliseconds(40))
        right.childWindows?.forEach { $0.displayIfNeeded() }
      }
      try await waitUntil { !preview.isLoading }
      preview.close()
    }
    results.append(("preview first", try await retained { try await previewCycle() }, maxFirstOpenMiB))
    results.append(("preview +3", try await retained { for _ in 0..<3 { try await previewCycle() } }, maxRepeatedGrowthMiB))
    left.orderOut(nil)
    right.orderOut(nil)

    // 3. Library window: open, let AppKit draw, close.
    let suite = "orbit-memory-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let library = LibraryWindow()
    func libraryCycle() async throws {
      library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {})
      library.activeWindow?.alphaValue = 0.02
      for _ in 0..<10 {
        library.activeWindow?.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
      }
      library.close()
    }
    results.append(("library first", try await retained { try await libraryCycle() }, maxFirstOpenMiB))
    results.append(("library +3", try await retained { for _ in 0..<3 { try await libraryCycle() } }, maxRepeatedGrowthMiB))

    for (name, mib, budget) in results {
      print(String(format: "retained  %-14@ %+6.1f MiB after close and settle (budget %.0f MiB)",
                   name as NSString, mib, budget))
    }
    for (name, mib, budget) in results {
      try require(mib <= budget,
                  String(format: "The %@ left %.1f MiB behind after closing (budget %.0f MiB)",
                         name as NSString, mib, budget))
    }
    print("Memory retention: panels, preview and Library release what they drew passed.")
  }

  /// Footprint left behind by `work`, after its windows close and the run loop settles.
  static func retained(_ work: () async throws -> Void) async throws -> Double {
    try await settle()
    let before = footprint()
    try await work()
    try await settle()
    return (Double(footprint()) - Double(before)) / 1_048_576
  }

  /// Waits for autorelease pools, WindowServer teardown and deferred reclaim to settle
  /// (stops early once footprint stays within 0.5 MiB for 1.5 s after an initial 2.5 s window, capped at 6 s).
  static func settle() async throws {
    CATransaction.flush()
    var previous = footprint()
    var stableCount = 0
    for step in 0..<24 {
      autoreleasepool {
        // Pump the main CFRunLoop so RunLoop timers (such as ImageGridController's
        // thumbnail eviction timer) and AppKit's deferred backing-store teardown actually fire.
        _ = CFRunLoopRunInMode(.defaultMode, 0.05, false)
      }
      // Ask libmalloc to return already-freed magazines so before/after deltas measure
      // true retained allocations instead of random deferred-reclaim timing jitter.
      malloc_zone_pressure_relief(nil, 0)
      try await Task.sleep(for: .milliseconds(200))
      let current = footprint()
      let delta = current > previous ? current - previous : previous - current
      if step >= 10 && delta < 512 * 1024 {
        stableCount += 1
        if stableCount >= 6 { break }
      } else {
        stableCount = 0
      }
      previous = current
    }
  }

  static func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
      try require(ContinuousClock.now < deadline, "Timed out waiting for the preview to load")
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
