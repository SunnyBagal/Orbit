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
    func rows(_ view: NSView) -> [String] {
      descendants(view).compactMap { ($0 as? NotchHit)?.accessibilityLabel() }.filter { !$0.hasPrefix("Open ") }
    }
    func lines(_ view: NSView) -> [String] {
      descendants(view).compactMap { ($0 as? NotchDrawing).flatMap { $0.isAccessibilityElement() ? $0.accessibilityLabel() : nil } }
    }
    func list(agents: Bool) -> NotchSessionsPage {
      let page = NotchSessionsPage(agents: agents)
      page.onDashboard = {}
      let width: CGFloat = agents ? 510 : 450
      page.frame = NSRect(x: 0, y: 0, width: width, height: page.height(for: width))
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
    var empty = lines(list(agents: true))
    precondition(empty.count == 1 && empty[0].hasPrefix("No agents running. ") && empty[0].contains("in a terminal"))
    precondition(titles(list(agents: true)).isEmpty)
    precondition(!empty[0].contains("editor") && dashboard().empty.accessibilityLabel() == "No agents running")
    precondition(titles(list(agents: false)) == ["Start a timer"])
    hub.showsRunningAgents = false
    empty = lines(list(agents: true))
    precondition(empty.count == 1 && empty[0].contains("Turn on Show running agents automatically"))
    hub.showsRunningAgents = true

    // Step 3: the compact page.
    hub.applyDiscovery(AgentSnapshot(sessions: [known, lost], presence: groups), at: now)
    let knownID = hub.automatic.first { $0.value.host != nil }!.key
    let lostID = hub.automatic.first { $0.value.host == nil }!.key
    precondition(AgentDashboard.compact(hub))
    let compact = list(agents: true)
    precondition(rows(compact).count == 2 && rows(compact)[0].hasPrefix("Fixture, Claude · Editor, Running, 00:01:"))
    precondition(rows(compact)[1].hasPrefix("Codex, Host unknown, Running, 00:01:"))
    precondition(titles(compact) == ["All sessions", "Open app"] && lines(compact) == grouped)
    precondition(compact.subviews.allSatisfy { compact.bounds.contains($0.frame) })
    let ordered = compact.subviews.filter { $0 is NotchDrawing || ($0 as? NotchHit)?.accessibilityLabel()?.hasPrefix("Open ") == false }
      .sorted { $0.frame.minY < $1.frame.minY }
    precondition(zip(ordered, ordered.dropFirst()).allSatisfy { $0.frame.maxY < $1.frame.minY })
    var opened: [UUID] = []
    compact.onReview = { opened.append($0) }
    press(descendants(compact).compactMap { $0 as? StudyButton }.first { $0.title == "Open app" }!)
    precondition(opened == [knownID])

    // The Watch page may show the same sessions, never a control over them.
    precondition(titles(list(agents: false)) == ["Open app"])

    // The full page.
    let full = dashboard()
    let sessions = full.sessions
    precondition(sessions.rows.count == 2 && sessions.groups.map { $0.accessibilityLabel() } == grouped)
    precondition(sessions.groups.allSatisfy { $0.accessibilityRole() == .staticText && $0.accessibilityValue() as? String == "" })
    precondition(sessions.rows[knownID]!.summary.hasPrefix("Fixture, Claude · Editor, Running, 00:01:"))
    precondition(sessions.rows[lostID]!.summary.hasPrefix("Codex, Host unknown, Running, 00:01:"))
    press(sessions.rows[knownID]!)
    precondition(titles(full) == ["Open app"])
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
    precondition(titles(list(agents: false)).filter { $0 == "Stop" }.count == 1)
    hub.update(activity: true) { $0.sessions.removeAll { $0.id == timer.id } }

    // The folder name leaves both pages with its setting.
    hub.showsAgentProjects = false
    compact.tick()
    full.tick()
    precondition(rows(compact)[0].hasPrefix("Claude, Editor, Running, "))
    precondition(sessions.rows[knownID]!.summary.hasPrefix("Claude, Editor, Running, "))

    // An exit is Ended. It never reads as a result, and the badges leave.
    hub.applyDiscovery(AgentSnapshot(presence: groups), at: now)
    precondition(AgentDashboardRest.Chips(hub, now: now) == nil)
    compact.tick()
    full.tick()
    precondition(rows(compact).count == 2 && rows(compact).allSatisfy { $0.contains(", Ended, 00:01:") } && titles(compact) == ["All sessions"])
    precondition(sessions.folder.accessibilityLabel() == "Ended" && !sessions.folder.isHidden)
    precondition(sessions.rows.values.allSatisfy { $0.summary.contains(", Ended, ") && !$0.summary.contains("Completed") })
    precondition(titles(full).isEmpty)

    // Background agents alone keep the page, with no session, choice or badge.
    hub.update(activity: true) { $0.sessions.removeAll() }
    let quiet = dashboard()
    precondition(AgentDashboard.compact(hub) && quiet.empty.isHidden && quiet.sessions.selected == nil && quiet.sessions.inspector.isHidden)
    precondition(quiet.sessions.groups.count == 2 && lines(list(agents: true)) == grouped)
    precondition(AgentDashboardRest.Chips(hub, now: now) == nil)
    hub.stopDiscovery()
    quiet.tick()
    precondition(!quiet.empty.isHidden && quiet.sessions.isHidden)
    print("PASS Detected agents in the notch, on Watch and at rest")
  }
}
