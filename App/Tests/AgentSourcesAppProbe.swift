import AppKit

/// A source of agents that comes and goes while Orbit runs, as T3 Code does with its switch.
/// Made-up sources, a folder with no T3 Code in it, and a private suite only.
@main @MainActor
enum AgentSourcesAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "MISS ") + what)
  }

  /// Says what it was given, once for each call.
  private actor Source: AgentAdapter {
    nonisolated let source: AgentSource
    private var waiting: [AgentReport]
    private(set) var asked = 0, closed = false
    init(_ source: AgentSource, _ waiting: [AgentReport]) { (self.source, self.waiting) = (source, waiting) }
    func say(_ report: AgentReport) { waiting.append(report) }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] {
      asked += 1
      defer { waiting = [] }
      return waiting
    }
    func close() async { closed = true }
  }

  private static func report(_ source: AgentSource, _ name: String, _ state: AgentSession.State) -> AgentReport {
    let now = Date()
    return AgentReport(provider: name, key: NativeKey(provider: name, digest: name), state: Fact(value: state, source: source, at: now),
                       started: Fact(value: now.addingTimeInterval(-60), source: source, at: now))
  }

  private static func wait(_ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: 5)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    return done()
  }

  private static func get<T: Sendable>(_ value: @escaping @Sendable () async -> T) -> T {
    var result: T?
    Task { @MainActor in result = await value() }
    _ = wait { result != nil }
    return result!
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let defaults = UserDefaults(suiteName: "orbit-agent-sources-" + UUID().uuidString)!

    var herdr: [Source] = [], thread: Source?
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } })) { _ in
      herdr.append(Source(.herdr, [report(.herdr, "Claude", .working)]))
      return ([herdr.last, thread] as [Source?]).compactMap { $0 }
    }
    func words() -> [String] { hub.data.sessions.compactMap { s in s.agent.map { "\($0) \(s.app) \(hub.word(s) ?? "")" } }.sorted() }
    hub.connect(defaults: defaults)
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    hub.pollDiscovery(idle: false)
    check(wait { words() == ["Claude Herdr Working"] }, "one source, one row")

    // T3 Code is switched on.
    let t3 = Source(.t3code, [report(.t3code, "Codex", .waiting)])
    thread = t3
    hub.sourcesChanged()
    check(hub.data.sessions.isEmpty, "nothing said before stays without its source")
    let old = herdr[0]
    check(wait { get { await old.closed } }, "the earlier round is closed")
    hub.pollDiscovery(idle: false)
    check(wait { words() == ["Claude Herdr Working", "Codex T3 Code Needs you"] }, "both sources show, each under its app")
    check(AgentDashboardRest.Chips.waiting(hub.data) == 1, "a waiting thread counts beside the notch")

    // Only the one with news is asked.
    _ = wait { get { await t3.asked } == 1 }
    let now = herdr[1], before = get { await now.asked }
    get { await t3.say(report(.t3code, "Codex", .yourTurn)) }
    hub.ask(only: .t3code)
    check(wait { words().contains("Codex T3 Code Your turn") } && get { await now.asked } == before, "news from one source asks only that one")

    // T3 Code is switched off.
    thread = nil
    hub.sourcesChanged()
    hub.pollDiscovery(idle: false)
    check(wait { words() == ["Claude Herdr Working"] } && AgentDashboardRest.Chips.waiting(hub.data) == 0, "its rows go with it")
    check(get { await t3.closed }, "and it is closed")
    hub.showsRunningAgents = false
    hub.sourcesChanged()
    hub.pollDiscovery(idle: false)
    check(herdr.count == 3 && hub.data.sessions.isEmpty, "while agents are off, a change starts nothing")

    // The real switch, with no T3 Code on this Mac.
    defaults.set(true, forKey: "OrbitShowT3Code")
    var parts = T3CodeAdapter.Parts()
    parts.folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("no-t3")
    let setup = T3CodeSetup(defaults: defaults, parts: parts) { _ in }
    let first = setup.adapter
    setup.renew()
    check(first != nil && setup.adapter != nil && setup.adapter !== first, "agents off and on again: T3 Code has a new adapter")
    let off = T3CodeSetup(defaults: UserDefaults(suiteName: "orbit-agent-sources-" + UUID().uuidString)!, parts: parts) { _ in }
    off.renew()
    check(off.adapter == nil, "but none while its switch is off")
    if failures > 0 { exit(1) }
    print("PASS Sources of agents come, go and wake by themselves")
  }
}
