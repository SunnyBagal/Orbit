import AppKit

/// Only provider marks, aggregate counts and the featured watch's current quota
/// cross into the closed notch. No task metadata is retained by these windows.
@MainActor
final class AgentDashboardRest {
  struct Chips: Equatable {
    let names: [String]
    let count: Int
    let remaining: Int?
    let timer: String?

    @MainActor init?(_ hub: OrbitWorkspace, now: Date) {
      guard let first = hub.data.featured, first.state != .attention else { return nil }
      if first.agent != nil && hub.agents.details[first.id] != nil {
        let running = hub.data.sessions.filter { $0.state == .running }.compactMap(\.agent)
        names = Array(running.prefix(3))
        count = running.count
        remaining = AgentQuota(hub.agents.details[first.id], updated: hub.agents.updated[first.id], now: now).remaining
        timer = nil
      } else {
        names = first.agent.map { [$0] } ?? []
        count = 1
        remaining = nil
        timer = WorkspaceNotch.chipProgress(first, waiting: 0, at: now)
      }
    }

    var spoken: String {
      if let timer { return (names.first ?? "Watch") + ", " + timer }
      return "\(count) active agent sessions" + (remaining.map { ", \(names.first ?? "Agent") \($0)% remaining" } ?? "")
    }

    @MainActor func draw(_ rect: NSRect) {
      let mid = rect.midY, wing = WorkspaceNotch.chipWing
      let width = rect.width - (remaining == nil ? 0 : 51)
      NSColor.black.setFill()
      NSBezierPath(roundedRect: NSRect(x: 0, y: -12, width: width, height: rect.height + 12), xRadius: 12, yRadius: 12).fill()
      if let timer {
        (names.isEmpty ? StudyIcon.pulse : .agents).draw(in: NSRect(x: 14, y: mid - 7, width: 14, height: 14), color: NotchInk.mint)
        NotchInk.text(timer, 11, 600, NotchInk.orange, x: width - wing - 2, mid: mid, width: wing, align: .center, tabular: true)
        return
      }
      for i in names.indices.reversed() {
        let x = (wing - 16 - CGFloat(names.count - 1) * 9) / 2 + CGFloat(i) * 9
        let badge = NSRect(x: x, y: mid - 8, width: 16, height: 16)
        UsageInk.box(badge.insetBy(dx: -1, dy: -1), .black, 6)
        AgentMark.draw(names[i], in: badge)
      }
      AgentActivityDots.ring(center: NSPoint(x: width - wing / 2, y: mid), radius: 9, tint: NotchInk.orange)
      NotchInk.text("\(count)", count < 10 ? 10 : 8, 600, .white, x: width - wing, mid: mid, width: wing, align: .center)
      if let remaining {
        UsageInk.box(NSRect(x: width + 7, y: 1, width: 44, height: rect.height - 2), .black, 11)
        NotchInk.text("\(remaining)%", 11, 600, NotchInk.mint, x: width + 7, mid: mid, width: 44, align: .center)
      }
    }
  }

  private let hub: OrbitWorkspace
  private var targets: [NotchGeometry] = []
  private var panels: [OrbitPanel] = []
  private var current: Chips?
  private var clock: Task<Void, Never>?
  var blocked: () -> Bool = { false }

  init(hub: OrbitWorkspace) { self.hub = hub }

  static func region(_ notch: NSRect, chips: Chips?) -> NSRect {
    guard let chips else { return notch }
    var rect = notch.insetBy(dx: -WorkspaceNotch.chipWing, dy: 0)
    if chips.remaining != nil { rect.size.width += 51 }
    return rect
  }

  func configure(_ screens: [NSScreen]) {
    let next = screens.map { NotchGeometry(screen: $0) }
    if next.map(\.notchRect) != targets.map(\.notchRect) {
      clear()
      targets = next
    }
    refresh()
  }

  private func clear() {
    panels.forEach { $0.orderOut(nil) }
    panels.removeAll()
    current = nil
  }

  func telemetry() {
    if !targets.isEmpty { update() }
  }

  private func refresh() {
    clock?.cancel()
    clock = nil
    guard !targets.isEmpty, hub.data.featured != nil else { clear(); return }
    update()
    clock = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(1))
        guard let self, !Task.isCancelled else { return }
        update()
      }
    }
  }

  private func update() {
    guard !blocked(), let chips = Chips(hub, now: Date()) else { clear(); return }
    guard chips != current else { return }
    if panels.isEmpty {
      panels = targets.map { g in
        let panel = OrbitPanel.trackingWindow(frame: Self.region(g.notchRect, chips: chips))
        panel.ignoresMouseEvents = true
        panel.contentView = NotchDrawing { [weak self] in self?.current?.draw($0) }
        panel.contentView?.setAccessibilityElement(true)
        panel.contentView?.setAccessibilityRole(.staticText)
        return panel
      }
    }
    current = chips
    for (panel, g) in zip(panels, targets) {
      let rect = Self.region(g.notchRect, chips: chips)
      if panel.frame != rect { panel.setFrame(rect, display: false) }
      panel.contentView?.setAccessibilityLabel(chips.spoken)
      panel.contentView?.needsDisplay = true
      if !panel.isVisible { panel.orderFrontRegardless() }
    }
  }
}
