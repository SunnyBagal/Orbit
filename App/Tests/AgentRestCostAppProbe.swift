import AppKit
import Darwin

/// How often the closed notch wakes Orbit while one agent works and nothing changes. Uses only what the app has had
/// since before the moving icon, so the same file measures an earlier commit. Made-up agent, offscreen panels.
@main @MainActor
enum AgentRestCostAppProbe {
  private actor Source: AgentAdapter {
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport]
    init(_ waiting: [AgentReport]) { self.waiting = waiting }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
    func close() async {}
  }

  private static func usage() -> (wakes: UInt64, cpu: Double) {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) { p in
      p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    var base = mach_timebase_info_data_t()
    mach_timebase_info(&base)
    let ns = Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom)
    return (info.ri_interrupt_wkups + info.ri_pkg_idle_wkups, ns / 1e6)
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let now = Date()
    let source = Source([AgentReport(provider: "Claude", key: NativeKey(provider: "Claude", digest: "1"),
      state: Fact(value: .working, source: .herdr, at: now), started: Fact(value: now, source: .herdr, at: now))])
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } })) { _ in [source] }
    hub.connect(defaults: UserDefaults(suiteName: "orbit-rest-cost-" + UUID().uuidString)!)
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    hub.pollDiscovery(idle: false)
    let end = Date(timeIntervalSinceNow: 5)
    while hub.data.sessions.isEmpty, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    guard hub.data.sessions.count == 1 else { print("FAIL no agent"); exit(1) }
    let rest = AgentDashboardRest(hub: hub)
    let seconds = 20.0
    func measure(_ name: String) {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
      let a = usage()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
      let b = usage()
      print(String(format: "COST %@ wakes=%.2f/s cpu=%.3f ms/s", name, Double(b.wakes - a.wakes) / seconds, (b.cpu - a.cpu) / seconds))
    }
    for round in 1...3 {
      rest.configure([])
      measure("nothing-\(round)")
      rest.configure([NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)])
      guard rest.current?.count == 1 else { print("FAIL no badge"); exit(1) }
      measure("badge-\(round)")
    }
    print("PASS closed notch at rest measured")
  }
}
