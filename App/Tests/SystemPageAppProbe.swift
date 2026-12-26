import AppKit
import ClipCore
import ClipCoreTestSupport
import os

/// The notch's System page with made-up counters: off by default, a saved section that is switched off,
/// the bar of pages on narrow screens, what VoiceOver says, what is hidden when macOS doesn't tell,
/// pauses for lock and sleep, no reading in the 10 s after closing, and the switch in Settings.
@main @MainActor
enum SystemPageAppProbe {
  struct Failure: Error { let reason: String }

  static func check(_ ok: Bool, _ name: String, _ detail: String = "") throws {
    print("\(ok ? "ok  " : "BAD ") \(name)\(detail.isEmpty ? "" : " | " + detail)")
    if !ok { throw Failure(reason: name + (detail.isEmpty ? "" : " (" + detail + ")")) }
  }

  static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

  static func buttons(_ notch: WorkspaceNotch) -> [StudyButton] {
    (notch.rail?.contentView?.subviews ?? []).compactMap { $0 as? StudyButton }.sorted { $0.frame.minX < $1.frame.minX }
  }

  static func sections(_ page: NSView) -> [NSView] {
    descendants(page).filter { $0.isAccessibilityElement() && $0.accessibilityRole() == .staticText && !($0 is NSTextField) }
  }

  static func wait(_ what: String, _ done: () -> Bool) async throws {
    for _ in 0..<100 { if done() { return }; try await Task.sleep(for: .milliseconds(50)) }
    throw Failure(reason: "timed out: " + what)
  }

  /// What macOS counts as this process's graphics memory, in MB. Metal alone brings about 5 to 8.
  static func graphicsMemory() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? Double(info.ledger_tag_graphics_footprint) / 1_048_576 : .infinity
  }

  static func main() async throws {
    try requireOrbitGuard()
    alarm(90)
    defer { alarm(0) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true

    let suite = "OrbitSystemPage." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("system-page-probe"))
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    let geometry = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)

    struct Made { var reads = 0, cpu = 0, gpu = true, pressure = SystemMemoryPressure.normal }
    let made = OSAllocatedUnfairLock(initialState: Made())
    let gb: UInt64 = 1 << 30
    let reader = SystemReader(
      readHostInfo: { SystemHostInfo(macOSVersion: "macOS 27.3", uptimeSeconds: 237_600, cpuModel: "Apple M1 Pro") },
      readMemoryCounters: {
        made.withLock { $0.reads += 1 }
        return SystemMemoryCounters(totalBytes: 16 * gb, pageSize: 16_384, internalPages: 340_000, purgeablePages: 20_000,
                                    wiredPages: 210_000, compressedPages: 250_000, swapUsedBytes: 2 * gb, swapTotalBytes: 3 * gb)
      },
      readInitialPressure: { made.withLock { $0.pressure } },
      readCPUCounters: {
        let n = made.withLock { s -> UInt64 in s.cpu += 1; return UInt64(s.cpu) }
        return SystemCPUCounters(user: n * 20, system: n * 8, idle: n * 72, nice: 0)
      },
      readGraphics: { made.withLock { $0.gpu } ? SystemGraphicsReading(name: "Apple M1 Pro", percent: 16) : nil },
      readTopApps: { [SystemTopApp(id: "a", name: "Safari", appPath: nil, memoryBytes: 3 * gb),
                      SystemTopApp(id: "b", name: "Notes", appPath: nil, memoryBytes: 512 << 20)] },
      readDisks: { [SystemDiskReading(name: "Macintosh HD", isRoot: true, availableBytes: 30_000_000_000, totalBytes: 500_000_000_000)] }
    )
    NotchSystemPage.makeSampler = { SystemSampler(reader: reader, fastIntervalSeconds: 0.2, diskEvery: 3, useMemoryPressureSource: false) }

    // Off by default.
    let notch = WorkspaceNotch()
    defer { notch.hide() }
    try check(!hub.showsSystemPage && WorkspaceNotch.Destination.all.count == 7, "off by default, and not among the pages that are always there")
    _ = notch.showDestination(.system, in: geometry, store: store)
    try check(notch.destination == .home && !(notch.page is NotchSystemPage), "while off, System opens the Workspace page")
    try check(!buttons(notch).contains { $0.accessibilityLabel() == "System" }, "while off, no System button")
    notch.hide()
    hub.openedSection(.system)
    let again = OrbitWorkspace()
    again.connect(defaults: defaults)
    try check(defaults.string(forKey: "OrbitNotchSection") == "system" && again.lastSection == .system, "the saved section reads back")
    try check(made.withLock { $0.reads } == 0, "nothing was read while off")

    // On, also on narrow screens.
    hub.showsSystemPage = true
    for width: CGFloat in [480, 640, 1020] {
      let narrow = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: width, height: 800), menuBarHeight: 32, notchWidth: 180)
      for page in [WorkspaceNotch.Destination.home, .clipboard, .system] {
        _ = notch.showDestination(page, in: narrow, store: store)
        let row = buttons(notch)
        try check((notch.railFrame?.width ?? .infinity) <= width && row.allSatisfy { $0.frame.width >= 27 }
                    && zip(row, row.dropFirst()).allSatisfy { $1.frame.minX >= $0.frame.maxX }, "the bar fits \(Int(width)) pt on \(page.name)")
      }
    }
    notch.hide()

    // Open: the first reading has a dash for the CPU, the second a figure.
    made.withLock { $0.cpu = 0 }
    _ = notch.showDestination(.system, in: geometry, store: store)
    guard let page = notch.page as? NotchSystemPage else { throw Failure(reason: "no System page") }
    try check(buttons(notch).first { $0.accessibilityLabel() == "System" }?.menu == nil, "the System button has no Library menu")
    try await wait("first reading") { page.snapshot != nil }
    try check(page.snapshot?.cpu == .pending, "the first CPU reading is a dash")
    try check(sections(page).map { $0.accessibilityLabel() } == ["This Mac", "CPU", "GPU", "RAM", "Disk"], "five sections in order")
    let views = sections(page)
    func said(_ label: String) -> String { sections(page).first { $0.accessibilityLabel() == label }?.accessibilityValue() as? String ?? "" }
    try check(said("CPU") == "Apple M1 Pro, measuring", "VoiceOver: CPU measuring", said("CPU"))
    try await wait("second reading") { page.snapshot?.cpu != .pending }
    try check(said("CPU") == "Apple M1 Pro, 28 percent", "VoiceOver: CPU", said("CPU"))
    try check(said("This Mac") == "macOS 27.3, up 2d 18h", "VoiceOver: This Mac", said("This Mac"))
    try check(said("RAM") == "16.0 GB, 74 percent used, used 11.9 GB, available 4.1 GB, swap 2.0 of 3.0 GB, most used by your apps Safari 3.0 GB, Notes 512 MB",
              "VoiceOver: RAM in one sentence", said("RAM"))
    try check(said("Disk") == "Macintosh HD 30.0 GB free of 500 GB, 94 percent used", "VoiceOver: Disk", said("Disk"))
    try check(zip(views, sections(page)).allSatisfy { $0 === $1 }, "sections keep their views between readings")
    try check(notch.surface?.contentView?.bounds.height == page.height(for: 460), "the notch fits the page")
    try check(descendants(page).allSatisfy { !($0 is NSButton) }, "no buttons")
    try await Task.sleep(for: .seconds(1))
    let graphics = graphicsMemory()
    try check(graphics < 2, "drawing the page doesn't load Metal into the app", String(format: "%.2f MB of graphics memory", graphics))

    // Larger text is taller; without a GPU figure the section goes.
    let normal = page.height(for: 460)
    page.textScaleOverride = 1.35
    try check(page.height(for: 460) > normal * 1.25, "larger text makes the page taller")
    page.textScaleOverride = nil
    made.withLock { $0.gpu = false }
    try await wait("GPU gone") { page.snapshot?.graphics == nil }
    try check(sections(page).map { $0.accessibilityLabel() } == ["This Mac", "CPU", "RAM", "Disk"], "no GPU figure, no GPU section")
    try check(page.height(for: 460) < normal && notch.surface?.contentView?.bounds.height == page.height(for: 460), "the notch follows")
    made.withLock { $0.gpu = true }

    // Every reason to pause must end before it reads again.
    page.setPaused(true, reason: .screenLocked)
    try check(!page.isSampling && page.snapshot == nil, "screen lock stops it at once")
    page.setPaused(true, reason: .displayAsleep)
    page.setPaused(false, reason: .screenLocked)
    try check(!page.isSampling, "still paused while the display sleeps")
    made.withLock { $0.pressure = .warning }
    page.setPaused(false, reason: .displayAsleep)
    try await wait("reading again") { page.snapshot != nil }
    try check(said("RAM").contains("memory is getting short"), "VoiceOver says when memory is short", said("RAM"))

    // The messages macOS sends for it. Those of NSWorkspace stay inside this process; the lock's would reach
    // other apps, so its two methods are called instead.
    func send(_ name: Notification.Name) { NSWorkspace.shared.notificationCenter.post(name: name, object: nil) }
    func lock(_ name: String) { page.perform(NSSelectorFromString(name)) }
    func pauses(_ what: String, _ begin: () -> Void, _ end: () -> Void) throws {
      try check(page.isSampling, "reading before: " + what)
      begin()
      try check(!page.isSampling, "stops: " + what)
      end()
      try check(page.isSampling, "goes on after: " + what)
    }
    try pauses("the display sleeps", { send(NSWorkspace.screensDidSleepNotification) }, { send(NSWorkspace.screensDidWakeNotification) })
    try pauses("the Mac sleeps", { send(NSWorkspace.willSleepNotification) }, { send(NSWorkspace.didWakeNotification) })
    try pauses("another user", { send(NSWorkspace.sessionDidResignActiveNotification) }, { send(NSWorkspace.sessionDidBecomeActiveNotification) })
    try pauses("the lock", { lock("screenLocked") }, { lock("screenUnlocked") })
    // One half of a pair is missing.
    try pauses("the Mac sleeps, only the display says it is awake", { send(NSWorkspace.willSleepNotification) },
               { send(NSWorkspace.screensDidWakeNotification) })
    try pauses("everything at once, only the unlock comes", {
      send(NSWorkspace.willSleepNotification); send(NSWorkspace.screensDidSleepNotification)
      send(NSWorkspace.sessionDidResignActiveNotification); lock("screenLocked")
    }, { lock("screenUnlocked") })
    // Awake again behind the lock: not yet.
    lock("screenLocked")
    send(NSWorkspace.willSleepNotification)
    send(NSWorkspace.didWakeNotification)
    send(NSWorkspace.screensDidWakeNotification)
    try check(!page.isSampling, "no reading behind the lock")
    lock("screenUnlocked")

    // Closed: nothing is read, and nothing is kept.
    notch.hide()
    try check(!page.isSampling && page.snapshot == nil && sections(page).isEmpty, "closing stops it and forgets the figures")
    try await Task.sleep(for: .milliseconds(100))
    let before = made.withLock { $0.reads }
    try await Task.sleep(for: .seconds(10))
    try check(made.withLock { $0.reads } == before, "no reading in the 10 s after closing")

    // Switched off while open.
    _ = notch.showDestination(.system, in: geometry, store: store)
    let open = notch.page as? NotchSystemPage
    try check(open?.isSampling == true, "it reads again when opened again")
    hub.showsSystemPage = false
    try check(notch.destination == .home && open?.isSampling == false, "the switch closes the open page and stops it")
    try check(!buttons(notch).contains { $0.accessibilityLabel() == "System" }, "its button is gone")
    notch.hide()

    // A closed page is let go.
    hub.showsSystemPage = true
    weak var gone: NotchSystemPage?
    func openAndClose() async throws {
      _ = notch.showDestination(.system, in: geometry, store: store)
      gone = notch.page as? NotchSystemPage
      try await wait("a reading before closing") { gone?.snapshot?.cpu != nil }
      notch.hide()
    }
    try await openAndClose()
    try await wait("the closed page to be let go") { gone == nil }
    try check(gone == nil, "a closed page is let go")

    // Colours: every accent reads on black, also the light themes' dark ones.
    for design in LibraryDesign.allCases {
      for light in [true, false] {
        let ink = SystemInk(accent: LibraryTheme.make(design, light: light).colors.accent, strong: false)
        try check([ink.cool, ink.warm, ink.alert, ink.quiet].allSatisfy { SystemInk.contrastOnBlack($0) >= 4.5 },
                  "\(design.displayName) \(light ? "light" : "dark"): at least 4.5:1 on black")
      }
    }

    // The switch in Settings.
    hub.showsSystemPage = true
    let settings = OrbitSettingsViewController(settings: AppSettings(defaults: defaults), onRevealFolder: { _ in })
    settings.select(.general)
    settings.view.frame = NSRect(x: 0, y: 0, width: 760, height: 640)
    settings.view.layoutSubtreeIfNeeded()
    func toggle() -> NSSwitch? {
      descendants(settings.view).compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == "System page in the notch" }
    }
    try check(toggle()?.state == .on, "Settings shows the switch on")
    toggle()?.performClick(nil)
    try check(!hub.showsSystemPage, "the switch turns the page off")
    toggle()?.performClick(nil)
    try check(hub.showsSystemPage, "and on again")
    print("PASS SystemPageAppProbe")
  }
}
