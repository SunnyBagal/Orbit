import AppKit

/// Only provider marks, counts, a timer someone started and the featured watch's current
/// quota cross into the closed notch. A task or a folder is named only when its agent asks: by the banner in sight,
/// by the badge for VoiceOver.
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
    /// Watches that ask for a decision, and whether nothing runs beside them.
    let waiting: Int
    let alone: Bool
    /// The one agent that asks, by the title of its row. Only spoken: the wing has no room for it.
    let who: String?
    /// The icon beside the count while an agent works, not merely runs.
    let thinking: AgentThinking?
    /// Clips that ⌘V still pastes from the queue, or all in it while Collect fills it; 0 while both are off.
    let queue: Int
    let collects: Bool
    var showsQueue: Bool { queue > 0 || collects }
    /// Nothing but the queue shows, so it has both wings to itself.
    let onlyQueue: Bool

    /// The first running watch, or the one that asks when nothing runs.
    static func first(_ data: WorkspaceRecord) -> WatchSession? {
      data.sessions.first { $0.state == .running } ?? data.featured
    }

    static func waiting(_ data: WorkspaceRecord) -> Int { data.sessions.count { $0.state == .attention } }

    /// Nil when nothing runs, and while a watch asks for a decision unless `waiting` counts it.
    @MainActor init?(_ hub: OrbitWorkspace, now: Date, waiting: Int = 0) {
      collects = hub.collector.isOn
      queue = collects ? hub.data.queue.count : hub.pasteMode?.remaining ?? 0
      guard let first = Self.first(hub.data), waiting > 0 || hub.data.featured?.state != .attention else {
        guard queue > 0 || collects else { return nil }
        (names, count, remaining, timer, reported, self.waiting, alone, who, thinking, onlyQueue) = ([], 0, nil, nil, false, 0, false, nil, nil, true)
        return
      }
      onlyQueue = false
      self.waiting = waiting
      alone = first.state == .attention
      let asks = waiting == 1 ? hub.data.sessions.first { $0.state == .attention } : nil
      who = asks.flatMap { s in AgentWords(s.id, hub: hub).flatMap { $0.title == s.agent ? nil : $0.title.quoted } }
      let running = hub.data.sessions.filter { $0.state == .running }.compactMap(\.agent)
      var seen: Set<String> = []
      names = Array(running.filter { seen.insert($0).inserted }.prefix(3))
      count = running.count
      let details = first.agent == nil || alone ? nil : hub.agents.details[first.id]
      reported = details != nil
      thinking = hub.data.sessions.contains { s in
        s.agent != nil && s.state == .running && (hub.word(s).map { $0 == "Working" } ?? hub.agents.details[s.id].map { $0.action != "Turn finished" } ?? false)
      } ? hub.agentThinking : nil
      remaining = details?.remaining(at: now)
      // Only a timer someone started shows a clock. A detected agent may just be idle.
      let progress = reported || hub.detected[first.id] != nil ? "" :
        WorkspaceNotch.chipProgress(first, waiting: alone ? waiting : 0, at: now)
      timer = progress.isEmpty ? nil : progress
    }

    /// Room on the left for the request when a badge already fills the wing.
    var lead: CGFloat { waiting > 0 && !alone ? 32 : 0 }

    /// Room before everything else for the queue, when other badges fill the wings.
    var queueRoom: CGFloat { showsQueue && !onlyQueue ? 51 : 0 }
    static let queueInk = NSColor.study(0x78BDFF)
    private var queueIcon: StudyIcon { collects ? .plus : .stack }

    var spoken: String {
      let pasting = !showsQueue ? nil : collects ? "Collect is on, \(QueueCollector.clips(queue)) in the queue" : "⌘V pastes the queue, \(queue) left"
      guard !onlyQueue else { return pasting ?? "" }
      let agents = count == 0 ? nil : "\(count) \(count == 1 ? "agent" : "agents") running, " + names.joined(separator: ", ")
      let asking = waiting == 0 ? nil : waiting == 1 ? "1 needs attention" + (who.map { ", " + $0 } ?? "") : "\(waiting) need attention"
      return [pasting, asking, timer.map { "Watch " + $0 }, agents, remaining.map { "\($0)% remaining" }].compactMap { $0 }.joined(separator: ", ")
    }

    /// Where the moving icon goes. Nil when a timer has the wing, or nothing works.
    @MainActor func icon(in rect: NSRect) -> NSRect? {
      guard thinking != nil, timer == nil, !alone else { return nil }
      let x = rect.width - (remaining == nil ? 0 : 51) - WorkspaceNotch.chipWing
      return NSRect(x: x + 5, y: rect.midY - 7.5, width: 15, height: 15)
    }

    /// Around the count of agents while one reports.
    @MainActor private static func ring(center: NSPoint, radius: CGFloat, tint: NSColor) {
      for i in 0..<12 {
        let angle = CGFloat(i) * .pi / 6, r: CGFloat = radius / 6
        UsageInk.box(NSRect(x: center.x + cos(angle) * radius - r, y: center.y + sin(angle) * radius - r,
                            width: 2 * r, height: 2 * r), tint.withAlphaComponent(CGFloat(i + 3) / 14), r)
      }
    }

    @MainActor func draw(_ full: NSRect) {
      var rect = full
      let mid = rect.midY, wing = WorkspaceNotch.chipWing, left = queue < 1000 ? "\(queue)" : "999+"
      if onlyQueue {
        NSColor.black.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: -12, width: rect.width, height: rect.height + 12), xRadius: 12, yRadius: 12).fill()
        queueIcon.draw(in: NSRect(x: 14, y: mid - 7, width: 14, height: 14), color: Self.queueInk)
        NotchInk.text(left, 11, 600, Self.queueInk, x: rect.width - wing, mid: mid, width: wing, align: .center, tabular: true)
        return
      }
      if showsQueue {
        UsageInk.box(NSRect(x: 0, y: 1, width: 44, height: rect.height - 2), .black, 11)
        queueIcon.draw(in: NSRect(x: 6, y: mid - 5.5, width: 11, height: 11), color: Self.queueInk)
        NotchInk.text(left, queue < 100 ? 11 : 8, 600, Self.queueInk, x: 18, mid: mid, width: 24, align: .center, tabular: true)
        let move = NSAffineTransform()
        move.translateX(by: queueRoom, yBy: 0)
        move.concat()
        rect.size.width -= queueRoom
      }
      let width = rect.width - (remaining == nil ? 0 : 51)
      NSColor.black.setFill()
      NSBezierPath(roundedRect: NSRect(x: 0, y: -12, width: width, height: rect.height + 12), xRadius: 12, yRadius: 12).fill()
      if waiting > 0 {
        NotchInk.text("● \(waiting)", 11, 600, NotchInk.orange, x: alone ? 0 : 4, mid: mid, width: alone ? wing : lead, align: .center)
      }
      if names.isEmpty, !alone {
        StudyIcon.pulse.draw(in: NSRect(x: lead + 14, y: mid - 7, width: 14, height: 14), color: NotchInk.mint)
      }
      // Side by side, so no logo covers another. Three share the wing at a smaller size.
      let side: CGFloat = names.count > 2 ? 12 : 16, step = side + 2
      for i in names.indices {
        let x = lead + (wing - side - CGFloat(names.count - 1) * step) / 2 + CGFloat(i) * step
        AgentMark.draw(names[i], in: NSRect(x: x, y: mid - side / 2, width: side, height: side))
      }
      if let timer {
        NotchInk.text(timer, 11, 600, NotchInk.orange, x: width - wing - 2, mid: mid, width: wing, align: .center, tabular: true)
        return
      }
      if alone { return }
      if thinking != nil {
        NotchInk.text("\(count)", count < 100 ? 11 : 9, 600, .white, x: width - wing + 21, mid: mid, width: wing - 25, align: .center)
      } else if reported { Self.ring(center: NSPoint(x: width - wing / 2, y: mid), radius: 9, tint: NotchInk.orange) }
      if thinking == nil { NotchInk.text("\(count)", count < 10 ? (reported ? 10 : 11) : 8, 600, .white, x: width - wing, mid: mid, width: wing, align: .center) }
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
      if Self.region(.zero, chips: current) != Self.region(.zero, chips: oldValue) {
        regionChanged?()
      }
    }
  }
  private var clock: Task<Void, Never>?
  private var pending: AgentDashboardCompletion?
  private var cards: [OrbitPanel] = []
  private var fading: [OrbitPanel] = []
  /// A permission request, in place of the badges and the finished card.
  private(set) lazy var banner = AgentRequestBanner(hub: hub)
  private var showingSince: Date?
  private var retracting = false
  /// Something covers the notch, so nothing shows.
  var blocked: () -> Bool = { false }
  /// The person is busy elsewhere in Orbit, so the finished card waits. The badges stay.
  var holdsCard: () -> Bool = { false }
  /// The screen is locked or asleep, so no clock shows.
  var asleep: () -> Bool = { false }
  /// The clipboard check runs and calls `poll`, so a timer needs no clock of its own.
  var polled: () -> Bool = { false }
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
    rect.origin.x -= chips.lead + chips.queueRoom
    rect.size.width += chips.lead + chips.queueRoom
    return rect
  }

  func configure(_ next: [NotchGeometry]) {
    if next.map(\.notchRect) != targets.map(\.notchRect) || next.map(\.screenFrame) != targets.map(\.screenFrame) {
      clear()
      dismissCards()
      banner.hide()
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

  /// Moves a started timer on the clipboard check's own wake. The finished card has its own clock.
  func poll() {
    guard current?.timer != nil, pending == nil, showingSince == nil else { return }
    update(now: now())
  }

  /// Seconds until the closed notch changes by itself. Nil when only an event or `poll` can change it.
  private var nextTick: TimeInterval? {
    if showingSince != nil { return 0.05 }
    if pending != nil { return 1 }
    // A hint goes back into the badge once. A request stays, without a clock.
    if let item = banner.item, item.hint != nil { return hub.desk.hintLeft(item.request) + 0.05 }
    guard current?.timer != nil, !asleep(), !polled(), let first = Chips.first(hub.data), first.percent == nil else { return nil }
    // From one hour the timer shows minutes, not seconds. Wake just after each one changes.
    let elapsed = first.elapsed(at: now())
    return elapsed < 3600 ? 1 : 60.5 - elapsed.truncatingRemainder(dividingBy: 60)
  }

  private func update(now: Date) {
    if let pending, now.timeIntervalSince(pending.date) > 12 { self.pending = nil }
    guard !blocked() else {
      clear()
      dismissCards()
      banner.hide()
      return
    }
    if banner.update(targets, animated: !OrbitMotion.reduceMotion) { clear(); dismissCards(); return }
    // A request holds back the finished card, never the badges.
    let waiting = Chips.waiting(hub.data), held = waiting > 0 || holdsCard()
    if held { dismissCards() }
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
    if !held, let pending {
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
    guard let chips = Chips(hub, now: now, waiting: waiting) else { clear(); return }
    guard chips != current else { return }
    if panels.isEmpty {
      panels = targets.map { g in
        let panel = OrbitPanel.trackingWindow(frame: Self.region(g.notchRect, chips: chips))
        panel.ignoresMouseEvents = true
        panel.contentView = NotchDrawing { [weak self] in self?.current?.draw($0) }
        panel.contentView?.setAccessibilityElement(true)
        panel.contentView?.setAccessibilityRole(.staticText)
        panel.contentView?.addSubview(AgentMotionView(.icon(hub.agentThinking), inks: [NotchInk.mint]))
        return panel
      }
    }
    current = chips
    for (panel, g) in zip(panels, targets) {
      let rect = Self.region(g.notchRect, chips: chips)
      let moved = panel.frame != rect
      if moved { panel.setFrame(rect, display: false) }
      panel.contentView?.setAccessibilityLabel(chips.spoken)
      if let icon = panel.contentView?.subviews.first as? AgentMotionView {
        let place = chips.icon(in: NSRect(origin: .zero, size: rect.size))
        if let place { icon.frame = place }
        if let kind = chips.thinking { icon.kind = .icon(kind) }
        icon.running = place != nil
      }
      if !moved, panel.isVisible, chips.timer != nil, let drawing = panel.contentView as? NotchDrawing { drawing.redraw() }
      else { panel.contentView?.needsDisplay = true }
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
