import AppKit

/// An open chart page that nobody touches comes to rest by itself: after half a minute its background stops, no picture is made any more
/// and the screen's clock is let go. The pointer wakes it. That clock doesn't tick for a window out of sight, so it's driven by hand here.
@main @MainActor
enum AgentPageRestAppProbe {
  /// Stands in for the screen's clock.
  private final class Ticks: NSObject {
    @objc var targetTimestamp = 1.0
    @objc func invalidate() {}
  }
  private final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], limits: [AgentLimit] = [], hours: [AgentUsageHour] = []
    var updated: Date? = Date()
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { missed += 1; print("MISS " + what) }
  }
  static func run(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
  static func see(_ yes: Bool, _ window: NSWindow) {
    AgentMotionView.isSeen = { _ in yes }
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
  }
  static func host(_ view: NSView) -> NSWindow {
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    return window
  }

  /// False when it never rests: then the other pages would only take the same time again.
  static func walk(_ name: String, _ pages: AgentPages, _ window: NSWindow) -> Bool {
    let ticks = Ticks(), step = Selector(("step:"))
    func picture() -> AnyObject? { pages.silk.layer?.sublayers?.first?.contents as AnyObject? }
    /// Seconds of the screen's clock until nothing moves any more, 35 at most.
    func drive() -> Double {
      var n = 0
      while pages.moves, n < 1_050 { autoreleasepool { ticks.targetTimestamp += 1.0 / 30; _ = pages.perform(step, with: ticks) }; n += 1 }
      return Double(n) / 30
    }
    guard pages.responds(to: step) else { check(false, "\(name): the page has its step"); return false }
    see(true, window)
    check(pages.week != nil, "\(name): the chart is there")
    check(pages.moves && pages.silk.isMoving, "\(name): seen, it moves")
    let first = picture()
    run(0.5)
    check(pages.moves && pages.silk.isMoving, "\(name): and goes on while its clock stands still")
    for _ in 0..<3 { ticks.targetTimestamp += 1.0 / 30; _ = pages.perform(step, with: ticks) }
    check(first != nil && first !== picture(), "\(name): a tick makes a new picture")
    let first30 = drive()
    check((28...32).contains(first30), "\(name): it rests after half a minute, not after \(first30) s")
    check(!pages.moves && !pages.silk.isMoving, "\(name): then its clock is let go")
    guard !pages.moves else { return false }
    let still = picture()
    run(0.5)
    check(still != nil && still === picture() && !pages.moves, "\(name): at rest no picture is made, and the last one stays")
    guard let moved = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                         context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { check(false, "an event"); return false }
    pages.mouseMoved(with: moved)
    check(pages.moves && pages.silk.isMoving, "\(name): the pointer wakes it")
    let again = drive()
    check((28...32).contains(again), "\(name): and it rests again, not after \(again) s")
    pages.mouseMoved(with: moved)
    see(false, window)
    check(!pages.moves && !pages.silk.isMoving, "\(name): covered, it stops at once")
    return true
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    LibraryWindow.benchOffscreen = true
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in true }
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-page-rest-" + UUID().uuidString)!)
    let live = Live(), hour = Calendar.current.dateInterval(of: .hour, for: Date())!.start
    live.hours = (0..<(29 * 24)).map { AgentUsageHour(hour: hour.addingTimeInterval(Double(-$0) * 3600), tokens: 1_000 + ($0 * 7919) % 900_000) }
    hub.live = live
    OrbitWorkspace.shared = hub
    let notch = AgentDashboard(hub: hub)
    notch.frame = NSRect(x: 0, y: 0, width: 760, height: notch.height(for: 760))
    let first = host(notch)
    notch.refresh()
    let library = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 620)), second = host(library)
    library.show(agents: true)
    for tab in [0, 2, 3] {
      see(true, first)
      notch.tabs.picked?(tab)
      notch.layoutSubtreeIfNeeded()
      guard walk("notch, page \(tab)", notch.pages, first) else { break }
      see(true, second)
      library.tabs.buttons[tab].run?()
      library.layoutSubtreeIfNeeded()
      guard walk("Library, page \(tab)", library.board, second) else { break }
    }
    library.stop()
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS an open chart page rests by itself")
  }
}
