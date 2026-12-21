import AppKit

@main @MainActor
struct AgentUsageAppProbe {
  static func main() {
    let guards = ProcessInfo.processInfo.environment["DYLD_INSERT_LIBRARIES"] ?? ""
    guard guards.contains("orbit-probe-offscreen.dylib"), guards.contains("orbit-probe-mute.dylib") else { exit(1) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let hub = OrbitWorkspace()
    let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 12))!
    func watch(_ name: String?) -> WatchSession {
      WatchSession(app: "Synthetic", bundle: "example.test", agent: name, started: now)
    }
    let claude = watch("Claude"), codex = watch("Codex"), other = watch("Other")
    let overview = AgentOverviewPage(palette: .historyNight, hub: hub)
    let usage = AgentUsagePage(palette: .historyNight, hub: hub)
    var copies: [String] = []
    let limits = AgentLimitsPage(palette: .historyNight, hub: hub) { copies.append($0); return true }
    let pages: [AgentUsageBody] = [overview, usage, limits]
    func refresh(_ date: Date) {
      for page in pages { page.update(now: date); page.layoutSubtreeIfNeeded() }
    }
    func value(_ view: NSView) -> String { view.accessibilityValue() as? String ?? "" }
    func press(_ button: NSButton) {
      precondition(!button.isHiddenOrHasHiddenAncestor && button.isEnabled)
      precondition(button.sendAction(button.action, to: button.target))
    }
    for page in pages { page.frame = NSRect(x: 0, y: 0, width: 640, height: 254) }
    refresh(now)
    precondition(pages.allSatisfy { value($0.detail).contains("Unavailable") })
    hub.update { $0.sessions = [claude, codex, other, watch(nil)] }
    let stamp = Int(now.timeIntervalSince1970)
    func days(_ offset: Int) -> Date { Calendar.current.date(byAdding: .day, value: offset, to: now)! }
    hub.agents.record(claude, AgentDetails(input: 60, output: 0), at: days(-8))
    hub.agents.record(claude, AgentDetails(input: 90, output: 0), at: days(-1))
    hub.agents.record(claude, AgentDetails(input: 120, output: 0, remaining: 70, period: "Weekly",
      periodStarted: stamp - 3600, resets: stamp + 3600, estimatedCostUSD: 1.25), at: now)
    hub.agents.record(codex, AgentDetails(input: 30, output: 0, remaining: 0, resets: stamp + 7200), at: now)
    refresh(now)
    precondition(overview.rows.count == 3 && value(overview.rows[2]).contains("No limits reported"))
    precondition(value(overview.detail).contains("90 tokens") && value(overview.detail).contains("+50%"))
    precondition(value(overview.rows[0]).contains("67%") && value(overview.rows[0]).contains("Weekly"))
    press(overview.mode.buttons[1])
    precondition(value(overview.detail).contains("Grid"))
    for (i, total) in [60, 90, 150, 150].enumerated() {
      press(overview.range.buttons[i])
      precondition(value(overview.detail).contains("\(total) tokens"))
    }
    precondition(value(overview.detail).contains("Previous unavailable"))
    let stats = value(usage.stats)
    let peak = days(-8).formatted(.dateTime.month(.abbreviated).day())
    precondition(stats.contains("Mean 5") && stats.contains("Active days 3") && stats.contains("Busiest \(peak) · 60"))
    precondition(value(usage.detail).contains("Today 60") && value(usage.detail).contains("30 days 150"))
    precondition(value(usage.rows[0]).contains("Today 30") && value(usage.rows[0]).contains("30 days 120"))
    press(usage.metric.buttons[1])
    precondition(value(usage.detail).contains("Estimated") && value(usage.detail).contains("$1.25"))
    precondition(value(usage.rows[1]).contains("Unavailable") && value(usage.rows[2]).contains("Unavailable"))
    precondition(copies.isEmpty && value(limits.detail).contains("30% used") && value(limits.detail).contains("60% projected"))
    precondition(value(limits.detail).contains("50% of window elapsed"))
    let copy = limits.copyButton, frame = copy.frame
    let second = watch("Claude")
    hub.update { $0.sessions.insert(second, at: 0) }
    hub.agents.record(second, AgentDetails(input: 9, output: 1), at: now.addingTimeInterval(1))
    refresh(now.addingTimeInterval(60))
    precondition(limits.copyButton === copy && copy.frame == frame && value(limits.detail).contains("59m"))
    precondition(copies.isEmpty && value(limits.detail).contains("70% left"))
    precondition(limits.rows.count == 3 && value(overview.detail).contains("160 tokens"))
    press(copy)
    precondition(copies == ["/usage"])
    precondition(value(limits.detail).contains("Show limits") && copy.accessibilityLabel()?.contains("/usage") == true)
    precondition(limits.rows[1].accessibilityPerformPress())
    precondition(copy.isHidden && value(limits.detail).contains("100% used") && !value(limits.detail).contains("projected"))
    precondition(limits.rows[1].isAccessibilitySelected() && limits.rows[1].canBecomeKeyView)
    limits.rows[1].move?(1)
    precondition(value(limits.detail).contains("Unavailable") && copy.isHidden)
    hub.agents.record(other, AgentDetails(remaining: 25, periodStarted: stamp - 300), at: now)
    refresh(now)
    precondition(value(limits.detail).contains("25% left") && !value(limits.detail).contains("projected"))
    precondition(copy.isHidden && copies.count == 1)
    press(limits.rows[0])
    let row = limits.rows[0], before = row.frame
    hub.update { $0.sessions.insert(watch("New"), at: 0) }
    refresh(now.addingTimeInterval(3600))
    precondition(limits.rows[0] === row && row.frame == before && !value(limits.detail).contains("projected"))
    precondition(value(limits.detail).contains("Unavailable"))
    refresh(days(1))
    precondition(value(usage.detail).contains("Today $0.00") && usage.metric.selected == 1 && overview.mode.selected == 1)
    for size in [NSSize(width: 640, height: 254), NSSize(width: 510, height: 196), NSSize(width: 400, height: 156)] {
      for page in pages {
        page.setFrameSize(size)
        page.layoutSubtreeIfNeeded()
        precondition(!page.detail.frame.isEmpty && page.canvas.bounds.contains(page.detail.frame))
        for button in page.canvas.subviews where button is NSButton || button is StudySegments {
          if button.isHidden { continue }
          precondition(page.canvas.bounds.contains(button.frame) && !button.frame.isEmpty)
        }
      }
      precondition(!overview.range.frame.intersects(overview.mode.frame))
      precondition(!usage.stats.frame.intersects(usage.detail.frame))
      precondition(!limits.copyButton.frame.intersects(limits.refreshButton.frame))
    }
    hub.update(activity: true) { $0.sessions.removeAll() }
    refresh(now)
    precondition(pages.allSatisfy { $0.rows.isEmpty && value($0.detail).contains("Unavailable") })
    precondition(copy.isHidden && copies == ["/usage"])
  }
}
