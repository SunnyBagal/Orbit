import AppKit

@main @MainActor
struct AgentDashboardHostAppProbe {
  static func main() {
    let guards = ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"] ?? ""
    guard guards.contains("orbit-probe-offscreen.dylib"), guards.contains("orbit-probe-mute.dylib") else { exit(1) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let hub = OrbitWorkspace(), now = Date()
    let watch = WatchSession(app: "Synthetic", bundle: "example.test", agent: "Claude", started: now, resumed: now)
    let page = AgentDashboard(hub: hub)
    page.frame = NSRect(x: 0, y: 0, width: 696, height: page.height(for: 696))
    page.refresh()
    page.layoutSubtreeIfNeeded()
    precondition(!page.connect.isHidden && !AgentDashboard.compact(hub))
    var opened = 0
    page.library = { opened += 1 }
    func press(_ button: NSButton) {
      precondition(!button.isHiddenOrHasHiddenAncestor && button.isEnabled)
      precondition(button.sendAction(button.action, to: button.target))
    }
    press(page.connect)
    precondition(opened == 1)
    hub.update { $0.sessions = [watch] }
    precondition(AgentDashboard.compact(hub))
    hub.agents.record(watch, AgentDetails(input: 100, output: 50), at: now)
    precondition(!AgentDashboard.compact(hub))
    page.tick()
    precondition(page.connect.isHidden)
    for index in [1, 2, 3, 2, 1, 0] {
      press(page.tabs[index])
      precondition(page.tabs[index].isAccessibilitySelected())
      let current = page.body
      page.tick()
      precondition(current === page.body && current.superview != nil)
    }
    print("Agent dashboard host checks passed")
  }
}
