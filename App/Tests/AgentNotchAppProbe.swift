import AppKit

/// Detected agents in the notch: both sizes of the page, the Watch page and the badges at rest.
/// Synthetic processes only. No sweep, app activation or screen window.
@main
@MainActor
enum AgentNotchAppProbe {
  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "OrbitAgentNotch." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)

    let now = Date()
    let birth = UInt64((now.timeIntervalSince1970 - 65) * 1_000_000)
    let host = AgentHost(id: .init(pid: 2, birth: 2), name: "Editor", bundle: "example.editor")
    let known = AgentSnapshot.Session(id: .init(pid: 7, birth: birth), agent: "Claude", host: host, project: "Fixture")
    let lost = AgentSnapshot.Session(id: .init(pid: 8, birth: birth), agent: "Codex", host: nil, project: nil)
    let groups = [AgentSnapshot.Presence(agent: "Codex", host: host), AgentSnapshot.Presence(agent: "Claude", host: nil)]
    let grouped = ["Codex running in Editor", "Claude running in the background"]

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    func titles(_ view: NSView) -> [String] {
      descendants(view).compactMap { $0 as? StudyButton }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.title)
    }
    func watch() -> NotchSessionsPage {
      let page = NotchSessionsPage()
      page.onDashboard = {}
      page.frame = NSRect(x: 0, y: 0, width: 450, height: page.height(for: 450))
      page.refresh()
      return page
    }
    func dashboard() -> AgentDashboard {
      let page = AgentDashboard(hub: hub)
      page.frame = NSRect(x: 0, y: 0, width: 696, height: page.height(for: 696))
      page.refresh()
      page.layoutSubtreeIfNeeded()
      return page
    }
    func press(_ button: NSButton) {
      precondition(!button.isHiddenOrHasHiddenAncestor && button.isEnabled)
      precondition(button.sendAction(button.action, to: button.target))
    }

    // Step 5: the empty pages, with the list on and off.
    precondition(AgentDashboardRest.Chips(hub, now: now) == nil)
    func hint(_ page: AgentDashboard, title: String = "No agents running") -> String {
      precondition(!page.empty.isHidden && page.sessions.isHidden && page.empty.accessibilityLabel() == title)
      return page.empty.accessibilityValue() as? String ?? ""
    }
    var empty = dashboard()
    precondition(hint(empty).contains("in a terminal") && !hint(empty).contains("editor") && titles(empty).isEmpty)
    precondition(titles(watch()) == ["Start a timer"])
    hub.showsRunningAgents = false
    empty = dashboard()
    precondition(hint(empty, title: "Running agents are hidden").contains("Turn on Show running agents automatically") && titles(empty).isEmpty)
    hub.showsRunningAgents = true

    // Step 3: the page.
    hub.applyDiscovery(AgentSnapshot(sessions: [known, lost], presence: groups), at: now)
    let knownID = hub.automatic.first { $0.value.host != nil }!.key
    let lostID = hub.automatic.first { $0.value.host == nil }!.key
    // The Watch page may show the same sessions, never a control over them.
    precondition(titles(watch()) == ["Open app"])

    let full = dashboard()
    let sessions = full.sessions
    precondition(!sessions.isHidden && sessions.rows.count == 2 && sessions.groups.map { $0.accessibilityLabel() } == grouped)
    precondition(sessions.groups.allSatisfy { $0.accessibilityRole() == .staticText && $0.accessibilityValue() as? String == "" })
    // Nobody told since when it works, so there is no time: its process's age says nothing about the work.
    precondition(sessions.rows[knownID]!.summary == "Fixture, Claude · Editor, Running", sessions.rows[knownID]!.summary)
    precondition(sessions.rows[lostID]!.summary == "Codex, Host unknown, Running", sessions.rows[lostID]!.summary)
    // The known one first, then the lost one, then the background ones; nothing overlaps, nothing is wider than its list.
    let ordered = [sessions.rows[knownID]!, sessions.rows[lostID]!] + sessions.groups
    precondition(zip(ordered, ordered.dropFirst()).allSatisfy { $0.frame.maxY < $1.frame.minY })
    precondition(ordered.allSatisfy { !$0.isHidden && $0.frame.width > 0 && $0.superview!.bounds.contains($0.frame) })
    precondition(full.subviews.allSatisfy { $0.isHidden || full.bounds.contains($0.frame) })
    press(sessions.rows[knownID]!)
    precondition(titles(full) == ["Open app"])
    // Open works only on a page that stands in a window, as it does in the notch.
    let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: full.frame.width, height: full.frame.height))
    panel.contentView?.addSubview(full)
    var opened: [UUID] = [], library = 0
    full.review = { opened.append($0) }
    full.library = { library += 1 }
    press(descendants(full).compactMap { $0 as? StudyButton }.first { $0.title == "Open app" && !$0.isHiddenOrHasHiddenAncestor }!)
    precondition(opened == [knownID] && library == 0, "\(opened.count) \(library)")
    press(descendants(full).compactMap { $0 as? NotchHit }.first { $0.accessibilityLabel() == "Manage agents in Library" }!)
    precondition(opened == [knownID] && library == 1)
    press(sessions.rows[lostID]!)
    precondition(titles(full).isEmpty)

    // Step 4: badges and a count, with no clock, ring, folder or background agent.
    let chips = AgentDashboardRest.Chips(hub, now: now)!
    precondition(chips.names == ["Claude", "Codex"] && chips.count == 2 && chips.timer == nil && !chips.reported)
    precondition(chips.spoken == "2 agents running, Claude, Codex")
    let timer = WatchSession(app: "Timer", bundle: "example.timer", agent: nil, started: now, resumed: now)
    hub.insertManual(timer)
    let both = AgentDashboardRest.Chips(hub, now: now)!
    precondition(both.names == chips.names && both.timer == "00:00")
    precondition(titles(watch()).filter { $0 == "Stop" }.count == 1)
    hub.update(activity: true) { $0.sessions.removeAll { $0.id == timer.id } }

    // The folder name leaves the page with its setting.
    hub.showsAgentProjects = false
    full.tick()
    precondition(sessions.rows[knownID]!.summary == "Claude, Editor, Running", sessions.rows[knownID]!.summary)

    // An exit is Ended. It never reads as a result, and the badges leave.
    hub.applyDiscovery(AgentSnapshot(presence: groups), at: now)
    precondition(AgentDashboardRest.Chips(hub, now: now) == nil)
    full.tick()
    precondition(sessions.folder.accessibilityLabel() == "Completed" && !sessions.folder.isHidden)
    precondition(sessions.rows.count == 2 && sessions.rows.values.allSatisfy {
      $0.summary.contains(", Ended, ended ") && $0.summary.hasSuffix(" ago") && !$0.summary.contains("Completed")
    }, sessions.rows.values.map(\.summary).joined(separator: "\n"))
    precondition(titles(full).isEmpty)

    // Background agents alone keep the page, with no session, choice or badge.
    hub.update(activity: true) { $0.sessions.removeAll() }
    let quiet = dashboard()
    precondition(quiet.empty.isHidden && quiet.sessions.selected == nil && quiet.sessions.inspector.isHidden)
    precondition(!quiet.sessions.isHidden && quiet.sessions.groups.map { $0.accessibilityLabel() } == grouped && titles(quiet).isEmpty)
    precondition(AgentDashboardRest.Chips(hub, now: now) == nil)
    hub.stopDiscovery()
    quiet.tick()
    precondition(!quiet.empty.isHidden && quiet.sessions.isHidden)
    verifyClock(hub, agents: AgentSnapshot(sessions: [known, lost]))
    print("PASS Detected agents in the notch, on Watch and at rest, and the resting clock")
  }

  private final class Clock {
    var time = Date()
    var ticks: [TimeInterval] = []
    var blocked = false
    var asleep = false
  }

  /// At rest only a timer someone started keeps a clock, and only while its seconds show.
  /// Time is virtual: each tick moves it on, so nothing here waits for a real second.
  private static func verifyClock(_ hub: OrbitWorkspace, agents: AgentSnapshot) {
    let clock = Clock()
    let rest = AgentDashboardRest(hub: hub, now: { clock.time }, sleep: { delay in
      clock.ticks.append(delay)
      if clock.ticks.count > 50 { try await Task.sleep(for: .seconds(60)) }
      clock.time += delay
      await Task.yield()
      try Task.checkCancellation()
    })
    rest.blocked = { clock.blocked }
    rest.asleep = { clock.asleep }
    hub.onChange = { _ in rest.refresh() }
    hub.onTelemetry = { rest.refresh() }
    defer { hub.onChange = nil; hub.onTelemetry = nil; rest.configure([]) }
    /// The ticks that follow `change`: about 50, or fewer once they stop for a fifth of a second.
    func ticks(_ change: () -> Void) -> [TimeInterval] {
      clock.ticks.removeAll()
      change()
      var seen = 0, quiet = Date()
      while clock.ticks.count < 50, Date().timeIntervalSince(quiet) < 0.2 {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        if clock.ticks.count != seen { seen = clock.ticks.count; quiet = Date() }
      }
      return clock.ticks
    }
    rest.configure([NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900),
                                  menuBarHeight: 32, notchWidth: 200, panelSize: NSSize(width: 440, height: 473))])

    // Detected agents alone: badges, and no repeating tick.
    precondition(ticks { hub.applyDiscovery(agents, at: clock.time) }.isEmpty)
    precondition(rest.current?.names == ["Claude", "Codex"])
    // Something covers the notch, then leaves without an event. The next sweep brings the badges back.
    clock.blocked = true
    precondition(ticks { rest.refresh() }.isEmpty && rest.current == nil)
    clock.blocked = false
    precondition(ticks { hub.applyDiscovery(agents, at: clock.time) }.isEmpty && rest.current?.count == 2)

    // A result waiting behind an open panel keeps a clock until it is too old to show.
    var done = WatchSession(app: "Editor", bundle: "example.editor", agent: "Claude", started: clock.time, resumed: clock.time)
    done.change(to: .success, at: clock.time)
    clock.blocked = true
    let waiting = ticks { rest.enqueue(done) }
    precondition((12...14).contains(waiting.count) && waiting.allSatisfy { $0 == 1 })
    clock.blocked = false

    // A started timer ticks each second while its seconds show.
    let timer = WatchSession(app: "Timer", bundle: "example.timer", agent: nil, started: clock.time, resumed: clock.time)
    let running = ticks { hub.insertManual(timer) }
    precondition(running.count >= 50 && running.allSatisfy { $0 == 1 })
    precondition(rest.current?.timer?.hasPrefix("00:") == true && rest.current?.timer != "00:00")
    clock.blocked = true
    precondition(ticks { rest.refresh() }.isEmpty)
    clock.blocked = false
    clock.asleep = true
    precondition(ticks { rest.refresh() }.isEmpty)
    clock.asleep = false
    precondition(ticks { rest.refresh() }.count >= 50)
    // From one hour it shows minutes, so it wakes once a minute.
    clock.time = timer.started.addingTimeInterval(3_610)
    let hour = ticks { rest.refresh() }
    precondition(hour.count >= 50 && abs(hour[0] - 50.5) < 0.01 && hour.dropFirst().allSatisfy { abs($0 - 60) < 0.01 })
    // A percentage changes only with a report.
    precondition(ticks { hub.update(activity: true) { $0.sessions[0].percent = 40 } }.isEmpty && rest.current?.timer == "40%")
    precondition(ticks { hub.update(activity: true) { $0.sessions.removeAll { $0.id == timer.id } } }.isEmpty)
    precondition(rest.current?.timer == nil && rest.current?.count == 2)
  }
}
