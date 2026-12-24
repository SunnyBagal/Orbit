import AppKit
import ClipCore
import ClipCoreTestSupport

/// A started timer must not wake the Mac by itself. At rest its clock moves on the clipboard check's
/// wake, and a page's clock runs only while its window can be seen. Synthetic sessions, counted ticks.
@main
@MainActor
enum TimerClockAppProbe {
  private static var failures: [String] = []

  private static func check(_ passed: Bool, _ what: String) {
    if !passed { failures.append(what) }
  }

  private static func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "OrbitTimerClock." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("timer-clock"))
    verifyRest(hub)
    verifyPicture()
    verifyCheck(store)
    verifyPages(hub, store)
    guard failures.isEmpty else {
      FileHandle.standardError.write(Data(failures.map { "FAIL " + $0 + "\n" }.joined().utf8))
      exit(1)
    }
    print("PASS A timer at rest shares the clipboard check's wake, and page clocks stop with their window")
  }

  private static let geometry = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900),
                                              menuBarHeight: 32, notchWidth: 200, panelSize: NSSize(width: 440, height: 473))

  private static func timer(started: Date, agent: String? = nil) -> WatchSession {
    WatchSession(app: "Editor", bundle: "example.editor", agent: agent, started: started, resumed: started)
  }

  // MARK: The closed notch

  private static func verifyRest(_ hub: OrbitWorkspace) {
    let start = Date()
    var time = start, ticks: [TimeInterval] = [], polled = true, asleep = false
    let rest = AgentDashboardRest(hub: hub, now: { time }, sleep: { delay in
      ticks.append(delay)
      try await Task.sleep(for: .seconds(60))
    })
    rest.polled = { polled }
    rest.asleep = { asleep }
    hub.update(activity: true) { $0.sessions = [timer(started: start)] }
    defer { rest.configure([]); hub.update(activity: true) { $0.sessions = [] } }
    /// What the clock reads after a clipboard check at `seconds`.
    func shown(_ seconds: TimeInterval) -> String {
      time = start.addingTimeInterval(seconds)
      rest.poll()
      return rest.current?.timer ?? "nothing"
    }
    rest.configure([geometry])
    run(0.1)
    check(ticks.isEmpty, "a timer at rest keeps no clock of its own, found \(ticks.count)")
    check(shown(0.5) == "00:00" && shown(1) == "00:01" && shown(1.5) == "00:01" && shown(2) == "00:02",
          "the clock moves each second at the active rate")
    // The new time is on the layer before the check returns, so the redraw needs no wake of its own.
    var paints = 0
    let panel = NSApp.windows.first { $0.isVisible && $0.contentView is NotchDrawing }
    let drawing = NotchDrawing { paints += 1; rest.current?.draw($0) }
    panel?.contentView = drawing
    drawing.display()
    /// What the layer holds, as pixels at twice the size.
    func pixels() -> [UInt8] {
      guard let layer = drawing.layer else { return [] }
      let wide = Int(layer.bounds.width) * 2, high = Int(layer.bounds.height) * 2
      var bytes = [UInt8](repeating: 0, count: wide * high * 4)
      bytes.withUnsafeMutableBytes { raw in
        guard let context = CGContext(data: raw.baseAddress, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.scaleBy(x: 2, y: 2)
        layer.render(in: context)
      }
      return bytes
    }
    func difference(_ a: [UInt8], _ b: [UInt8]) -> Int { a.count == b.count ? zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 255 : 255 }
    let old = pixels(), first = drawing.layer?.contents as AnyObject?
    check(first != nil && paints > 0, "the closed notch has a first picture")
    paints = 0
    _ = shown(3)
    check(paints == 1, "the new time is drawn during the check, found \(paints)")
    check(drawing.layer?.contents as AnyObject? !== first, "the new picture is on the layer during the check")
    _ = shown(3.5)
    check(paints == 1, "a check in the same second draws nothing, found \(paints)")
    let new = pixels()
    check(difference(old, new) > 100, "the picture shows another time")
    // The same second drawn the window's usual way looks the same.
    paints = 0
    drawing.needsDisplay = true
    drawing.display()
    let usual = pixels()
    check(paints > 0, "the window can still draw it")
    print("NOTE largest difference from the usual drawing: \(difference(new, usual)) of 255")
    check(difference(new, usual) <= 8, "the picture looks as it did, found \(difference(new, usual))")
    verifyBadges(hub, start, drawing, shown, pixels, difference)
    check(shown(4) == "00:04" && shown(6) == "00:06", "the clock is right at the idle rate")
    check(shown(3_599) == "59:59" && shown(3_600) == "1h00" && shown(3_661) == "1h01", "the clock is right past an hour")
    run(0.1)
    check(ticks.isEmpty, "checks start no clock")

    // Locked or asleep: no check and no clock. The time counts on and shows at once afterwards.
    polled = false
    asleep = true
    rest.refresh()
    run(0.1)
    check(ticks.isEmpty, "a locked screen keeps no clock")
    polled = true
    asleep = false
    time = start.addingTimeInterval(7_260)
    rest.refresh()
    check(rest.current?.timer == "2h01", "the clock is right after a lock")

    // A pause doesn't count.
    hub.update(activity: true) { $0.sessions[0].change(to: .paused, at: start.addingTimeInterval(7_260)) }
    rest.refresh()
    check(rest.current == nil && shown(9_000) == "nothing", "a paused timer leaves the notch")
    hub.update(activity: true) { $0.sessions[0].change(to: .running, at: start.addingTimeInterval(9_000)) }
    rest.refresh()
    check(shown(9_060) == "2h02", "a pause doesn't count")

    // What covers the notch still hides the clock, and a check doesn't bring it back early.
    rest.blocked = { true }
    check(shown(9_120) == "nothing" && shown(9_122) == "nothing", "an open notch hides the clock")
    rest.blocked = { false }
    rest.refresh()
    check(rest.current?.timer == "2h03", "the clock is right when the notch closes")

    // Nothing checks the clipboard, so the timer needs its own clock.
    hub.update(activity: true) { $0.sessions = [timer(started: time)] }
    polled = false
    rest.refresh()
    run(0.1)
    check(ticks == [1], "without a clipboard check the timer keeps its own clock, found \(ticks)")
  }

  /// An agent and a request stay beside the clock while it moves.
  private static func verifyBadges(_ hub: OrbitWorkspace, _ start: Date, _ drawing: NotchDrawing, _ shown: (TimeInterval) -> String,
                                   _ pixels: () -> [UInt8], _ difference: ([UInt8], [UInt8]) -> Int) {
    let agent = timer(started: start, agent: "Claude")
    var asking = timer(started: start, agent: "Codex")
    asking.change(to: .attention, at: start)
    hub.update(activity: true) { $0.sessions = [timer(started: start), agent, asking] }
    defer { hub.update(activity: true) { $0.sessions = [timer(started: start)] } }
    _ = shown(3.6)
    drawing.needsDisplay = true
    drawing.display()
    let before = pixels()
    check(shown(3.9) == "00:03" && shown(4) == "00:04", "the clock moves beside an agent and a request")
    let moved = pixels()
    check(difference(before, moved) > 100, "the new time is painted beside an agent and a request")
    drawing.needsDisplay = true
    drawing.display()
    check(difference(moved, pixels()) <= 8, "an agent and a request look as they did beside the new time, found \(difference(moved, pixels()))")
    // The clock's half is what changed; the badges' half is the same picture.
    let wide = Int(drawing.bounds.width) * 2, half = wide / 2
    let left = { (bytes: [UInt8]) in bytes.enumerated().filter { ($0.offset / 4) % wide < half }.map(\.element) }
    check(difference(left(before), left(moved)) <= 8, "the badges stay as they were when the clock moves")
    /// Colour, not the opaque ground, between two places across the notch.
    func inked(_ from: CGFloat, _ to: CGFloat) -> Bool {
      moved.enumerated().contains { $0.offset % 4 < 3 && $0.element > 100 && (Int(from * 2)..<Int(to * 2)).contains(($0.offset / 4) % wide) }
    }
    check(inked(4, 36), "the request is painted beside the clock")
    check(inked(45, 61), "the agent's logo is painted beside the clock")
  }

  /// A subview that shows must not end up in the picture below it.
  private static func verifyPicture() {
    let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 80, height: 30), styleMask: .borderless, backing: .buffered, defer: false)
    let drawing = NotchDrawing { NSColor.black.setFill(); $0.fill() }, icon = NSView(frame: NSRect(x: 5, y: 5, width: 15, height: 15))
    drawing.addSubview(icon)
    window.contentView = drawing
    drawing.display()
    let first = drawing.layer?.contents as AnyObject?
    check(first != nil, "a drawing has a first picture")
    drawing.redraw()
    check(drawing.layer?.contents as AnyObject? === first, "a moving icon is never copied into the picture")
    icon.isHidden = true
    drawing.redraw()
    check(drawing.layer?.contents as AnyObject? !== first, "without an icon the picture is replaced at once")
  }

  private static func verifyCheck(_ store: ClipStore) {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let capture = CaptureService(store: store, pasteboard: board)
    var checks = 0
    capture.onTick = { _ in checks += 1 }
    check(!capture.isPolling, "nothing checks before the start")
    capture.start()
    check(capture.isPolling, "the clipboard check runs")
    run(2.6)
    check(checks > 0, "each check reports")
    capture.stop()
    check(!capture.isPolling, "nothing checks after the stop")
  }

  // MARK: Pages

  private static func verifyPages(_ hub: OrbitWorkspace, _ store: ClipStore) {
    var ticks = 0, seen = true
    PageClock.canBeSeen = { _ in seen }
    PageClock.sleep = { _ in
      ticks += 1
      try await Task.sleep(for: .milliseconds(20))
    }
    let app = OrbitApp { _, _, _, _ in preconditionFailure("Unexpected paste") }
    app.configureHistoryPanels(store: store, geometry: geometry)
    hub.update(activity: true) { $0.sessions = [timer(started: Date().addingTimeInterval(-65))] }
    defer { hub.update(activity: true) { $0.sessions = [] } }
    func count() -> Int {
      ticks = 0
      run(0.3)
      return ticks
    }
    func show(_ window: NSWindow, _ on: Bool) {
      seen = on
      NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }
    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    func reads(_ clock: String, in window: NSWindow) -> Bool {
      window.contentView.map(views)?.contains { $0.accessibilityLabel()?.contains(clock) == true } == true
    }
    func follow(_ window: NSWindow, _ name: String) {
      check(count() > 3, name + ": the clock runs while it can be seen")
      show(window, false)
      check(count() == 0, name + ": the clock stops when the window is covered")
      ticks = 0
      show(window, true)
      check(ticks == 0, name + ": the page is right before the first tick")
      check(count() > 3, name + ": the clock runs again")
      show(window, true)
      let once = count()
      check(once < 25, name + ": one clock, not two, found \(once)")
    }

    hub.open?(.activity)
    run(0.5)
    guard let library = NSApp.windows.first(where: { $0.isVisible && !($0 is NSPanel) }) else {
      check(false, "the Library opens")
      return
    }
    follow(library, "Library")
    // The time that passed behind a cover shows at once, without waiting for a tick.
    show(library, false)
    _ = count()
    hub.age(by: 3_600)
    check(!reads("01:01:", in: library), "a covered page rests")
    show(library, true)
    check(reads("01:01:", in: library), "the page is right at once")
    library.close()
    check(count() == 0, "Library: the clock stops on close")

    let notch = app.workspaceNotch
    _ = notch.showDestination(.tool(.activity), in: geometry, store: store)
    if let surface = notch.surface { follow(surface, "Notch") } else { check(false, "the notch page opens") }
    notch.hide()
    check(count() == 0, "Notch: the clock stops on close")
  }
}

private extension OrbitWorkspace {
  /// Moves every start back without telling a page, like time passing behind a covered window.
  func age(by seconds: TimeInterval) {
    let changed = onChange, library = onLibraryChange
    onChange = nil
    onLibraryChange = nil
    update(activity: true) { record in
      for i in record.sessions.indices { record.sessions[i].resumed? -= seconds }
    }
    onChange = changed
    onLibraryChange = library
  }
}
