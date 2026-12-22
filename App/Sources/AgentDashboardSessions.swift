import AppKit

@MainActor
final class AgentDashboardSessions: NSScrollView {
  let hub: OrbitWorkspace
  private let canvas = AgentUsageCanvas(), column = AgentUsageCanvas()
  private let list = NSScrollView()
  private let hosts = AgentDashboardHosts()
  private(set) var rows: [UUID: AgentProviderRow] = [:]
  private(set) var selected: UUID?
  private var live: [UUID] = [], finished: [UUID] = []
  private var expanded = false
  private var visible: [UUID] { live + (expanded ? finished : []) }
  /// Background agents, one line for each. They are not sessions: no choice, count, clock or action.
  private(set) var groups: [AgentUsageCanvas] = []
  private var presence: [AgentSnapshot.Presence] = []
  /// Everything that is over. Each row says how: a detected agent that exits is Ended, never Completed.
  let folder = NotchHit("Ended", run: {})
  let inspector = AgentUsageCanvas(), stats = AgentUsageCanvas()
  private let header = AgentUsageCanvas()
  let plan = AgentDashboardPlan()
  let toggle = StudyButton("Plan", glyph: .rows, look: .notch, palette: .night)
  private let spinner = AgentActivityDots(spinner: true), ribbon = AgentActivityDots(spinner: false)
  private var planWatch: UUID?
  private(set) var composer: AgentDashboardComposer?
  var review: ((UUID) -> Void)?

  init(hub: OrbitWorkspace) {
    self.hub = hub
    super.init(frame: .zero)
    for scroll in [self, list] {
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
    }
    hasHorizontalScroller = true
    documentView = canvas
    list.documentView = column
    hosts.changed = { [weak self] in self?.rows.values.forEach { $0.needsDisplay = true } }
    canvas.addSubview(list)
    canvas.addSubview(inspector)
    inspector.wantsLayer = true
    inspector.layer?.backgroundColor = NSColor.study(0x1D1D1F).cgColor
    inspector.layer?.cornerRadius = 16
    inspector.addSubview(header)
    inspector.addSubview(stats)
    inspector.addSubview(plan)
    inspector.addSubview(toggle)
    inspector.addSubview(spinner)
    inspector.addSubview(ribbon)
    toggle.fontSize = 11
    toggle.run = { [weak self] in
      guard let self else { return }
      planWatch = planWatch == selected ? nil : selected
      update()
      if !OrbitMotion.reduceMotion {
        let view: NSView = plan.isHidden ? stats : plan
        view.enterNotch()
      }
    }
    column.addSubview(folder)
    folder.run = { [weak self] in
      guard let self else { return }
      expanded.toggle()
      if !expanded, let id = live.first, let selected, finished.contains(selected) { self.selected = id }
      update()
      layoutSubtreeIfNeeded()
      folder.scrollToVisible(folder.bounds)
    }
    folder.paint = { [weak self] rect, hot in
      guard let self else { return }
      let base = NSColor.study(0x333337)
      UsageInk.box(NSRect(x: 0, y: 0, width: rect.width * 0.4, height: 22), base, 7)
      UsageInk.box(NSRect(x: 0, y: 7, width: rect.width, height: 25), base, 8)
      UsageInk.box(NSRect(x: rect.width - 86, y: 12, width: 54, height: 21), .study(0x56565B), 7)
      UsageInk.box(NSRect(x: 0, y: 18, width: rect.width, height: 36), hot ? .study(0x505055) : .study(0x414146), 9)
      NotchInk.text("Ended", 12, 600, .white, x: 12, mid: 36, width: rect.width - 72)
      NotchInk.text("\(finished.count)", 11, 600, .white, x: rect.width - 58, mid: 36, width: 28, align: .center)
      (expanded ? StudyIcon.up : .down).draw(in: NSRect(x: rect.width - 24, y: 30, width: 12, height: 12), color: NotchInk.quiet)
    }
  }
  required init?(coder: NSCoder) { nil }

  private func choose(_ id: UUID, focus: Bool) {
    guard let row = rows[id], visible.contains(id) else { return }
    selected = id
    update()
    if focus { window?.makeFirstResponder(row) }
    row.scrollToVisible(row.bounds)
  }

  private static func number(_ value: Int?) -> String {
    value?.formatted(.number.notation(.compactName).precision(.significantDigits(1...3))) ?? "—"
  }

  func invalidateDraft() {
    guard let composer else { return }
    if let s = hub.data.sessions.first(where: { $0.id == selected }),
       composer.matches(s) { return }
    composer.discard()
    self.composer = nil
  }

  func update() {
    let sessions = hub.data.sessions.filter { $0.agent != nil }
    let ids = Set(sessions.map(\.id))
    for id in rows.keys where !ids.contains(id) { rows.removeValue(forKey: id)?.removeFromSuperview() }
    let running = sessions.filter { $0.finished == nil }.map(\.id)
    let ended = sessions.filter { $0.finished != nil }.map(\.id)
    if selected.map({ !ids.contains($0) }) ?? true {
      selected = sessions.first { $0.state == .attention }?.id ?? running.first ?? ended.first
      expanded = running.isEmpty
    } else if let selected, live.contains(selected), ended.contains(selected) { expanded = true }
    invalidateDraft()
    // Discovery can prepend a whole app's sessions. Keep the existing rows
    // under the pointer and append newcomers to the scrolling column.
    let before = Set(live), ongoing = Set(running)
    live = live.filter { ongoing.contains($0) } + running.filter { !before.contains($0) }
    finished = ended
    folder.isHidden = ended.isEmpty
    folder.setAccessibilityValue("\(ended.count), " + (expanded ? "expanded" : "collapsed"))
    folder.needsDisplay = true
    if presence != hub.agentPresence {
      presence = hub.agentPresence
      groups.forEach { $0.removeFromSuperview() }
      groups = presence.map { item in
        let line = AgentUsageCanvas()
        line.describe(item.label, "")
        line.setAccessibilityRole(.staticText)
        line.toolTip = item.label
        line.paint = { rect in
          AgentMark.draw(item.agent, in: NSRect(x: 13, y: rect.midY - 9, width: 18, height: 18))
          // The column is narrow, so a longer line wraps instead of losing its end.
          let text = NSAttributedString(string: item.label, attributes: [
            .font: NSFont.study(11, 450), .foregroundColor: NotchInk.quiet, .kern: -0.16])
          let room = NSSize(width: rect.width - 52, height: rect.height)
          let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
          let height = min(room.height, ceil(text.boundingRect(with: room, options: options).height))
          text.draw(with: NSRect(x: 44, y: ((rect.height - height) / 2).rounded(), width: room.width, height: height), options: options)
        }
        column.addSubview(line)
        return line
      }
    }
    for s in sessions {
      let id = s.id, d = hub.agents.details[id]
      let name = s.agent ?? s.app
      let row = rows[id] ?? AgentProviderRow(name)
      if rows[id] == nil {
        rows[id] = row
        column.addSubview(row)
        row.pick = { [weak self] in self?.choose(id, focus: false) }
        row.move = { [weak self] offset in
          guard let self, let i = visible.firstIndex(of: id), visible.indices.contains(i + offset) else { return }
          choose(visible[i + offset], focus: true)
        }
      }
      if row.chosen != (id == selected) {
        row.chosen = id == selected
        row.needsDisplay = true
      }
      row.isHidden = s.finished != nil && !expanded
      let found = AgentRowText(s, hub: hub)
      let title = d?.title ?? d?.project ?? found?.title ?? name
      let word = hub.word(s), status = word ?? s.dashboardStatus(d)
      let tint = status == "Turn finished" || status == "Your turn" ? NotchInk.quiet : s.tint(light: false)
      let runs = status == "Running" || status == "Working"
      let action = runs ? d?.action ?? status : status
      let app = found?.source ?? s.app, bundle = s.bundle, fallback = s.glyph
      hosts.request(bundle)
      let tokens = Self.number(d?.tokens)
      let rate = runs ? d?.rate.map { $0.formatted(.number.precision(.fractionLength(0...1))) + " t/s" } : nil
      let time = hub.clock(s)
      let summary = [title, app, status, action == status ? nil : action, d?.tokens.map { "\($0) tokens" }, rate ?? time.spokenTime]
        .compactMap { $0 }.joined(separator: ", ")
      if row.chosen { inspect(s, d, title: title, rate: rate) }
      guard row.summary != summary else { continue }
      row.summary = summary
      row.toolTip = summary
      row.paint = { [weak row, hosts] rect, hot in
        UsageInk.box(rect, .study(row?.chosen == true ? 0x37373B : hot ? 0x2A2A2E : 0x1D1D1F), 12)
        AgentMark.draw(name, in: NSRect(x: 9, y: 15, width: 26, height: 26))
        UsageInk.box(NSRect(x: 27, y: 12, width: 11, height: 11), .black, 5.5)
        UsageInk.box(NSRect(x: 29, y: 14, width: 7, height: 7), tint, 3.5)
        NotchInk.text(title, 12, 550, .white, x: 44, mid: 13, width: rect.width - (tokens == "—" ? 52 : 102))
        if tokens != "—" {
          NotchInk.text(tokens, 11, 550, .white, x: rect.width - 57, mid: 13, width: 49, align: .right, tabular: true)
        }
        hosts.draw(bundle, fallback: fallback, in: NSRect(x: 43, y: 21, width: 14, height: 14))
        NotchInk.text(app, 10.5, 500, NotchInk.quiet, x: 60, mid: 28, width: rect.width - 68)
        NotchInk.text(action, 11, 450, tint, x: 44, mid: 43, width: rect.width - 108)
        NotchInk.text(rate ?? time, 10, 500, rate == nil ? NotchInk.quiet : tint, x: rect.width - 63, mid: 43, width: 55,
                      align: .right, tabular: true)
      }
    }
    inspector.isHidden = selected == nil
    needsLayout = true
  }

  private func inspect(_ s: WatchSession, _ d: AgentDetails?, title: String, rate: String?) {
    let now = Date(), status = hub.word(s) ?? s.dashboardStatus(d)
    let tint = status == "Your turn" ? NotchInk.quiet : s.tint(light: false)
    let working = status == "Working" || status == "Running" && d != nil
    let subtitle = [title == s.agent ? nil : s.agent, s.app, d?.project == title ? nil : d?.project, d?.model].compactMap { $0 }.joined(separator: " · ")
    header.describe(title, subtitle + ", " + status)
    header.toolTip = title + " · " + subtitle
    header.paint = { rect in
      NotchInk.text(title, 14, 600, .white, x: 0, mid: 11, width: rect.width - 126)
      NotchInk.text(subtitle, 11, 450, NotchInk.quiet, x: 0, mid: 31, width: rect.width - 96)
      UsageInk.box(NSRect(x: rect.width - 101, y: 1, width: 101, height: 21), tint.withAlphaComponent(0.15), 11)
      NotchInk.text(status, 11, 550, tint, x: rect.width - 100, mid: 11, width: 99, align: .center)
    }
    spinner.update(working)
    ribbon.update(working)
    let steps = d?.plan ?? []
    toggle.isHidden = steps.isEmpty
    if planWatch != s.id || steps.isEmpty { planWatch = nil }
    plan.isHidden = planWatch == nil
    stats.isHidden = !plan.isHidden
    if !steps.isEmpty {
      let count = (d?.completed.map { String($0) } ?? "–") + "/\(steps.count)"
      toggle.title = plan.isHidden ? "Plan " + count : count
      toggle.setAccessibilityLabel((plan.isHidden ? "Show plan, " : "Show activity, ") + count)
      toggle.isOn = !plan.isHidden
      plan.update(id: s.id, steps: steps, completed: d?.completed, working: working)
    }
    let turn = d?.turnStarted.map { start in
      let duration = (s.finished ?? now).timeIntervalSince1970 - Double(start)
      return s.state == .paused || status == "Turn finished" || duration < 0 ? "—" : WatchSession.clock(duration)
    } ?? "—"
    let elapsed = hub.clock(s, at: now)
    let tokens = Self.number(d?.tokens)
    let counts = [("Input", d?.input), ("Output", d?.output), ("Cache", d?.cache), ("Context", d?.context)]
    let activity = s.state == .attention ? "Review this request in the source app" : d?.action ?? d?.summary ?? s.method
    let metrics = counts.map { $0.0 + " " + Self.number($0.1) }
    let used = d?.contextUsed, capacity = d?.context
    if d?.hasLiveNumbers != true {
      var facts = [("Started", s.started.formatted(date: .abbreviated, time: .shortened))]
      if let end = s.finished { facts.append((status, hub.about(s) + end.formatted(date: .abbreviated, time: .shortened))) }
      if let percent = s.percent { facts.append(("Progress", "\(percent)%")) }
      if let activity = d?.action ?? d?.summary { facts.append(("Activity", activity)) }
      stats.describe("Session", (["Elapsed " + elapsed.spokenTime, status] + facts.map { $0.0 + " " + $0.1.spokenTime }).joined(separator: ", "))
      stats.paint = { rect in
        NotchInk.text(elapsed, 22, 600, .white, x: 0, mid: 20, width: rect.width - 52, tabular: true)
        NotchInk.text("Elapsed", 11, 500, NotchInk.quiet, x: 0, mid: 22, width: rect.width, align: .right)
        UsageInk.box(NSRect(x: 0, y: 41, width: rect.width, height: 1), NotchInk.rule)
        for (i, fact) in facts.enumerated() {
          let y = 59 + CGFloat(i) * 20
          NotchInk.text(fact.0, 11.5, 450, NotchInk.quiet, x: 0, mid: y, width: 90)
          NotchInk.text(fact.1, 11.5, 500, .white, x: 90, mid: y, width: rect.width - 90, align: .right)
        }
      }
    } else {
      stats.describe("Activity", (["\(tokens) tokens", rate ?? "Rate unavailable", "Turn \(turn)", "Session \(elapsed)",
        "Context used \(Self.number(used))"] + metrics + [activity]).joined(separator: ", "))
      stats.paint = { rect in
        let w = rect.width
        let n = NotchInk.text(tokens, 26, 600, .white, x: 0, mid: 24, width: 102, tabular: true)
        NotchInk.text("tokens", 11, 500, NotchInk.quiet, x: n + 5, mid: 29, width: 40)
        if let rate { NotchInk.text(rate, 11, 500, tint, x: n + 48, mid: 29, width: w - n - 194) }
        for (i, value) in [turn, elapsed].enumerated() {
          let x = w - 145 + CGFloat(i) * 75
          NotchInk.text(i == 0 ? "Turn" : "Session", 10, 500, NotchInk.quiet, x: x, mid: 10, width: 70, align: .right)
          NotchInk.text(value, 13, 600, .white, x: x, mid: 29, width: 70, align: .right, tabular: true)
        }
        let track = NSRect(x: 0, y: 49, width: w, height: 5)
        UsageInk.box(track, .study(0x39393E), 2.5)
        if let used, let capacity, capacity > 0 {
          UsageInk.box(NSRect(x: 0, y: 49, width: w * min(1, CGFloat(used) / CGFloat(capacity)), height: 5), tint, 2.5)
        }
        for (i, metric) in metrics.enumerated() {
          NotchInk.text(metric, 10.5, 500, NotchInk.quiet, x: CGFloat(i) * w / 4, mid: 71, width: w / 4,
                        align: i == 3 ? .right : .left)
        }
        NotchInk.text(activity, 11.5, 500, tint, x: 0, mid: 99, width: w)
      }
    }
    if composer == nil {
      let footer = AgentDashboardComposer(s, destination: .init(s, hub: hub), hub: hub)
      footer.review = { [weak self] in self?.review?($0) }
      inspector.addSubview(footer)
      composer = footer
    }
  }

  override func layout() {
    super.layout()
    let w = max(560, contentSize.width), h = max(250, contentSize.height)
    canvas.setFrameSize(NSSize(width: w, height: h))
    let left = floor(w * 0.326)
    list.frame = NSRect(x: 0, y: 0, width: left, height: h)
    var y: CGFloat = 0
    func place(_ ids: [UUID]) {
      for id in ids {
        rows[id]?.frame = NSRect(x: 0, y: y, width: left, height: 56)
        y += 60
      }
    }
    place(live)
    for line in groups {
      line.frame = NSRect(x: 0, y: y, width: left, height: 32)
      y += 36
    }
    if !finished.isEmpty {
      folder.frame = NSRect(x: 0, y: y + 3, width: left, height: 54)
      y += 61
      if expanded { place(finished) }
    }
    column.setFrameSize(NSSize(width: left, height: max(h, y)))
    inspector.frame = NSRect(x: left + 12, y: 0, width: w - left - 12, height: h)
    let inner = inspector.frame.width - 28
    header.frame = NSRect(x: 14, y: 10, width: inner, height: 44)
    stats.frame = NSRect(x: 14, y: 55, width: inner, height: h - 130)
    toggle.frame = NSRect(x: inner - 75, y: 35, width: 89, height: 22)
    plan.frame = NSRect(x: 14, y: 61, width: inner, height: h - 140)
    spinner.frame = NSRect(x: inner - 110, y: 12, width: 18, height: 18)
    ribbon.frame = NSRect(x: 14, y: h - 65, width: inner, height: 12)
    composer?.frame = NSRect(x: 14, y: h - 42, width: inner, height: 30)
  }
}
