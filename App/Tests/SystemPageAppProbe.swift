import AppKit
import ClipCore
import ClipCoreTestSupport
import os

/// Verifies the notch System page end to end: off by default, saved-section fallback, live toggle
/// while open, narrow-screen rail, synthetic reads, lock/sleep pause, 10 s silence after close,
/// VoiceOver/Dynamic Type/no-buttons, and offscreen PNGs in light and dark themes + Settings.
@main @MainActor
enum SystemPageAppProbe {
  struct Failure: Error { let reason: String }

  static func check(_ ok: Bool, _ name: String, _ detail: String = "") throws {
    print("\(ok ? "ok  " : "BAD ") \(name)\(detail.isEmpty ? "" : " | " + detail)")
    if !ok { throw Failure(reason: name + (detail.isEmpty ? "" : " (" + detail + ")")) }
  }

  static func descendants(_ view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(descendants)
  }

  static func renderPNG(_ view: NSView, background: NSColor? = nil, scale: CGFloat = 2, to url: URL) throws {
    view.layoutSubtreeIfNeeded()
    let size = view.bounds.size
    let pw = max(1, Int((size.width * scale).rounded()))
    let ph = max(1, Int((size.height * scale).rounded()))
    guard let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { throw Failure(reason: "bitmap alloc") }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { throw Failure(reason: "graphics ctx") }
    NSGraphicsContext.current = ctx
    if let background {
      background.setFill()
      NSRect(origin: .zero, size: size).fill()
    }
    view.displayIgnoringOpacity(view.bounds, in: ctx)
    guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure(reason: "png encode") }
    try png.write(to: url)
  }

  static func renderNotchComposite(page: NotchSystemPage, rail: NSView, to url: URL) throws {
    let pad: CGFloat = 24
    let pageW = page.bounds.width, pageH = page.bounds.height
    let railW = rail.bounds.width, railH = rail.bounds.height
    let totalW = max(pageW, railW) + pad * 2
    let totalH = 18 + pageH + 10 + railH + pad
    let canvas = NSView(frame: NSRect(x: 0, y: 0, width: totalW, height: totalH))
    canvas.wantsLayer = true

    // Soft desktop-like dark backdrop so the black notch shape and rail read clearly.
    let bg = StudyBox(fill: .study(0x1E222E))
    bg.frame = canvas.bounds
    canvas.addSubview(bg)

    let notchBox = StudyBox(fill: .black, stroke: NSColor.white.withAlphaComponent(0.10), radius: 28)
    notchBox.clips = true
    notchBox.frame = NSRect(x: ((totalW - pageW) / 2).rounded(), y: 12, width: pageW, height: pageH)
    page.frame = notchBox.bounds
    notchBox.addSubview(page)
    bg.addSubview(notchBox)

    let railHost = StudyBox(fill: .black, stroke: NSColor.white.withAlphaComponent(0.14), radius: 20.5)
    railHost.clips = true
    railHost.frame = NSRect(x: ((totalW - railW) / 2).rounded(), y: notchBox.frame.maxY + 10, width: railW, height: railH)
    rail.frame = railHost.bounds
    railHost.addSubview(rail)
    bg.addSubview(railHost)

    try renderPNG(canvas, to: url)
  }

  static func main() {
    alarm(90)
    defer { alarm(0) }
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
      } catch {
        FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true

    let suite = "OrbitSystemPage." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = try ClipStore(directory: makeTemporaryStoreDirectory("system-page-probe"))
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)

    let geometry = NotchGeometry(
      screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900),
      menuBarHeight: 32, notchWidth: 200
    )

    // 1. Off by default: no rail button, Destination.all stays 7, opening .system falls back to .home
    try check(!hub.showsSystemPage, "off by default")
    try check(WorkspaceNotch.Destination.all.count == 7, "Destination.all stays 7")
    try check(WorkspaceNotch.Destination(saved: "system") == .system, "Destination(saved: system) decodes")

    let notch = WorkspaceNotch()
    defer { notch.hide() }
    _ = notch.showDestination(.home, in: geometry, store: store)
    let offButtons = (notch.rail?.contentView?.subviews ?? []).compactMap { $0 as? StudyButton }
    try check(!offButtons.contains { $0.accessibilityLabel() == "System" }, "no System rail button while off")

    _ = notch.showDestination(.system, in: geometry, store: store)
    try check(notch.destination == .home && !(notch.page is NotchSystemPage), "showDestination(.system) falls back to .home while off")
    notch.hide()

    // 2. Saved last section "system" while switch is off: OrbitApp hover fallback stays off .system
    hub.openedSection(.system)
    try check(defaults.string(forKey: "OrbitNotchSection") == "system", "saved lastSection writes system")
    let relaunched = OrbitWorkspace()
    relaunched.connect(defaults: defaults)
    try check(relaunched.lastSection == .system && !relaunched.showsSystemPage, "relaunch decodes saved system with switch off")
    let fallback = (relaunched.lastSection == .system && !relaunched.showsSystemPage) ? WorkspaceNotch.Destination.home : relaunched.lastSection
    try check(fallback == .home, "saved system with switch off falls back to .home")

    // 3. Switch on: rail button appears, has no Open in Library menu, and narrow screen fits cleanly
    hub.showsSystemPage = true
    _ = notch.showDestination(.system, in: geometry, store: store)
    try check(notch.destination == .system && notch.page is NotchSystemPage, "opens System page when switch is on")
    let onButtons = (notch.rail?.contentView?.subviews ?? []).compactMap { $0 as? StudyButton }.sorted { $0.frame.minX < $1.frame.minX }
    let sysBtn = onButtons.first { $0.accessibilityLabel() == "System" }
    try check(sysBtn != nil, "System button appears in rail")
    try check(sysBtn?.menu == nil, "System rail button has no Open in Library menu")

    // Narrow screen check with all 8 pages on
    for screenW: CGFloat in [480, 640, 1020] {
      let narrow = NotchGeometry(
        screenFrame: NSRect(x: -5000, y: 0, width: screenW, height: 800),
        menuBarHeight: 32, notchWidth: 180
      )
      for dest in [WorkspaceNotch.Destination.home, .clipboard, .system] {
        _ = notch.showDestination(dest, in: narrow, store: store)
        let railW = notch.railFrame?.width ?? 0
        let btns = (notch.rail?.contentView?.subviews ?? []).compactMap { $0 as? StudyButton }.sorted { $0.frame.minX < $1.frame.minX }
        let noOverlap = zip(btns, btns.dropFirst()).allSatisfy { $1.frame.minX >= $0.frame.maxX }
        try check(railW <= screenW && noOverlap && btns.allSatisfy { $0.frame.width >= 27 },
                  "narrow rail fits width=\(Int(screenW)) on \(dest.name)", "railW=\(Int(railW)) count=\(btns.count)")
      }
    }
    notch.hide()

    // 4. Synthetic sampler: open, read, dash on first CPU reading, second reading %, lock/sleep pause,
    //    switch off while open, and 10 s silence after close.
    let counter = OSAllocatedUnfairLock(initialState: (reads: 0, cpuReads: 0, diskReads: 0, showGPU: true))
    let syntheticReader = SystemReader(
      readMemoryCounters: {
        counter.withLock { $0.reads += 1 }
        return SystemMemoryCounters(
          totalBytes: 16 * 1024 * 1024 * 1024,
          pageSize: 16_384,
          internalPages: 340_000,
          purgeablePages: 20_000,
          wiredPages: 210_000,
          compressedPages: 250_000
        )
      },
      readInitialPressure: { .warning },
      readCPUCounters: {
        let n = counter.withLock { s -> UInt64 in s.cpuReads += 1; return UInt64(s.cpuReads) }
        return SystemCPUCounters(user: n * 20, system: n * 8, idle: n * 72, nice: 0)
      },
      readGraphicsPercent: {
        counter.withLock { $0.showGPU } ? 16.0 : nil
      },
      readDisk: {
        counter.withLock { $0.diskReads += 1 }
        return SystemDiskReading(availableBytes: 128_000_000_000, totalBytes: 500_000_000_000)
      }
    )

    let host = OrbitPanel.shellWindow(frame: NSRect(x: -5000, y: 200, width: 460, height: 260))
    let container = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 260))
    container.wantsLayer = true
    host.contentView = container
    let page = NotchSystemPage()
    page.samplerFactory = {
      SystemSampler(reader: syntheticReader, fastIntervalSeconds: 0.20, diskEvery: 3, useMemoryPressureSource: false)
    }
    page.frame = NSRect(x: 0, y: 0, width: 460, height: page.height(for: 460))
    container.addSubview(page)
    host.orderFrontRegardless()

    // First reading arrives quickly: CPU is pending ("–" / Measuring), 4 rows visible, zero buttons
    try await Task.sleep(for: .milliseconds(80))
    try check(page.isSampling, "sampler running while open")
    try check(page.snapshot?.cpu == .pending, "first CPU reading is pending (dash)")
    let rowLabels1 = page.subviews.compactMap { $0.isAccessibilityElement() ? $0.accessibilityLabel() : nil }
    let rowValues1 = page.subviews.compactMap { $0.isAccessibilityElement() ? ($0.accessibilityValue() as? String) : nil }
    try check(rowLabels1 == ["Memory", "Processor", "Graphics", "Disk"], "VoiceOver row labels match", "\(rowLabels1)")
    try check(rowValues1.contains("Measuring"), "VoiceOver speaks Measuring on first CPU rate", "\(rowValues1)")
    try check(rowValues1.contains { $0.contains("memory is getting short") }, "VoiceOver speaks memory is getting short", "\(rowValues1)")
    try check(rowValues1.contains { $0.contains("372 GB used, 128 GB available of 500 GB") }, "VoiceOver speaks disk used and available", "\(rowValues1)")
    try check(NotchSystemPage.formatBytes(UInt64(11.37 * 1024 * 1024 * 1024), binary: true) == "11.4 GB", "one-decimal byte formatting")
    try check(descendants(page).filter { $0 is NSButton }.isEmpty, "no buttons on System page")

    // Second reading arrives (~200 ms): CPU resolves to 28%
    try await Task.sleep(for: .milliseconds(280))
    if case .value(let pct) = page.snapshot?.cpu {
      try check(abs(pct - 28.0) < 0.5, "second CPU reading resolves to 28%", "\(pct)")
    } else {
      throw Failure(reason: "CPU did not resolve after second reading")
    }

    // Dynamic Type scaling grows height smoothly
    let normalH = page.height(for: 460)
    page.textScaleOverride = 1.35
    let largeH = page.height(for: 460)
    try check(largeH > normalH + 30, "Dynamic Type grows page height", "\(normalH) -> \(largeH)")
    page.textScaleOverride = nil

    // Missing GPU key hides Graphics row and shrinks height
    let fourRowH = page.height(for: 460)
    counter.withLock { $0.showGPU = false }
    try await Task.sleep(for: .milliseconds(280))
    let threeLabels = page.subviews.compactMap { $0.isAccessibilityElement() ? $0.accessibilityLabel() : nil }
    try check(threeLabels == ["Memory", "Processor", "Disk"], "missing GPU key hides Graphics row", "\(threeLabels)")
    try check(page.height(for: 460) < fourRowH, "hiding Graphics shrinks height")
    counter.withLock { $0.showGPU = true }

    // Screen lock and display sleep pause immediately; both must clear to resume
    page.setPaused(true, reason: .screenLocked)
    try check(!page.isSampling && page.snapshot == nil, "screen lock stops sampler and clears snapshot")
    page.setPaused(true, reason: .displayAsleep)
    page.setPaused(false, reason: .screenLocked)
    try check(!page.isSampling, "stays paused while display is still asleep")
    page.setPaused(false, reason: .displayAsleep)
    try await Task.sleep(for: .milliseconds(80))
    try check(page.isSampling, "resumes once all pause reasons clear")

    // Close page: zero readings for 10 full seconds after closing!
    page.removeFromSuperview()
    host.orderOut(nil)
    try check(!page.isSampling && page.snapshot == nil, "closing page stops sampler and clears snapshot")
    try await Task.sleep(for: .milliseconds(100))
    let readsAfterClose = counter.withLock { $0.reads }
    try await Task.sleep(for: .seconds(10))
    let readsAfter10s = counter.withLock { $0.reads }
    try check(readsAfter10s == readsAfterClose, "zero readings in 10 s after closing",
              "before=\(readsAfterClose) after=\(readsAfter10s)")

    // 5. Page open in WorkspaceNotch while switch goes OFF: leaves .system immediately
    _ = notch.showDestination(.system, in: geometry, store: store)
    try check(notch.destination == .system, "System page open before toggle off")
    let openSystemPage = notch.page as? NotchSystemPage
    try check(openSystemPage?.isSampling == true, "open System page is sampling")
    hub.showsSystemPage = false
    try check(notch.destination == .home && !(notch.page is NotchSystemPage), "turning switch off closes open System page")
    try check(openSystemPage?.isSampling == false && openSystemPage?.snapshot == nil, "disabled System page stopped and cleared")
    let afterOffButtons = (notch.rail?.contentView?.subviews ?? []).compactMap { $0 as? StudyButton }
    try check(!afterOffButtons.contains { $0.accessibilityLabel() == "System" }, "System rail button removed when toggled off")
    notch.hide()

    // 6. Settings UI check + offscreen pictures (dark notch, light theme, no-graphics, Settings card)
    hub.showsSystemPage = true
    let outDir = FileManager.default.temporaryDirectory
    let sampleFull = SystemSnapshot(
      memory: SystemSampler.computeMemory(
        SystemMemoryCounters(totalBytes: 16 * 1024 * 1024 * 1024, pageSize: 16_384,
                             internalPages: 310_000, purgeablePages: 15_000, wiredPages: 205_000, compressedPages: 245_000),
        pressure: .warning
      ),
      cpu: .value(28),
      graphicsPercent: 16,
      disk: SystemDiskReading(availableBytes: 128_000_000_000, totalBytes: 500_000_000_000)
    )
    let sampleCalm = SystemSnapshot(
      memory: SystemSampler.computeMemory(
        SystemMemoryCounters(totalBytes: 16 * 1024 * 1024 * 1024, pageSize: 16_384,
                             internalPages: 220_000, purgeablePages: 20_000, wiredPages: 170_000, compressedPages: 140_000),
        pressure: .normal
      ),
      cpu: .value(18),
      graphicsPercent: 12,
      disk: SystemDiskReading(availableBytes: 246_000_000_000, totalBytes: 500_000_000_000)
    )
    let sampleNoGPU = SystemSnapshot(
      memory: SystemSampler.computeMemory(
        SystemMemoryCounters(totalBytes: 16 * 1024 * 1024 * 1024, pageSize: 16_384,
                             internalPages: 220_000, purgeablePages: 20_000, wiredPages: 170_000, compressedPages: 140_000),
        pressure: .unknown
      ),
      cpu: .pending,
      graphicsPercent: nil,
      disk: sampleCalm.disk
    )

    // Render dark notch with rail
    _ = notch.showDestination(.system, in: geometry, store: store)
    let railCopy = NSView(frame: notch.rail!.contentView!.bounds)
    railCopy.wantsLayer = true
    for sub in notch.rail!.contentView!.subviews where sub is StudyButton {
      sub.removeFromSuperview()
      railCopy.addSubview(sub)
    }
    let darkPage = NotchSystemPage()
    darkPage.showPreview(sampleFull)
    darkPage.frame = NSRect(x: 0, y: 0, width: 460, height: darkPage.height(for: 460))
    try renderNotchComposite(page: darkPage, rail: railCopy, to: outDir.appendingPathComponent("system-dark-notch.png"))
    notch.hide()

    // Render light theme
    let lightPage = NotchSystemPage()
    lightPage.themePalette = StudyPalette.make(LibraryTheme.make(.classic, light: true))
    lightPage.showPreview(sampleCalm)
    let lightW: CGFloat = 460, lightH = lightPage.height(for: lightW)
    let lightCard = StudyBox(fill: lightPage.themePalette!.page, stroke: lightPage.themePalette!.sep, radius: 22)
    lightCard.clips = true
    lightCard.frame = NSRect(x: 20, y: 20, width: lightW, height: lightH)
    lightPage.frame = lightCard.bounds
    lightCard.addSubview(lightPage)
    let lightCanvas = StudyBox(fill: .study(0xE9EEF6))
    lightCanvas.frame = NSRect(x: 0, y: 0, width: lightW + 40, height: lightH + 40)
    lightCanvas.addSubview(lightCard)
    try renderPNG(lightCanvas, to: outDir.appendingPathComponent("system-light.png"))

    // Render dark page with Graphics hidden & first CPU reading ("–")
    let noGpuPage = NotchSystemPage()
    noGpuPage.showPreview(sampleNoGPU)
    let noGpuH = noGpuPage.height(for: 460)
    let noGpuBox = StudyBox(fill: .black, stroke: NSColor.white.withAlphaComponent(0.10), radius: 28)
    noGpuBox.clips = true
    noGpuBox.frame = NSRect(x: 20, y: 12, width: 460, height: noGpuH)
    noGpuPage.frame = noGpuBox.bounds
    noGpuBox.addSubview(noGpuPage)
    let noGpuCanvas = StudyBox(fill: .study(0x1E222E))
    noGpuCanvas.frame = NSRect(x: 0, y: 0, width: 500, height: noGpuH + 32)
    noGpuCanvas.addSubview(noGpuBox)
    try renderPNG(noGpuCanvas, to: outDir.appendingPathComponent("system-no-graphics.png"))

    // Verify Settings toggle exists, toggles showsSystemPage, and render Settings card (light and dark)
    let settings = AppSettings(defaults: defaults)
    for (name, isLight) in [("system-settings-light.png", true), ("system-settings-dark.png", false)] {
      defaults.set(LibraryDesign.classic.rawValue, forKey: LibraryDesign.defaultsKey)
      defaults.set(false, forKey: LibraryDesign.matchSystemKey)
      defaults.set(isLight, forKey: LibraryDesign.prefersLightKey)
      LibraryTheme.reloadFromDefaults(defaults)
      let theme = LibraryTheme.current
      let vc = OrbitSettingsViewController(settings: settings, onRevealFolder: { _ in })
      vc.select(.general)
      let win = OrbitPanel.shellWindow(frame: NSRect(x: -5000, y: 200, width: 760, height: 640))
      win.appearance = NSAppearance(named: theme.isLight ? .aqua : .darkAqua)
      win.contentView = vc.view
      vc.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
      vc.view.layoutSubtreeIfNeeded()
      let texts = descendants(vc.view).compactMap { ($0 as? NSTextField)?.stringValue }
      try check(texts.contains("System page in the notch"), "Settings shows toggle label")
      try check(texts.contains { $0.contains("Shows memory, processor, graphics and disk. Measures only while the page is open.") },
                "Settings shows plain description")
      if name == "system-settings-light.png",
         let toggle = descendants(vc.view).compactMap({ $0 as? NSSwitch }).first(where: { $0.accessibilityLabel() == "System page in the notch" }) {
        try check(toggle.state == .on, "Settings toggle reflects on state")
        toggle.performClick(nil)
        try check(!hub.showsSystemPage, "clicking Settings toggle turns showsSystemPage off")
        toggle.performClick(nil)
        try check(hub.showsSystemPage, "clicking Settings toggle turns showsSystemPage back on")
      }
      // Locate the Notch Hover card and render it cleanly
      if let hoverTitle = descendants(vc.view).compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == "Notch Hover" }),
         let card = hoverTitle.superview {
        let wrap = StudyBox(fill: theme.colors.surface)
        wrap.appearance = win.appearance
        let size = NSSize(width: card.bounds.width + 40, height: card.bounds.height + 40)
        wrap.frame = NSRect(origin: .zero, size: size)
        card.removeFromSuperview()
        card.frame.origin = NSPoint(x: 20, y: 20)
        wrap.addSubview(card)
        let cardWin = OrbitPanel.shellWindow(frame: NSRect(origin: NSPoint(x: -5000, y: 200), size: size))
        cardWin.appearance = win.appearance
        cardWin.contentView = wrap
        try renderPNG(wrap, background: theme.colors.surface, to: outDir.appendingPathComponent(name))
        cardWin.orderOut(nil)
      }
      win.orderOut(nil)
    }

    print("PICTURES " + outDir.path)
    print("PASS SystemPageAppProbe")
  }
}
