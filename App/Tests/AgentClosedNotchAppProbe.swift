import AppKit
import ClipCore
import ClipCoreTestSupport

/// What the closed notch keeps showing: a request for attention, and badges and timers beside other
/// Orbit windows. Also the end time of an agent that ends behind a locked screen, and the Agents menu.
/// Synthetic sessions. The one real process is a suspended child of this probe that never runs.
@main
@MainActor
enum AgentClosedNotchAppProbe {
  private static var failures: [String] = []

  private static func check(_ passed: Bool, _ what: String) {
    if !passed { failures.append(what) }
  }

  private static func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  private static func wait(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { run(0.02) }
    return done()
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
    let suite = "OrbitClosedNotch." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    verifyAttention(hub)
    try verifyOtherWindows(hub)
    try verifyLockedExit()
    verifyMenu()
    guard failures.isEmpty else {
      FileHandle.standardError.write(Data(failures.map { "FAIL " + $0 + "\n" }.joined().utf8))
      exit(1)
    }
    print("PASS Closed notch attention, other windows, locked exits and the Agents menu")
  }

  private static let geometry = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900),
                                              menuBarHeight: 32, notchWidth: 200, panelSize: NSSize(width: 440, height: 473))

  private static func watch(_ agent: String?, _ state: WatchSession.State = .running, started: Date) -> WatchSession {
    var session = WatchSession(app: "Editor", bundle: "example.editor", agent: agent, started: started, resumed: started)
    session.state = state
    return session
  }

  // MARK: A request for attention

  private static func verifyAttention(_ hub: OrbitWorkspace) {
    var time = Date(), ticks: [TimeInterval] = []
    let start = time
    let rest = AgentDashboardRest(hub: hub, now: { time }, sleep: { delay in
      ticks.append(delay)
      if ticks.count > 3 { try await Task.sleep(for: .seconds(60)) }
      time += delay
      await Task.yield()
      try Task.checkCancellation()
    })
    var regions = 0
    rest.regionChanged = { regions += 1 }
    rest.configure([geometry])
    defer { rest.configure([]) }
    func spoken(_ sessions: [WatchSession]) -> String {
      time = start
      ticks = []
      hub.update(activity: true) { $0.sessions = sessions }
      rest.refresh()
      run(0.1)
      return rest.current?.spoken ?? "nothing"
    }
    func width() -> CGFloat { AgentDashboardRest.region(geometry.notchRect, chips: rest.current).width }

    var asks = watch("Claude", .attention, started: start)
    check(spoken([asks]) == "1 needs attention", "a lone request shows")
    check(ticks.isEmpty, "a lone request keeps no clock")
    check(width() == geometry.notchRect.width + 84, "a lone request fits the usual wings")
    asks.percent = 40
    check(spoken([asks]) == "1 needs attention, Watch 40%", "a request keeps its percentage")
    asks.percent = nil
    let other = watch("Codex", started: start), timer = watch(nil, started: start)
    let both = spoken([asks, other])
    check(both.hasPrefix("1 needs attention, ") && both.hasSuffix("1 agent running, Codex"), "another agent keeps its badge")
    let before = regions
    check(width() > geometry.notchRect.width + 84, "a request beside a badge has its own room")
    let answered = spoken([other])
    check(!answered.contains("attention") && answered.hasSuffix("1 agent running, Codex"), "an answered request leaves")
    check(regions == before + 1, "the hover area follows the request")
    // The request came first, so the timer's clock must be the timer's own.
    var early = asks
    early.accumulated = 7_200
    check(spoken([early, timer, other]).hasPrefix("1 needs attention, Watch 00:0"), "a timer keeps its clock")
    check(ticks.count > 1 && ticks.allSatisfy { $0 == 1 }, "the timer ticks by its own time")
    check(spoken([asks, watch(nil, .attention, started: start)]) == "2 need attention", "requests are counted")

    // The finished card waits behind a request. The badges don't.
    var done = other
    done.change(to: .success, at: start)
    _ = spoken([asks])
    rest.enqueue(done)
    run(0.1)
    check(rest.current != nil, "a request holds back the finished card")
    hub.update(activity: true) { $0.sessions = [] }
    rest.refresh()
  }

  // MARK: Other Orbit windows

  private static func verifyOtherWindows(_ hub: OrbitWorkspace) throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("closed-notch"))
    let app = OrbitApp { _, _, _, _ in preconditionFailure("Unexpected paste") }
    app.configureHistoryPanels(store: store, geometry: geometry)
    let rest = app.workspaceNotch.rest, now = Date()
    hub.update(activity: true) { $0.sessions = [watch(nil, started: now), watch("Codex", started: now)] }
    func shows() -> Bool {
      rest.configure([geometry])
      return rest.current?.timer != nil && rest.current?.count == 1
    }
    check(shows(), "a timer and a badge at rest")

    // A floating shelf and the Paused pill are both panels of this kind.
    let floating = NSPanel(contentRect: NSRect(x: -30000, y: -30000, width: 100, height: 100),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    floating.isReleasedWhenClosed = false
    floating.orderFrontRegardless()
    check(floating.isVisible && shows(), "badges stay beside a floating panel")
    // The finished card is stricter: it waits until the panel is gone, then takes over the badges.
    var done = watch("Codex", started: now)
    done.change(to: .success, at: Date())
    rest.enqueue(done)
    run(1.2)
    check(rest.current != nil, "the finished card waits for a floating panel")
    floating.orderOut(nil)
    rest.enqueue(done)
    check(wait(5) { rest.current == nil }, "the finished card shows once the panel is gone")
    check(wait(8) { rest.current != nil }, "the badges come back after the card")

    hub.openLibrary?()
    let library = NSApp.windows.first { $0.isVisible && !($0 is NSPanel) }
    check(library != nil && shows(), "badges stay while the Library is open")
    library?.close()

    // What covers the notch still hides them.
    _ = app.workspaceNotch.showDestination(.home, in: geometry, store: store)
    rest.configure([geometry])
    check(rest.current == nil, "an open notch hides the badges")
    app.workspaceNotch.hide()
    check(wait(3) { shows() }, "the badges come back when the notch closes")
    rest.configure([])
    hub.update(activity: true) { $0.sessions = [] }
  }

  // MARK: An agent that ends behind a locked screen

  private static func verifyLockedExit() throws {
    // Suspended at launch and killed there, so the program itself never runs.
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED))
    var pid: pid_t = 0
    var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("env"), nil]
    defer { free(arguments[0]) }
    guard posix_spawn(&pid, "/usr/bin/env", nil, &attributes, &arguments, nil) == 0 else { throw CocoaError(.fileNoSuchFile) }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
      kill(pid, SIGKILL)
      throw CocoaError(.fileReadUnknown)
    }
    let id = AgentProcess.ID(pid: pid, birth: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    let session = AgentSnapshot.Session(id: id, agent: "Claude", host: nil, project: nil)

    let suite = "OrbitLockedExit." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    var found = AgentSnapshot(sessions: [session]), locked = false, sweeps = 0
    let discovery = AgentDiscovery(prepare: { _ in sweeps += 1; return { [found] in found } })
    let hub = OrbitWorkspace(discovery: discovery)
    hub.connect(defaults: defaults)
    hub.startDiscovery(pageOpen: { false }, paused: { locked })
    defer { hub.stopDiscovery() }
    NSWorkspace.shared.notificationCenter.removeObserver(discovery)
    NotificationCenter.default.removeObserver(discovery)
    let listed = wait(5) { hub.data.sessions.count == 1 }
    check(listed && hub.data.sessions.first?.finished == nil, "the agent is listed")
    run(0.3)

    locked = true
    let before = sweeps, ended = Date()
    kill(pid, SIGKILL)
    found = AgentSnapshot()
    run(2)
    var status: Int32 = 0
    waitpid(pid, &status, 0)
    check(sweeps == before && hub.data.sessions.first?.finished == nil, "nothing sweeps behind a locked screen")
    locked = false
    hub.pollDiscovery(idle: true)
    check(wait(5) { hub.data.sessions.first?.finished != nil }, "the first poll after it closes the row")
    let finished = hub.data.sessions.first?.finished ?? .distantFuture
    check(abs(finished.timeIntervalSince(ended)) < 1, "the row has the time the agent ended")
    check(hub.data.sessions.first?.log?.last?.date == finished, "so does its log")
  }

  // MARK: The Agents menu

  private static func verifyMenu() {
    let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
    page.show(agents: true)
    defer { page.stop() }
    // The offscreen switch empties this menu. Only app names and icons are read, and none is printed.
    LibraryWindow.benchOffscreen = false
    let menu = page.startMenu()
    LibraryWindow.benchOffscreen = true
    func titles(_ menu: NSMenu) -> [String] { menu.items.flatMap { [$0.title] + ($0.submenu.map(titles) ?? []) } }
    let all = titles(menu)
    check(all.contains("Start Timer") && all.contains("Watch Status File…"), "timers and status files are offered")
    check(!all.contains { $0.hasPrefix("Connect Interactive") }, "no interactive session is offered")
  }
}
