import AppKit
import ClipCore
import ClipCoreTestSupport
import Darwin

/// Cost of the side preview on heavy items: background load time, main-thread display time,
/// and this process's phys_footprint across a sweep of retargets. Synthetic content only;
/// prints timings and sizes, never content.
@main
@MainActor
enum PreviewPerfAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// Budgets for one retarget on the heaviest synthetic item. Image loads decode the original
  /// (a 12 MP PNG must be fully decoded) off the main thread while the old content stays up.
  static let maxTextLoadMs = 30.0
  static let maxImageLoadMs = 250.0
  /// Opening both panels at 720 pt (rows and tiles laid out), on the main thread.
  static let maxOpenMs = 50.0
  static let maxMainThreadMs = 25.0
  static let maxSweepGrowthMiB = 40.0

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await measure()
    } catch {
      print("Preview perf probe failed: \(error)")
      exit(1)
    }
  }

  static func measure() async throws {
    let folder = try makeTemporaryStoreDirectory("preview-perf-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)

    let words = "synthetic words for a long preview body that wraps across the card "
    let plain = String(repeating: words, count: 3_200)  // ~210 KB
    let htmlBody = (0..<20_000).map { "<div class=\"c\(($0 % 9))\"><span>\(words)</span></div>" }.joined()
    let html = "<html><head><style>\(String(repeating: ".c{color:red}", count: 2_000))</style></head><body>"
      + htmlBody + "</body></html>"  // ~3 MB
    let rtf = "{\\rtf1\\ansi{\\fonttbl\\f0 Helvetica;}\\f0 "
      + String(repeating: "\\b synthetic\\b0  words for a long rich preview\\par ", count: 60_000) + "}"  // ~3 MB
    let tiff = Synthetic.image(width: 1600, height: 1200, format: .tiff, seed: 4)
    let png = Synthetic.image(width: 4000, height: 3000, format: .png, seed: 5)

    let fixtures: [(String, [(String, Provider)])] = [
      ("plain 210 KB", [(PasteboardTypes.plainText, .text(plain))]),
      ("html 3 MB only", [(PasteboardTypes.html, .bytes(Data(html.utf8)))]),
      ("rtf 3 MB only", [(PasteboardTypes.rtf, .bytes(Data(rtf.utf8)))]),
      ("web copy: plain + html + tiff", [(PasteboardTypes.plainText, .text(plain)),
                                         (PasteboardTypes.html, .bytes(Data(html.utf8))),
                                         (PasteboardTypes.tiff, .bytes(tiff))]),
      ("png 4000x3000", [(PasteboardTypes.png, .bytes(png))]),
    ]
    var ids: [(String, ItemID)] = []
    for (index, fixture) in fixtures.enumerated() {
      guard case .stored(let id) = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, fixture.1),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index + 1) * 1000))) else {
        throw Failure(description: "Fixture \(fixture.0) was not captured")
      }
      ids.append((fixture.0, id))
    }
    try await store.drainBackgroundWork()

    guard let screen = NSScreen.main else { throw Failure(description: "No screen") }
    let geometry = NotchGeometry(screen: screen)
    let textPanel = OrbitPanel.make(frame: geometry.rightPanelRect, background: .defaultStyle, union: geometry.panelsRect, edge: .right)
    textPanel.orderFrontRegardless()
    defer { textPanel.orderOut(nil) }
    let pixels = NSSize(width: 380 * 2, height: geometry.rightPanelRect.height * 2)

    // 1. Background load per item (median of 5).
    var worstTextLoad = 0.0
    var worstImageLoad = 0.0
    for (name, id) in ids {
      var times: [Double] = []
      for _ in 0..<5 {
        let start = ContinuousClock.now
        _ = await Task.detached { PreviewPopover.load(store: store, id: id, pixels: pixels) }.value
        times.append(ms(ContinuousClock.now - start))
      }
      let median = times.sorted()[2]
      if name.hasPrefix("png") { worstImageLoad = max(worstImageLoad, median) }
      else { worstTextLoad = max(worstTextLoad, median) }
      print(String(format: "load      %-32@ median %7.1f ms", name as NSString, median))
    }

    // 2. Main-thread display per item: show + full layout + one display pass.
    let preview = PreviewPopover(store: store)
    var worstMain = 0.0
    for (name, id) in ids {
      let loaded = await Task.detached { PreviewPopover.load(store: store, id: id, pixels: pixels) }.value
      var times: [Double] = []
      for _ in 0..<5 {
        preview.close()
        preview.show(id, beside: textPanel, imagePanel: geometry.leftPanelRect)
        guard let controller = preview.hostedController as? PreviewContentController else {
          throw Failure(description: "No preview controller")
        }
        let start = ContinuousClock.now
        controller.show(loaded, app: nil, scale: 2)
        controller.view.layoutSubtreeIfNeeded()
        controller.view.displayIfNeeded()
        times.append(ms(ContinuousClock.now - start))
      }
      let median = times.sorted()[2]
      worstMain = max(worstMain, median)
      print(String(format: "main      %-32@ median %7.1f ms", name as NSString, median))
    }
    preview.close()

    // 3. Sweep: 40 live retargets across the items, as a pointer moving over rows does.
    let before = footprint()
    var peak = before.current
    preview.show(ids[0].1, beside: textPanel, imagePanel: geometry.leftPanelRect)
    let sweepStart = ContinuousClock.now
    for step in 0..<40 {
      let id = ids[step % ids.count].1
      preview.show(id, beside: textPanel, imagePanel: geometry.leftPanelRect)
      try await Task.sleep(for: .milliseconds(30))
      peak = max(peak, footprint().current)
    }
    try await eventually("The sweep's last load did not finish") { !preview.isLoading }
    let sweepMs = ms(ContinuousClock.now - sweepStart)
    preview.close()
    try await Task.sleep(for: .milliseconds(300))
    let after = footprint()
    let growth = (Double(after.current) - Double(before.current)) / 1_048_576
    print(String(format: "sweep     40 retargets in %.0f ms; footprint %.1f -> %.1f MiB (peak %.1f MiB, +%.1f MiB after close)",
                 sweepMs, mib(before.current), mib(after.current), mib(peak), growth))

    try require(worstTextLoad <= maxTextLoadMs,
                String(format: "A text preview load took %.1f ms (budget %.0f ms)", worstTextLoad, maxTextLoadMs))
    try require(worstImageLoad <= maxImageLoadMs,
                String(format: "An image preview load took %.1f ms (budget %.0f ms)", worstImageLoad, maxImageLoadMs))
    let openMs = try await measureOpen(geometry: geometry)
    try require(openMs <= maxOpenMs,
                String(format: "Opening both panels took %.1f ms on the main thread (budget %.0f ms)", openMs, maxOpenMs))
    try require(worstMain <= maxMainThreadMs,
                String(format: "A preview display held the main thread %.1f ms (budget %.0f ms)", worstMain, maxMainThreadMs))
    try require(growth <= maxSweepGrowthMiB,
                String(format: "Footprint grew %.1f MiB over the sweep (budget %.0f MiB)", growth, maxSweepGrowthMiB))
    print("Preview perf: load, main-thread display and sweep footprint within budget passed.")
  }

  /// Main-thread cost of filling both 720 pt panels from a 1,100-item history, as `open` does.
  static func measureOpen(geometry: NotchGeometry) async throws -> Double {
    let folder = try makeTemporaryStoreDirectory("panel-open-perf-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    for index in 1...1_000 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText, .text("Synthetic row \(index) words"))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
    }
    for index in 1...100 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: 2_000 + index,
                          [(PasteboardTypes.png, .bytes(Synthetic.image(width: 1200, height: 800, format: .png,
                                                                        seed: UInt64(index))))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: 5_000 + Double(index))))
    }
    try await store.drainBackgroundWork()
    let left = OrbitPanel.make(frame: geometry.leftPanelRect, background: .defaultStyle, union: geometry.panelsRect, edge: .left)
    let right = OrbitPanel.make(frame: geometry.rightPanelRect, background: .defaultStyle, union: geometry.panelsRect, edge: .right)
    defer {
      left.orderOut(nil)
      right.orderOut(nil)
    }
    let grid = ImageGridController(store: store)
    grid.scrollView.frame = left.contentView!.bounds
    left.contentView?.addSubview(grid.scrollView)
    let list = TextListController(store: store)
    list.scrollView.frame = TextPanelLayout(bounds: right.contentView!.bounds).list
    right.contentView?.addSubview(list.scrollView)
    var times: [Double] = []
    for _ in 0..<7 {
      let start = ContinuousClock.now
      list.reload()
      grid.reload()
      left.orderFrontRegardless()
      right.orderFrontRegardless()
      grid.panelDidAppear()
      list.table.layoutSubtreeIfNeeded()
      grid.collectionView.layoutSubtreeIfNeeded()
      left.displayIfNeeded()
      right.displayIfNeeded()
      times.append(ms(ContinuousClock.now - start))
      list.releaseWindow()
      grid.panelDidClose()
      left.orderOut(nil)
      right.orderOut(nil)
      try await Task.sleep(for: .milliseconds(50))
    }
    let median = times.sorted()[3]
    print(String(format: "open      both 720 pt panels, 1,100 items      median %7.1f ms (max %.1f)",
                 median, times.max() ?? 0))
    return median
  }

  static func footprint() -> (current: UInt64, peak: UInt64) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return (0, 0) }
    return (info.phys_footprint, UInt64(max(0, info.ledger_phys_footprint_peak)))
  }

  static func ms(_ duration: Duration) -> Double {
    Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
  }

  static func mib(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}
