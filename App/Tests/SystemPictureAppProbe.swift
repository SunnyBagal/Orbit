import AppKit
import ClipCore
import ClipCoreTestSupport

/// Draws the System page in the real notch shape with made-up figures: calm and busy, with a light
/// and another theme in use, on a small 13-inch display, and with large text. It also checks that
/// nothing is cut off and that the page fits. The pictures are left in this run's own folder.
@main @MainActor
enum SystemPictureAppProbe {
  struct Failure: Error { let reason: String }

  static func check(_ ok: Bool, _ name: String, _ detail: String = "") throws {
    print("\(ok ? "ok  " : "BAD ") \(name)\(detail.isEmpty ? "" : " | " + detail)")
    if !ok { throw Failure(reason: name + " " + detail) }
  }

  static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

  nonisolated static let gb: UInt64 = 1 << 30

  static func reader(busy: Bool, gpu: Bool = true, disks: Int = 1) -> SystemReader {
    let used: UInt64 = busy ? 890_000 : 640_000
    return SystemReader(
      readHostInfo: { SystemHostInfo(macOSVersion: "macOS 27.3", uptimeSeconds: 2 * 86400 + 18 * 3600, cpuModel: "Apple M1 Pro") },
      readMemoryCounters: {
        SystemMemoryCounters(totalBytes: 16 * gb, pageSize: 16_384, internalPages: used - 260_000, purgeablePages: 0,
                             wiredPages: 160_000, compressedPages: 100_000,
                             swapUsedBytes: busy ? 79 * gb / 10 : gb / 2, swapTotalBytes: busy ? 9 * gb : 2 * gb)
      },
      readInitialPressure: { busy ? .warning : .normal },
      readCPUCounters: {
        // Two readings always give 48 %.
        let now = UInt64(ProcessInfo.processInfo.systemUptime * 100_000)
        return SystemCPUCounters(user: now * 36, system: now * 12, idle: now * 52, nice: 0)
      },
      readGraphics: { gpu ? SystemGraphicsReading(name: "Apple M1 Pro", percent: 57) : nil },
      readTopApps: {
        [SystemTopApp(id: "a", name: "Safari", appPath: "/System/Cryptexes/App/System/Applications/Safari.app", memoryBytes: 34 * gb / 10),
         SystemTopApp(id: "b", name: "Notes", appPath: "/System/Applications/Notes.app", memoryBytes: 12 * gb / 10),
         SystemTopApp(id: "c", name: "Calendar", appPath: "/System/Applications/Calendar.app", memoryBytes: 412 << 20)]
      },
      readDisks: {
        [SystemDiskReading(name: "Macintosh HD", isRoot: true, availableBytes: busy ? 30_700_000_000 : 212_000_000_000, totalBytes: 494_400_000_000),
         SystemDiskReading(name: "Backup of the Work Drive", isRoot: false, availableBytes: 1_300_000_000_000, totalBytes: 2_000_000_000_000)]
          .prefix(disks).map { $0 }
      }
    )
  }

  /// The fewest coloured pixels in one of the three icons left of the app names. The symbol that stands in for one is grey.
  static func iconColour(_ page: NSView, scale: CGFloat) -> Int {
    guard let ram = descendants(page).first(where: { $0.isAccessibilityElement() && $0.accessibilityLabel() == "RAM" }),
          let rep = ram.bitmapImageRepForCachingDisplay(in: ram.bounds) else { return 0 }
    ram.cacheDisplay(in: ram.bounds, to: rep)
    let dots = CGFloat(rep.pixelsHigh) / ram.bounds.height, row = Int(22 * scale * dots), side = Int(16 * scale * dots)
    return (1...3).map { up in
      (rep.pixelsHigh - up * row..<rep.pixelsHigh - (up - 1) * row).reduce(0) { sum, y in
        sum + (0..<side).filter { x in
          guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
          let parts = [color.redComponent, color.greenComponent, color.blueComponent]
          return color.alphaComponent > 0.5 && parts.max()! - parts.min()! > 0.35
        }.count
      }
    }.min()!
  }

  /// The notch as a person sees it: its black shape under the top edge, the page in it, and the bar of pages below.
  static func picture(_ notch: WorkspaceNotch, _ geometry: NotchGeometry, light: Bool, to url: URL) throws {
    guard let page = notch.surface?.contentView, let rail = notch.rail?.contentView, let railFrame = notch.railFrame else {
      throw Failure(reason: "no open notch")
    }
    let body = geometry.shellRect
    let area = NSRect(x: body.minX - 44, y: railFrame.minY - 24, width: body.width + 88, height: body.maxY - railFrame.minY + 24)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(area.width * 2), pixelsHigh: Int(area.height * 2),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw Failure(reason: "bitmap") }
    rep.size = area.size
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    (light ? NSColor.study(0xDDE5F0) : .study(0x2A3040)).setFill()
    NSRect(origin: .zero, size: area.size).fill()
    func draw(_ view: NSView, in frame: NSRect, clip: CGPath) throws {
      view.layoutSubtreeIfNeeded()
      guard let copy = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure(reason: "no copy") }
      view.cacheDisplay(in: view.bounds, to: copy)
      context.cgContext.saveGState()
      context.cgContext.addPath(clip)
      context.cgContext.clip()
      NSColor.black.setFill()
      NSRect(origin: .zero, size: area.size).fill()
      copy.draw(in: frame.offsetBy(dx: -area.minX, dy: -area.minY))
      context.cgContext.restoreGState()
    }
    try draw(page, in: geometry.panelsRect, clip: NotchOutline.open(geometry).offsetBy(dx: -area.minX, dy: -area.minY).path)
    let bar = railFrame.offsetBy(dx: -area.minX, dy: -area.minY)
    try draw(rail, in: railFrame, clip: CGPath(roundedRect: bar, cornerWidth: 20.5, cornerHeight: 20.5, transform: nil))
    guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure(reason: "png") }
    try png.write(to: url)
  }

  static func main() async throws {
    try requireOrbitGuard()
    alarm(90)
    defer { alarm(0) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "OrbitSystemPicture." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("system-picture-probe"))
    OrbitWorkspace.shared.connect(defaults: defaults)
    OrbitWorkspace.shared.showsSystemPage = true

    let large = NSSize(width: 1728, height: 1117), small = NSSize(width: 1280, height: 832)
    let cases: [(name: String, design: LibraryDesign, light: Bool, busy: Bool, gpu: Bool, disks: Int, screen: NSSize, scale: CGFloat)] = [
      ("v2-dark", .classic, false, false, true, 1, large, 1),
      ("v2-light", .classic, true, false, true, 1, large, 1),
      ("v2-harbor", .harbor, false, false, true, 1, large, 1),
      ("v2-13inch-busy", .classic, false, true, true, 2, small, 1),
      ("v2-graphite", .graphite, false, false, true, 1, large, 1),
      ("v2-slate", .slate, false, false, true, 1, large, 1),
      ("v2-no-gpu", .classic, false, false, false, 1, large, 1),
      ("v2-13inch-large-text", .classic, false, true, true, 2, small, 1.5),
    ]
    for item in cases {
      defaults.set(item.design.rawValue, forKey: LibraryDesign.defaultsKey)
      defaults.set(false, forKey: LibraryDesign.matchSystemKey)
      defaults.set(item.light, forKey: LibraryDesign.prefersLightKey)
      LibraryTheme.reloadFromDefaults(defaults)
      let made = reader(busy: item.busy, gpu: item.gpu, disks: item.disks)
      NotchSystemPage.makeSampler = { SystemSampler(reader: made, fastIntervalSeconds: 0.1, useMemoryPressureSource: false) }
      let source = NotchGeometry(screenFrame: NSRect(origin: NSPoint(x: -6000, y: 0), size: item.screen), menuBarHeight: 37, notchWidth: 185)
      let notch = WorkspaceNotch()
      _ = notch.showDestination(.system, in: source, store: store)
      guard let page = notch.page as? NotchSystemPage else { throw Failure(reason: "no System page") }
      page.textScaleOverride = item.scale
      // The second reading brings the CPU figure.
      for _ in 0..<60 where page.snapshot?.cpu == nil || page.snapshot?.cpu == .pending { try await Task.sleep(for: .milliseconds(50)) }
      // The icons come by themselves some time after the first reading, later on a busy Mac.
      var colour = 0
      for _ in 0..<50 {
        colour = iconColour(page, scale: item.scale)
        if colour >= 20 { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      try check(colour >= 20, "\(item.name): every app shows its icon", "\(colour)")
      try await Task.sleep(for: .milliseconds(500))
      notch.refresh()
      guard let geometry = notch.geometry, case .value? = page.snapshot?.cpu else { throw Failure(reason: "no second reading") }
      let wanted = page.height(for: page.bounds.width), given = page.bounds.height
      let room = source.screenFrame.height - source.notchRect.height - 163
      print("HEIGHT \(item.name) wants=\(Int(wanted)) gets=\(Int(given)) most=\(Int(room))")
      try check(given == min(wanted, room), "\(item.name): the page gets its height, or all the room there is")
      if let scroll = descendants(page).first(where: { $0 is NSScrollView }) as? NSScrollView {
        try check((scroll.documentView?.frame.height ?? 0) >= wanted, "\(item.name): the rest can be scrolled to")
      }
      try picture(notch, geometry, light: item.light, to: FileManager.default.temporaryDirectory.appendingPathComponent(item.name + ".png"))
      notch.hide()
    }
    print("PICTURES " + FileManager.default.temporaryDirectory.path)
    print("PASS SystemPictureAppProbe")
  }
}
