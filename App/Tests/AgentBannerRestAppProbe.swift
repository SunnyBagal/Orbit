import AppKit

/// With no request in the notch, a clipboard check that moves a timer sets no later wake. A banner that is going still
/// goes, and at once when something covers the notch. Made-up agent, offscreen panels, counted wakes of the main loop.
@main @MainActor
enum AgentBannerRestAppProbe {
  private static var passed = 0, missed = 0
  private static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }

  private actor Source: AgentAdapter {
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport]
    init(_ waiting: [AgentReport]) { self.waiting = waiting }
    func close() async {}
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
  }
  private final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], limits: [AgentLimit] = [], updated: Date? = Date()
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }

  private static func pump(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
  private static let notch = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32,
                                           notchWidth: 200, panelSize: NSSize(width: 440, height: 473))

  /// Wakes of the main loop between 0.2 and 0.6 s after `work`, where the end of a banner's way back falls.
  private static func lateWakes(_ work: () -> Void) -> Int {
    var wakes = 0
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue, true, 0) { _, _ in wakes += 1 }
    work()
    pump(0.2)
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    pump(0.4)
    CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
    return wakes
  }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let start = Date(), source = Source([AgentReport(provider: "Claude", key: NativeKey(provider: "Claude", digest: "1"),
      process: .init(pid: 70_001, birth: UInt64((start.timeIntervalSince1970 - 3600) * 1_000_000)),
      state: Fact(value: .waiting, source: .herdr, at: start), started: Fact(value: start.addingTimeInterval(-3600), source: .herdr, at: start),
      project: Fact(value: "Orbit", source: .herdr, at: start))]), live = Live()
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-banner-rest-" + UUID().uuidString)!)
    hub.live = live
    OrbitWorkspace.shared = hub

    // A started timer and nothing that asks.
    var time = start
    let rest = AgentDashboardRest(hub: hub, now: { time }, sleep: { _ in try await Task.sleep(for: .seconds(600)) })
    rest.polled = { true }
    hub.update(activity: true) { $0.sessions = [WatchSession(app: "Editor", bundle: "example.editor", agent: nil, started: start, resumed: start)] }
    rest.configure([notch])
    pump(1)
    var idle = 0, polled = 0, shown: [String] = []
    for _ in 0..<5 {
      idle += lateWakes {}
      polled += lateWakes { time += 1; rest.poll(); shown.append(rest.current?.timer ?? "nothing") }
    }
    check(Set(shown).count == 5 && !shown.contains("nothing"), "the clock moves at every check", shown)
    check(OrbitMotion.reduceMotion || polled <= idle + 1, "a check sets no later wake: without and with a check", (idle, polled))
    idle = 0; polled = 0
    for _ in 0..<5 {
      idle += lateWakes {}
      polled += lateWakes { _ = rest.banner.update([notch], animated: true) }
    }
    check(polled <= idle + 1, "a banner that isn't there has nothing to take back: without and with a look", (idle, polled))

    // A request comes and goes.
    hub.update(activity: true) { $0.sessions = [] }
    hub.startDiscovery(pageOpen: { true }, paused: { false })
    let end = Date(timeIntervalSinceNow: 5)
    while hub.data.sessions.isEmpty, Date() < end { hub.pollDiscovery(idle: false); pump(0.01) }
    guard let agent = hub.data.sessions.first else { print("FAIL no agent"); exit(1) }
    let banner = AgentRequestBanner(hub: hub)
    func ask() -> OrbitPanel? {
      live.requests = [AgentRequest(id: UUID(), session: agent.id, provider: "Claude", project: "Orbit", kind: .command, tool: "Bash", body: "touch a",
                                    note: nil, asked: Date(), answers: [.deny, .allow], always: nil)]
      check(banner.update([notch], animated: true), "a request shows")
      return banner.panels.first
    }
    func look() -> Bool { banner.update([notch], animated: true) }
    let first = ask()
    pump(0.5)
    live.requests = []
    check(!look() && first?.isVisible == true && banner.panels.isEmpty, "it takes its time to go")
    pump(0.1)
    check(!look() && first?.isVisible == true, "a look on its way back changes nothing")
    pump(0.5)
    check(first?.isVisible == false, "it is gone afterwards")
    let second = ask()
    check(second != nil && second !== first && second?.isVisible == true, "the next request shows")
    pump(0.5)
    live.requests = []
    _ = look()
    pump(0.05)
    _ = look()
    banner.hide()
    check(second?.isVisible == false, "what covers the notch takes a going banner away at once")
    pump(0.5)
    hub.stopDiscovery()
    rest.configure([])
    print("NOTE \(passed) passed, \(missed) missed")
    guard missed == 0 else { print("FAIL"); exit(1) }
    print("PASS no request in the notch, no later wake")
  }
}
