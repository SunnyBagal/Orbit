import AppKit

/// Only provider marks, a count, a timer someone started and the featured watch's
/// current quota cross into the closed notch. No folder or task name reaches these windows.
@MainActor
final class AgentDashboardRest {
  struct Chips: Equatable {
    /// Up to three different agents that run now.
    let names: [String]
    /// Every running agent session. Background agents never count.
    let count: Int
    let remaining: Int?
    let timer: String?
    /// The first watch follows a report, so the count may wear the activity ring.
    let reported: Bool

    /// Nil when nothing runs, and while a watch asks for a decision.
    @MainActor init?(_ hub: OrbitWorkspace, now: Date) {
      guard let first = hub.data.featured, first.state != .attention else { return nil }
      let running = hub.data.sessions.filter { $0.state == .running }.compactMap(\.agent)
      var seen: Set<String> = []
      names = Array(running.filter { seen.insert($0).inserted }.prefix(3))
      count = running.count
      let details = first.agent == nil ? nil : hub.agents.details[first.id]
      reported = details != nil
      remaining = details?.remaining(at: now)
      // Only a timer someone started shows a clock. A detected agent may just be idle.
      timer = reported || hub.automatic[first.id] != nil ? nil : WorkspaceNotch.chipProgress(first, waiting: 0, at: now)
    }

    var spoken: String {
      let agents = count == 0 ? nil : "\(count) \(count == 1 ? "agent" : "agents") running, " + names.joined(separator: ", ")
      return [timer.map { "Watch " + $0 }, agents, remaining.map { "\($0)% remaining" }].compactMap { $0 }.joined(separator: ", ")
    }

    @MainActor func draw(_ rect: NSRect) {
      let mid = rect.midY, wing = WorkspaceNotch.chipWing
      let width = rect.width - (remaining == nil ? 0 : 51)
      NSColor.black.setFill()
      NSBezierPath(roundedRect: NSRect(x: 0, y: -12, width: width, height: rect.height + 12), xRadius: 12, yRadius: 12).fill()
      if names.isEmpty {
        StudyIcon.pulse.draw(in: NSRect(x: 14, y: mid - 7, width: 14, height: 14), color: NotchInk.mint)
      }
      for i in names.indices.reversed() {
        let x = (wing - 16 - CGFloat(names.count - 1) * 9) / 2 + CGFloat(i) * 9
        let badge = NSRect(x: x, y: mid - 8, width: 16, height: 16)
        UsageInk.box(badge.insetBy(dx: -1, dy: -1), .black, 6)
        AgentMark.draw(names[i], in: badge)
      }
      if let timer {
        NotchInk.text(timer, 11, 600, NotchInk.orange, x: width - wing - 2, mid: mid, width: wing, align: .center, tabular: true)
        return
      }
      if reported { AgentActivityDots.ring(center: NSPoint(x: width - wing / 2, y: mid), radius: 9, tint: NotchInk.orange) }
      NotchInk.text("\(count)", count < 10 ? (reported ? 10 : 11) : 8, 600, .white, x: width - wing, mid: mid, width: wing, align: .center)
      if let remaining {
        UsageInk.box(NSRect(x: width + 7, y: 1, width: 44, height: rect.height - 2), .black, 11)
        NotchInk.text("\(remaining)%", 11, 600, NotchInk.mint, x: width + 7, mid: mid, width: 44, align: .center)
      }
    }
  }

  private let hub: OrbitWorkspace
  private var targets: [NotchGeometry] = []
  private var panels: [OrbitPanel] = []
  var regionChanged: (() -> Void)?
  private(set) var current: Chips? {
    didSet {
      if (current == nil) != (oldValue == nil) || (current?.remaining == nil) != (oldValue?.remaining == nil) {
        regionChanged?()
      }
    }
  }
  private var clock: Task<Void, Never>?
  private var pending: AgentDashboardCompletion?
  private var cards: [OrbitPanel] = []
  private var fading: [OrbitPanel] = []
  private var showingSince: Date?
  private var retracting = false
  var blocked: () -> Bool = { false }
  /// The screen is locked or asleep, so no clock shows.
  var asleep: () -> Bool = { false }
  private let now: () -> Date
  private let sleep: @MainActor (TimeInterval) async throws -> Void

  /// Only probes pass `now` and `sleep`, to count the ticks.
  init(hub: OrbitWorkspace, now: @escaping () -> Date = { Date() },
       sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
    self.hub = hub
    self.now = now
    self.sleep = sleep
  }

  static func region(_ notch: NSRect, chips: Chips?) -> NSRect {
    guard let chips else { return notch }
    var rect = notch.insetBy(dx: -WorkspaceNotch.chipWing, dy: 0)
    if chips.remaining != nil { rect.size.width += 51 }
    return rect
  }

  func configure(_ next: [NotchGeometry]) {
    if next.map(\.notchRect) != targets.map(\.notchRect) || next.map(\.screenFrame) != targets.map(\.screenFrame) {
      clear()
      dismissCards()
      targets = next
    }
    refresh()
  }

  private func clear() {
    panels.forEach { $0.orderOut(nil) }
    panels.removeAll()
    current = nil
  }

  func enqueue(_ session: WatchSession) {
    guard let result = AgentDashboardCompletion(session) else { return }
    // Coalesce a burst while busy. Discard stale results when the user returns.
    pending = result
    refresh()
  }

  private func fadeBadges() {
    guard !panels.isEmpty, !OrbitMotion.reduceMotion else { clear(); return }
    fading = panels
    panels.removeAll()
    current = nil
    for panel in fading {
      panel.fadeContentOut()
      panel.orderFrontRegardless()
    }
  }

  private func dismissCards() {
    fading.forEach { $0.orderOut(nil) }
    fading.removeAll()
    cards.forEach { $0.orderOut(nil) }
    cards.removeAll()
    showingSince = nil
    retracting = false
  }

  /// Call after anything that can change the badges or what hides them. At rest nothing repeats.
  func refresh() {
    clock?.cancel()
    clock = nil
    guard !targets.isEmpty else { return }
    update(now: now())
    guard let first = nextTick else { return }
    clock = Task { [weak self, sleep] in
      var delay = first
      while true {
        do { try await sleep(delay) } catch { return }
        guard let self, !Task.isCancelled else { return }
        update(now: now())
        guard let next = nextTick else { return }
        delay = next
      }
    }
  }

  /// Seconds until the closed notch changes by itself. Nil when only an event can change it.
  private var nextTick: TimeInterval? {
    if showingSince != nil { return 0.05 }
    if pending != nil { return 1 }
    guard current?.timer != nil, !asleep(), let first = hub.data.featured, first.percent == nil else { return nil }
    // From one hour the timer shows minutes, not seconds. Wake just after each one changes.
    let elapsed = first.elapsed(at: now())
    return elapsed < 3600 ? 1 : 60.5 - elapsed.truncatingRemainder(dividingBy: 60)
  }

  private func update(now: Date) {
    if let pending, now.timeIntervalSince(pending.date) > 12 { self.pending = nil }
    guard !blocked(), hub.data.featured?.state != .attention else {
      clear()
      dismissCards()
      return
    }
    let animated = !OrbitMotion.reduceMotion
    if let showingSince {
      let age = now.timeIntervalSince(showingSince)
      if !fading.isEmpty && age >= NotchMotion.contentFadeOut {
        fading.forEach { $0.orderOut(nil) }
        fading.removeAll()
      }
      if age < (animated ? 3.35 : 3) { return }
      if animated, age < 3.7 {
        if !retracting {
          for (card, g) in zip(cards, targets) { AgentDashboardCompletion.retract(card, in: g) }
          retracting = true
        }
        return
      }
      dismissCards()
    }
    if let pending {
      self.pending = nil
      showingSince = now
      cards = targets.map { pending.panel(in: $0, animated: animated) }
      cards.forEach { $0.orderFrontRegardless() }
      fadeBadges()
      if let first = cards.first {
        NSAccessibility.post(element: first, notification: .announcementRequested, userInfo: [
          .announcement: pending.spoken, .priority: NSAccessibilityPriorityLevel.low.rawValue,
        ])
      }
      return
    }
    guard let chips = Chips(hub, now: now) else { clear(); return }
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
      if !panel.isVisible {
        if animated {
          let fade = CABasicAnimation(keyPath: "opacity")
          fade.fromValue = 0
          fade.toValue = 1
          fade.duration = 0.15
          panel.contentView?.layer?.add(fade, forKey: "restore")
        }
        panel.orderFrontRegardless()
      }
    }
  }
}
