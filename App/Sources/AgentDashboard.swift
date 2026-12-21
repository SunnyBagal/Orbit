import AppKit

extension AgentDetails {
  /// Numbers the session page can draw. A quota or a price alone is not one of them.
  var hasLiveNumbers: Bool {
    input != nil || output != nil || cache != nil || context != nil || contextUsed != nil || rate != nil
  }
}

/// The full Agents page in the notch: every session on the left, the chosen one on the right.
/// A signal may refresh the page. It never changes the choice.
@MainActor
final class AgentDashboard: NSView, NotchPage {
  private let hub: OrbitWorkspace
  var library: (() -> Void)?
  var settings: (() -> Void)?
  var review: ((UUID) -> Void)?
  private let heading = Study.label("Agents", 17, 600, .white, kern: -0.45)
  private var tools: [NSButton] = []
  private let content = NSView()
  let empty = AgentUsageCanvas()
  let sessions: AgentDashboardSessions
  override var isFlipped: Bool { true }

  /// Few enough to read at a glance, with no report that needs the larger page.
  static func compact(_ hub: OrbitWorkspace) -> Bool {
    let watches = hub.data.sessions.filter { $0.agent != nil }
    return (1...4).contains(watches.count + hub.agentPresence.count) && watches.allSatisfy { hub.agents.details[$0.id] == nil }
  }

  init(hub: OrbitWorkspace) {
    self.hub = hub
    sessions = AgentDashboardSessions(hub: hub)
    super.init(frame: .zero)
    wantsLayer = true
    sessions.review = { [weak self] in self?.review?($0) }
    addSubview(heading)
    func tool(_ symbol: String, _ label: String, _ run: @escaping () -> Void) {
      let b = NotchHit(label, paint: { rect, hot in
        UsageInk.box(rect, .white.withAlphaComponent(hot ? 0.23 : 0.12), rect.height / 2)
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
          .withSymbolConfiguration(.init(paletteColors: [.white]))
        icon?.draw(in: rect.insetBy(dx: 6, dy: 6), from: .zero, operation: .sourceOver, fraction: 0.88, respectFlipped: true, hints: nil)
      }, run: run)
      b.toolTip = label
      tools.append(b)
      addSubview(b)
    }
    tool("arrow.clockwise", "Refresh agents") { [weak self] in self?.hub.refreshAgents(); self?.tick() }
    tool("gearshape.fill", "Orbit Settings") { [weak self] in self?.settings?() }
    tool("sidebar.left", "Manage agents in Library") { [weak self] in self?.library?() }
    content.wantsLayer = true
    addSubview(content)
    content.addSubview(sessions)
    content.addSubview(empty)
  }
  required init?(coder: NSCoder) { nil }

  /// Where the keyboard starts: the chosen row, which moves with the arrow keys.
  var firstRow: NSView? { sessions.selected.flatMap { sessions.rows[$0] } }

  func height(for width: CGFloat) -> CGFloat { 324 }
  func refresh() { tick() }

  func tick() {
    sessions.invalidateDraft()
    let none = hub.agentPresence.isEmpty && !hub.data.sessions.contains { $0.agent != nil }
    sessions.isHidden = none
    empty.isHidden = !none
    guard none else { sessions.update(); return }
    let headline = "No agents watched"
    let line = "Start Claude, Codex or another agent"
    let more = "in any terminal or editor and it will appear here."
    empty.describe(headline, line + " " + more)
    empty.paint = { rect in
      UsageInk.box(rect, .study(0x1C1C1E), 16)
      let y = rect.midY + 28
      StudyIcon.agents.draw(in: NSRect(x: rect.midX - 15, y: y - 85, width: 30, height: 30), color: NotchInk.mint)
      for (i, text) in [headline, line, more].enumerated() {
        NotchInk.text(text, i == 0 ? 17 : 12, i == 0 ? 600 : 400, i == 0 ? .white : NotchInk.quiet,
                      x: 8, mid: y - 32 + CGFloat(i) * 22, width: rect.width - 16, align: .center)
      }
    }
  }

  override func layout() {
    super.layout()
    let pad: CGFloat = bounds.width < 500 ? 12 : 26
    let width = max(0, bounds.width - 2 * pad), right = pad + width - 94
    for (i, b) in tools.enumerated() { b.frame = NSRect(x: right + CGFloat(i) * 34, y: 15, width: 26, height: 26) }
    Study.place(heading, x: pad - 2, midY: 28, width: max(0, right - pad - 10))
    content.frame = NSRect(x: pad, y: 54, width: width, height: max(0, bounds.height - 70))
    sessions.frame = content.bounds
    empty.frame = content.bounds
  }
}
