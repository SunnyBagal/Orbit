import AppKit
import MachO

@main @MainActor
struct AgentDashboardHostAppProbe {
  static func main() {
    let loaded = (0..<_dyld_image_count()).compactMap { i -> String? in
      guard let path = _dyld_get_image_name(i) else { return nil }
      return URL(fileURLWithPath: String(cString: path)).lastPathComponent
    }
    guard loaded.contains("orbit-probe-offscreen.dylib"), loaded.contains("orbit-probe-mute.dylib") else { exit(1) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let hub = OrbitWorkspace(), now = Date()
    let watch = WatchSession(app: "Synthetic", bundle: "example.test", agent: "Claude", started: now, resumed: now)
    for state in [WatchSession.State.stopped, .ended, .success, .failure] {
      var done = watch
      done.change(to: state, at: now)
      let event = AgentDashboardCompletion(done)
      precondition((event != nil) == (state == .success || state == .failure))
      if let event {
        precondition(event.success == (state == .success) && !event.spoken.contains("Synthetic"))
        let g = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 800, height: 640), menuBarHeight: 32, notchWidth: 200)
        let card = event.panel(in: g, animated: false)
        precondition(!card.canBecomeKey && !card.canBecomeMain && !card.isVisible && card.ignoresMouseEvents)
      }
    }
    let page = AgentDashboard(hub: hub)
    page.frame = NSRect(x: 0, y: 0, width: 696, height: page.height(for: 696))
    page.refresh()
    page.layoutSubtreeIfNeeded()
    precondition(page.connect.isHidden && !AgentDashboard.compact(hub))
    precondition((page.empty.accessibilityValue() as? String)?.contains("any terminal or editor") == true)
    var opened = 0
    page.turnOnLiveDetails = { opened += 1 }
    func press(_ button: NSButton) {
      precondition(!button.isHiddenOrHasHiddenAncestor && button.isEnabled)
      precondition(button.sendAction(button.action, to: button.target))
    }
    hub.update { $0.sessions = [watch] }
    precondition(AgentDashboard.compact(hub))
    page.tick()
    precondition(page.empty.accessibilityLabel() == "Live details are off" && opened == 0)
    press(page.connect)
    press(page.tabs[1])
    press(page.sessions.detailsButton)
    precondition(opened == 2)
    press(page.tabs[0])
    hub.agents.record(watch, AgentDetails(input: 100, output: 50), at: now)
    precondition(!AgentDashboard.compact(hub))
    hub.agents.record(watch, AgentDetails(title: "Synthetic", input: 100, output: 50, remaining: 72,
      resets: Int(now.timeIntervalSince1970) + 60), at: now)
    let chips = AgentDashboardRest.Chips(hub, now: now)!
    precondition(chips.remaining == 72 && chips.count == 1 && !chips.spoken.contains("Synthetic"))
    let expired = AgentDashboardRest.Chips(hub, now: now.addingTimeInterval(61))
    precondition(expired?.remaining == nil)
    let notch = NSRect(x: 200, y: 500, width: 200, height: 32)
    precondition(AgentDashboardRest.region(notch, chips: chips).maxX > AgentDashboardRest.region(notch, chips: expired).maxX)
    hub.update { $0.sessions[0].state = .attention }
    precondition(AgentDashboardRest.Chips(hub, now: now) == nil)
    hub.update { $0.sessions[0].state = .running }
    page.tick()
    precondition(page.connect.isHidden)
    for index in [1, 2, 3, 2, 1, 0] {
      press(page.tabs[index])
      precondition(page.tabs[index].isAccessibilitySelected())
      let current = page.body
      page.tick()
      precondition(current === page.body && current.superview != nil)
    }
    press(page.tabs[1])
    let sessions = page.sessions
    let row = sessions.rows[watch.id]!
    let footer = sessions.composer!
    precondition(footer.open.title == "Open app" && !footer.send.isEnabled && footer.field.isHiddenOrHasHiddenAncestor)
    footer.field.stringValue = "Synthetic draft"
    page.tick()
    precondition(sessions.composer === footer && footer.field.stringValue == "Synthetic draft")
    press(page.tabs[2])
    hub.agents.record(watch, AgentDetails(turnStarted: 123), at: now)
    page.tick()
    precondition(sessions.composer !== footer && footer.field.stringValue.isEmpty && footer.send.run == nil)
    press(page.tabs[1])
    let steps = (1...12).map { "Step \($0)" }
    hub.agents.record(watch, AgentDetails(plan: steps, completed: 0), at: now)
    page.tick()
    press(sessions.toggle)
    for count in [1, 2, 11, 12] {
      hub.agents.record(watch, AgentDetails(plan: steps, completed: count), at: now)
      page.tick()
      precondition(!sessions.plan.isHidden && sessions.stats.isHidden && sessions.plan.completed == count)
    }
    press(sessions.toggle)
    precondition(sessions.plan.isHidden && !sessions.stats.isHidden)
    let many = (0..<12).map { i in
      WatchSession(app: "Editor \(i)", bundle: "example.test", agent: "Codex", started: now, resumed: now)
    }
    hub.update { $0.sessions = [watch] + many }
    page.tick()
    page.layoutSubtreeIfNeeded()
    precondition(sessions.rows.count == 13 && sessions.rows[watch.id] === row)
    let last = sessions.rows[many.last!.id]!
    precondition(last.frame.minY > sessions.bounds.height && last.summary.contains("Editor 11") && last.summary.contains("Running"))
    press(last)
    precondition(sessions.selected == many.last?.id && !last.visibleRect.isEmpty)
    hub.agents.record(many.last!, AgentDetails(action: "Turn finished"), at: now)
    page.tick()
    precondition(last.summary.contains("Turn finished") && !sessions.detailsButton.isHidden)
    hub.update { $0.sessions[12].state = .attention }
    page.tick()
    precondition(last.summary.contains("Waiting for you"))
    hub.update { $0.sessions[12].change(to: .ended, at: now) }
    page.tick()
    precondition(last.summary.contains("Ended") && sessions.composer?.open.isHidden == true)
    hub.update(activity: true) { $0.sessions = [watch] }
    page.tick()
    precondition(sessions.rows.count == 1 && sessions.selected == watch.id)
    var second = watch
    second.id = UUID()
    hub.update { $0.sessions.insert(second, at: 0) }
    page.tick()
    precondition(sessions.selected == watch.id && sessions.rows[watch.id] === row)
    press(sessions.rows[second.id]!)
    precondition(sessions.selected == second.id)
    hub.update { $0.sessions[1].change(to: .success, at: now) }
    page.tick()
    precondition(row.isHidden)
    press(sessions.folder)
    precondition(!row.isHidden)
    press(row)
    precondition(sessions.composer?.open.isHidden == true)
    page.frame.size = NSSize(width: 400, height: 218)
    page.layoutSubtreeIfNeeded()
    precondition(sessions.frame.width <= page.frame.width && sessions.documentView!.frame.width > sessions.frame.width)
    let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
      windowNumber: 0, context: nil, characters: "4", charactersIgnoringModifiers: "4", isARepeat: false, keyCode: 21)!
    precondition(page.handleKey(shortcut) && page.body is AgentLimitsPage)
    hub.update(activity: true) { $0.sessions.removeAll() }
    page.tick()
    precondition(!page.empty.isHiddenOrHasHiddenAncestor && page.connect.isHidden && sessions.composer == nil)
    print("Agent dashboard host checks passed")
  }
}
