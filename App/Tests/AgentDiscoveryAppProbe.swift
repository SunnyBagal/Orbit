import AppKit

/// No real process enumeration, app activation or provider files.
@main
@MainActor
enum AgentDiscoveryAppProbe {
  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    typealias Node = AgentProcess
    func node(_ pid: Int32, _ parent: Int32, _ tty: Int32?, _ name: String, birth: UInt64? = nil) -> Node {
      Node(id: .init(pid: pid, birth: birth ?? UInt64(pid)), parent: parent, terminal: tty, name: name)
    }
    let host = AgentHost(id: .init(pid: 2, birth: 2), name: "Editor", bundle: "example.editor")
    let tree = [
      node(2, 1, nil, "Editor"), node(3, 2, 20, "zsh"), node(4, 3, 20, "claude"),
      node(5, 4, 20, "sh"), node(6, 5, 20, "codex"), node(7, 4, 20, "claude"),
      node(8, 4, 21, "tmux"), node(9, 8, 21, "codex"), node(10, 3, 20, "codex"),
      node(11, 1, 45, "gemini"), node(12, 404, nil, "claude"),
      node(13, 2, nil, "claude"), node(14, 13, nil, "claude"), node(15, 2, nil, "codex"),
      node(16, 2, 30, "node"), node(17, 2, 31, "ssh"), node(18, 2, 32, "codex-helper"),
      node(19, 2, nil, "tmux"), node(20, 19, 33, "opencode"), node(21, 1, nil, "Claude"),
      node(22, 23, 44, "codex"), node(23, 2, 44, "claude"), node(24, 24, 40, "copilot")
    ]
    for (program, provider) in [("grok", "Grok"), ("aider", "Aider"), ("amp", "Amp"), ("goose", "Goose")] {
      let sample = [node(2, 1, nil, "Editor"), node(3, 2, 7, program), node(4, 3, 7, program),
                    node(5, 2, nil, program), node(6, 2, 8, program + "-helper")]
      let detected = AgentSnapshot.classify(sample, hosts: [2: host])
      precondition(detected.sessions.map(\.agent) == [provider] && detected.sessions[0].id.pid == 3)
      precondition(detected.presence.map(\.label) == [provider + " running in Editor"])
    }
    // A spare and a detached worker look alike, even one shell removed.
    let workers = [
      node(2, 1, nil, "Editor"), node(3, 2, nil, "claude"),
      node(4, 3, 21, "claude"), node(5, 3, nil, "sh"), node(6, 5, 22, "claude"),
      node(7, 2, 23, "zsh"), node(8, 7, 23, "claude")
    ]
    let background = AgentSnapshot.Presence(agent: "Claude", host: nil)
    let detached = AgentSnapshot.classify(workers, hosts: [:])
    precondition(detached.sessions.map { $0.id.pid } == [8])
    precondition(detached.presence == [background] && background.label == "Claude running in the background")
    let owned = AgentSnapshot.classify(workers, hosts: [2: host])
    precondition(owned.sessions.map { $0.id.pid } == [8] && owned.sessions[0].host == host)
    precondition(owned.presence == [.init(agent: "Claude", host: host), background])
    let mixed = AgentSnapshot.classify(workers + [node(9, 3, 24, "codex")], hosts: [:])
    precondition(mixed.presence == [background, .init(agent: "Codex", host: nil)])
    // Stop at the app even if an agent originally launched that app.
    let boundary = AgentSnapshot.classify([node(10, 1, nil, "claude"), node(11, 10, nil, "Editor"),
      node(12, 11, 25, "sh"), node(13, 12, 25, "codex")],
      hosts: [11: AgentHost(id: .init(pid: 11, birth: 11), name: host.name, bundle: host.bundle)])
    precondition(boundary.sessions.map { $0.id.pid } == [13] && boundary.presence.isEmpty)
    let result = AgentSnapshot.classify(tree, hosts: [2: host])
    precondition(result.sessions.map { $0.id.pid }.sorted() == [4, 9, 10, 11, 20, 22, 23, 24])
    precondition(result.sessions.first { $0.id.pid == 9 }?.host == host)
    precondition(result.sessions.filter { $0.host == nil }.map { $0.id.pid }.sorted() == [11, 22, 24])
    precondition(result.presence.map(\.agent) == ["Claude", "Codex"])
    precondition(result.presence.allSatisfy { $0.host == host })
    precondition(result == AgentSnapshot.classify(tree.reversed(), hosts: [2: host]))
    let stale = AgentSnapshot.classify([node(2, 1, nil, "Editor", birth: 1), node(3, 2, nil, "claude")], hosts: [2: host])
    precondition(stale.presence.isEmpty)
    func folder(_ name: String) -> String? {
      Array(name.utf8).withUnsafeBytes { AgentSnapshot.basename($0[...]) }
    }
    precondition(folder("/private/parent/Leaf") == "Leaf")
    precondition(folder("/") == nil && folder("relative") == nil && folder("/bad\nline") == nil)
    precondition(folder("/bad\u{202E}name") == nil && folder("/" + String(repeating: "x", count: 161)) == nil)
    precondition(AgentDiscovery.interval(visible: true, onBattery: true, idle: false) == 5)
    precondition(AgentDiscovery.interval(visible: true, onBattery: false, idle: false) == 5)
    precondition(AgentDiscovery.interval(visible: false, onBattery: true, idle: false) == 30)
    precondition(AgentDiscovery.interval(visible: false, onBattery: false, idle: false) == 10)
    for (visible, battery) in [(true, true), (true, false), (false, true), (false, false)] {
      precondition(AgentDiscovery.interval(visible: visible, onBattery: battery, idle: true) == 30)
    }
    verifySchedule()
    let suite = "OrbitDiscoveryProbe." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace()
    hub.connect(defaults: defaults)
    let now = Date(timeIntervalSince1970: 60)
    let timers = (0..<100).map { _ in
      WatchSession(app: "Timer", bundle: "example.timer", agent: nil, started: now, resumed: now)
    }
    hub.update(activity: true) { $0.sessions = Array(timers.dropLast()) }
    let before = defaults.data(forKey: "OrbitWorkspace.v1")
    var changes = 0
    hub.onChange = { _ in changes += 1 }
    hub.agentCompleted = { _ in preconditionFailure("Process exit is not completion") }
    hub.applyDiscovery(result, at: now)
    hub.applyDiscovery(result, at: now)
    precondition(changes == 1 && before == defaults.data(forKey: "OrbitWorkspace.v1"))
    precondition(hub.data.sessions.count == 107 && hub.agentPresence.count == 2)
    hub.insertManual(timers[99])
    precondition(hub.data.sessions.count == 108) // A new timer never evicts a detected row.
    let saved = try JSONDecoder().decode(WorkspaceRecord.self, from: defaults.data(forKey: "OrbitWorkspace.v1")!)
    precondition(saved.sessions.count == 100 && Set(saved.sessions.map(\.id)) == Set(timers.map(\.id)))
    let first = hub.automatic.first { $0.value.id.pid == 4 }!.key
    hub.change(first, to: .success)
    precondition(hub.data.sessions.first { $0.id == first }?.state == .running)
    var replacement = AgentSnapshot.classify([node(4, 1, 20, "claude", birth: 5)], hosts: [:])
    replacement.sessions[0].project = "Leaf"
    hub.applyDiscovery(replacement, at: now)
    let ended = hub.data.sessions.first { $0.id == first }!
    precondition(ended.state == .ended && ended.elapsed(at: now.addingTimeInterval(60)) < 61)
    let live = hub.data.sessions.filter { $0.agent != nil && $0.finished == nil }
    precondition(live.count == 1 && live[0].id != first && !hub.canContact(live[0].id))
    precondition(hub.agentPresence.isEmpty && hub.agents.updated.isEmpty)
    hub.update(activity: true) { $0.sessions.removeAll { $0.finished != nil } }
    precondition(hub.automatic.count == 1)
    hub.applyDiscovery(replacement, at: now)
    precondition(hub.automatic[live[0].id]?.project == "Leaf")
    precondition(hub.showsRunningAgents && hub.showsAgentProjects)
    hub.applyDiscovery(AgentSnapshot(), at: now)
    hub.applyDiscovery(replacement, at: now)
    precondition(hub.automatic.count == 2)
    hub.showsAgentProjects = false
    hub.applyDiscovery(replacement, at: now) // A stale result must not restore the name.
    precondition(!hub.showsAgentProjects && hub.automatic.values.allSatisfy { $0.project == nil })
    hub.showsRunningAgents = false
    hub.applyDiscovery(result, at: now)
    precondition(!hub.showsRunningAgents && hub.agentPresence.isEmpty && hub.automatic.isEmpty)
    hub.stopDiscovery()
    precondition(hub.automatic.isEmpty && hub.data.sessions.count == 100)
    try verifyPage(host: host)
    print("PASS Agent discovery trees, lifecycle, privacy, cadence and Library rows")
  }

  private final class Schedule {
    var uptime: TimeInterval = 1_000
    var sweeps = 0
    var received = 0
    var pageOpen = false
    var paused = false
  }

  /// Regular sweeps happen only when a clipboard poll finds the last one old enough. The sweep
  /// itself is a stand-in, and the real app and window notifications are disconnected.
  private static func verifySchedule() {
    let state = Schedule()
    let discovery = AgentDiscovery(prepare: { _ in state.sweeps += 1; return { AgentSnapshot() } }, uptime: { state.uptime })
    discovery.start(projects: false, pageOpen: { state.pageOpen }, paused: { state.paused }) { _ in state.received += 1 }
    defer { discovery.stop() }
    NSWorkspace.shared.notificationCenter.removeObserver(discovery)
    NotificationCenter.default.removeObserver(discovery)
    func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
    /// Waits for a sweep on its way, then says how many there have been.
    func sweeps() -> Int {
      let end = Date(timeIntervalSinceNow: 5)
      while state.received < state.sweeps, Date() < end { run(0.01) }
      precondition(state.received == state.sweeps)
      return state.sweeps
    }
    func poll(after seconds: TimeInterval, idle: Bool) -> Int {
      state.uptime += seconds
      discovery.poll(idle: idle)
      return sweeps()
    }
    // The first sweep follows the launch burst. A poll during the burst adds none.
    precondition(poll(after: 100, idle: false) == 0)
    run(0.3)
    precondition(sweeps() == 1)
    precondition(poll(after: 9, idle: false) == 1 && poll(after: 21, idle: false) == 2)
    state.pageOpen = true
    precondition(poll(after: 4, idle: false) == 2 && poll(after: 1, idle: false) == 3)
    // After a minute without input even an open page waits 30 seconds.
    precondition(poll(after: 29, idle: true) == 3 && poll(after: 1, idle: true) == 4)
    // An app event sweeps at once, but not behind a locked or sleeping screen. The first poll
    // after that makes up for it.
    discovery.refresh()
    run(0.3)
    precondition(sweeps() == 5)
    state.paused = true
    discovery.refresh()
    run(0.3)
    precondition(sweeps() == 5)
    state.paused = false
    precondition(poll(after: 0, idle: true) == 6 && poll(after: 1, idle: true) == 6)
  }

  private static func verifyPage(host: AgentHost) throws {
    let hub = OrbitWorkspace.shared
    let suite = "OrbitDiscoveryPage." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    hub.connect(defaults: defaults)
    let session = AgentSnapshot.Session(id: .init(pid: 7, birth: 45_000_000), agent: "Claude", host: host, project: "Fixture")
    let presence = AgentSnapshot.Presence(agent: "Codex", host: host)
    let background = AgentSnapshot.Presence(agent: "Claude", host: nil)
    let now = Date(timeIntervalSince1970: 60)
    hub.applyDiscovery(AgentSnapshot(sessions: [session], presence: [presence, background]), at: now)
    let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
    defer { page.stop(); hub.stopDiscovery() }
    page.show(agents: true)
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    func labels() -> [String] {
      descendants(page).compactMap { ($0 as? SessionRow)?.accessibilityLabel() }
    }
    func buttons() -> [String] { descendants(page).compactMap { ($0 as? StudyButton)?.title } }
    precondition(labels().count == 3 && hub.data.sessions.count == 1)
    precondition(descendants(page).contains { ($0 as? NSTextField)?.stringValue == "1 session" })
    let worker = descendants(page).compactMap { $0 as? SessionRow }.first { $0.accessibilityLabel() == background.label }
    precondition(worker?.isEnabled == false && worker?.run == nil)
    // Exactly this: nobody told since when it works, and its process's age says nothing about the work.
    precondition(labels().contains("Fixture, Claude · Editor, Running"), labels().joined(separator: "; "))
    precondition(labels().contains("Codex running in Editor, Open app"))
    precondition(buttons().contains("Open app") && !buttons().contains("Pause") && !buttons().contains("Stop"))
    precondition(hub.data.sessions[0].method == "Automatic")
    hub.showsAgentProjects = false
    page.refresh()
    precondition(!labels().contains { $0.contains("Fixture") })
    hub.applyDiscovery(AgentSnapshot(), at: now)
    page.refresh()
    // How long ago it ended, counted from the end above, and not the 15 seconds its process had run.
    func since() -> String { "Claude, Editor, Ended, about \(Int(Date().timeIntervalSince(now)) / 86_400)d" }
    let early = since(), said = labels(), late = since() // two, as midnight can come between them
    precondition(said == [early] || said == [late], said.joined(separator: "; "))
    precondition(!said[0].hasSuffix("about 15s") && !said[0].hasSuffix("00:00:15"), said[0])
    precondition(!buttons().contains("Open app"))
    hub.showsRunningAgents = false
    page.refresh()
    precondition(labels().isEmpty)
  }
}
