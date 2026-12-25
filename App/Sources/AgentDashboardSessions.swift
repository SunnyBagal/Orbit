import AppKit

@MainActor
final class AgentDashboardSessions: NSScrollView {
  let hub: OrbitWorkspace
  private let canvas = AgentUsageCanvas(), column = AgentUsageCanvas()
  /// The card that holds the list, and what lets its last line fade.
  private let side = AgentUsageCanvas(), list = NSScrollView(), veil = CAGradientLayer()
  private var piles: [NotchHit] = [], highest = 0, abreast = 3
  private var ranks: [UUID: AgentSessionGroup] = [:]
  private(set) var rows: [UUID: AgentProviderRow] = [:]
  private(set) var selected: UUID?
  /// The process of the chosen session while it runs.
  private var place: AgentProcess.ID?
  private var live: [UUID] = [], finished: [UUID] = []
  private var expanded = false
  private var visible: [UUID] { live + (expanded ? finished : []) }
  /// Background agents, one line for each. They are not sessions: no choice, count, clock or action.
  private(set) var groups: [AgentUsageCanvas] = []
  private var presence: [AgentSnapshot.Presence] = []
  /// Everything that is over. Each row says how in its own word: a detected agent that exits is Ended.
  let folder = NotchHit("Completed", run: {})
  let inspector = AgentUsageCanvas(), stats = AgentUsageCanvas()
  private let header = AgentUsageCanvas()
  let plan = AgentDashboardPlan()
  let commands = AgentCommandList()
  let toggle = StudyButton("Plan", glyph: .rows, look: .notch, palette: .night)
  private let spinner: AgentMotionView
  let square: AgentMotionView
  /// What the square leaves room for, and the side that came of it.
  private var room = AgentSquareRoom(), fitted: (id: UUID?, room: AgentSquareRoom, size: NSSize, side: CGFloat, low: Bool)?
  private var works = false
  private var pillWidth: CGFloat = 0
  /// Icons of the apps that agents run in, where Orbit has no logo.
  private let hosts = AgentDashboardHosts()
  private var commandTop: CGFloat = 0
  /// What each row and the right side said last, to fade in only what is new.
  private var shown: [UUID: String] = [:]
  private var inspected: (id: UUID, words: String)?

  static let fade: TimeInterval = 0.2, glide: TimeInterval = 0.32

  /// The new drawing comes in over the old one. Nothing moves with Reduce Motion or off a window.
  private static func crossfade(_ view: NSView) {
    guard view.window != nil, !AgentMotionView.reduceMotion(), let layer = view.layer else { return }
    let fade = CATransition()
    fade.type = .fade
    fade.duration = Self.fade
    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
    layer.add(fade, forKey: "words")
  }

  /// From where it was to where it belongs. One that is new or was hidden just appears.
  private static func glide(_ view: NSView, to frame: NSRect) {
    let old = view.frame
    view.frame = frame
    guard old.minY != frame.minY, old.height > 0, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
          !AgentMotionView.reduceMotion(), let layer = view.layer else { return }
    let move = CABasicAnimation(keyPath: "position.y")
    let now = layer.animation(forKey: "place") == nil ? 0 : (layer.presentation()?.position.y ?? layer.position.y) - layer.position.y
    move.isAdditive = true
    move.fromValue = now != 0 ? now : old.minY - frame.minY
    move.toValue = 0
    move.duration = Self.glide
    move.timingFunction = OrbitMotion.easeSmoothOut
    layer.add(move, forKey: "place")
  }
  private var planWatch: UUID?
  private(set) var composer: AgentDashboardComposer?
  var review: ((UUID) -> Void)?
  /// Shows how to connect that agent.
  var connect: ((String) -> Void)?
  /// In the empty middle of an agent that isn't connected.
  let offer = AgentConnectOffer()

  init(hub: OrbitWorkspace) {
    self.hub = hub
    spinner = AgentMotionView(.icon(hub.agentThinking), inks: [AgentSessionLook.violet])
    square = AgentMotionView(.square(hub.agentEffect), inks: hub.agentSquareInks)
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
    canvas.addSubview(side)
    side.wantsLayer = true
    side.layer?.backgroundColor = AgentHeat.ground.cgColor
    side.layer?.borderColor = AgentHeat.rim.cgColor
    side.layer?.borderWidth = 0.75
    side.layer?.cornerRadius = 18
    side.layer?.cornerCurve = .continuous
    canvas.addSubview(list)
    list.wantsLayer = true
    veil.colors = [NSColor.black, .black, .clear].map(\.cgColor)
    // A scroll view counts from the top, and so does its layer.
    (veil.startPoint, veil.endPoint) = (CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 1))
    canvas.addSubview(inspector)
    inspector.wantsLayer = true
    inspector.layer?.backgroundColor = AgentHeat.ground.cgColor
    inspector.layer?.borderColor = AgentHeat.rim.cgColor
    inspector.layer?.borderWidth = 0.75
    inspector.layer?.cornerRadius = 18
    inspector.layer?.cornerCurve = .continuous
    inspector.addSubview(header)
    inspector.addSubview(stats)
    inspector.addSubview(plan)
    inspector.addSubview(commands)
    commands.isHidden = true // until there is one, so that the words have its room
    inspector.addSubview(toggle)
    inspector.addSubview(spinner)
    inspector.addSubview(square)
    inspector.addSubview(offer)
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
    hosts.changed = { [weak self] in self?.header.needsDisplay = true }
    column.addSubview(folder)
    folder.run = { [weak self] in
      guard let self else { return }
      expanded.toggle()
      if !expanded, let id = live.first, let selected, finished.contains(selected) { self.selected = id }
      update()
      layoutSubtreeIfNeeded()
      reveal(folder)
    }
    folder.radius = 9
    folder.paint = { [weak self] rect, hot in
      guard let self else { return }
      AgentSessionLook.completed(finished.count, expanded: expanded, in: rect, hot: hot)
    }
  }
  required init?(coder: NSCoder) { nil }

  /// One pile of logos for each thing agents do. A press shows its first name below.
  private func showPiles(_ names: [UUID: String]) {
    let sorted = Dictionary(grouping: live) { AgentSessionLook.pile(ranks[$0] ?? .working) }
    highest = sorted.values.map(\.count).max() ?? 0
    if piles.isEmpty {
      piles = AgentSessionLook.piles.map { group in
        let pile = NotchHit(group.name, run: { [weak self] in
          guard let self, let id = live.first(where: { AgentSessionLook.pile(self.ranks[$0] ?? .working) == group }), let row = rows[id] else { return }
          list.contentView.scroll(to: NSPoint(x: 0, y: max(0, min(row.frame.minY, column.frame.height - list.contentView.bounds.height))))
          list.reflectScrolledClipView(list.contentView)
        })
        side.addSubview(pile)
        return pile
      }
    }
    for (group, pile) in zip(AgentSessionLook.piles, piles) {
      let ids = sorted[group] ?? [], chosen = ids.firstIndex { $0 == selected }
      let name = switch group {
      case .needsYou: "NEEDS YOU"
      case .waiting: "WAITING"
      case .yourTurn: "YOUR TURN"
      default: ids.contains { ranks[$0] == .running } ? "RUNNING" : "WORKING"
      }
      pile.setAccessibilityValue("\(ids.count)")
      pile.toolTip = group == .waiting ? "Waiting for background jobs" : nil
      let agents = ids.map { rows[$0]?.name ?? names[$0] ?? "" }
      pile.paint = { [weak self] in AgentSessionLook.pile(agents, group, name, chosen: chosen, in: $0, across: self?.abreast ?? 3, hot: $1) }
    }
    side.paint = { [weak self] rect in
      guard let self, !live.isEmpty else { return }
      UsageInk.box(NSRect(x: 14, y: list.frame.minY - 5, width: rect.width - 28, height: 1), .white.withAlphaComponent(0.13))
    }
    side.needsDisplay = true
  }

  private func choose(_ id: UUID, focus: Bool) {
    guard let row = rows[id], visible.contains(id) else { return }
    selected = id
    update()
    if focus { window?.makeFirstResponder(row) }
    reveal(row)
  }
  /// Into sight, and clear of the fade at the foot of the list.
  private func reveal(_ line: NSView) { line.scrollToVisible(line.bounds.insetBy(dx: 0, dy: -20)) }

  private static func number(_ value: Int?) -> String {
    value.map(AgentUsageChart.amount) ?? "—"
  }

  private static func rate(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(value < 10 ? 0...1 : 0...0)))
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
    for id in shown.keys where !ids.contains(id) { shown[id] = nil }
    for id in rows.keys where !ids.contains(id) { rows.removeValue(forKey: id)?.removeFromSuperview() }
    let running = sessions.filter { $0.finished == nil }.map(\.id)
    let ended = sessions.filter { $0.finished != nil }.map(\.id)
    // `/clear` ends one session and starts another in the same pane: the choice stays with the pane.
    if let place, let selected, !running.contains(selected), let next = running.first(where: { hub.detected[$0]?.process == place }) { self.selected = next }
    if selected.map({ !ids.contains($0) }) ?? true {
      selected = sessions.first { $0.state == .attention }?.id ?? running.first ?? ended.first
      expanded = running.isEmpty
    } else if let selected, live.contains(selected), ended.contains(selected) { expanded = true }
    place = selected.flatMap { hub.detected[$0] }.flatMap { $0.ended == nil ? $0.process : nil }
    invalidateDraft()
    // Discovery can prepend a whole app's sessions. Keep the existing rows
    // under the pointer and append newcomers to the scrolling column.
    let before = Set(live), ongoing = Set(running)
    live = live.filter { ongoing.contains($0) } + running.filter { !before.contains($0) }
    let all = Dictionary(uniqueKeysWithValues: sessions.filter { $0.finished == nil }.map { s in
      (s.id, AgentSessionGroup(hub.detected[s.id].flatMap { _ in AgentWords(s.id, hub: hub) }, asks: s.state == .attention))
    })
    // Stable: a row moves only when its own group changes.
    live = live.enumerated().sorted { a, b in
      let (x, y) = (all[a.element] ?? .over, all[b.element] ?? .over)
      return x == y ? a.offset < b.offset : x < y
    }.map(\.element)
    ranks = all
    finished = ended
    showPiles(Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0.agent ?? $0.app) }))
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
          AgentMark.draw(item.agent, in: NSRect(x: 8, y: rect.midY - 9, width: 18, height: 18))
          // The column is narrow, so a longer line wraps instead of losing its end.
          let text = NSAttributedString(string: item.label, attributes: [
            .font: NSFont.study(11, 450), .foregroundColor: NotchInk.quiet, .kern: -0.16])
          let room = NSSize(width: rect.width - 44, height: rect.height)
          let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
          let height = min(room.height, ceil(text.boundingRect(with: room, options: options).height))
          text.draw(with: NSRect(x: 35, y: ((rect.height - height) / 2).rounded(), width: room.width, height: height), options: options)
        }
        column.addSubview(line)
        return line
      }
    }
    let hidden = hub.agentPrivacy
    for s in sessions {
      let id = s.id, told = hub.agents.details[id], d = hidden ? told?.hidden : told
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
      let words = found?.words
      let title = words?.title ?? d?.title ?? d?.project ?? name
      let word = hub.word(s), status = word ?? s.dashboardStatus(told)
      let tint = words?.ink ?? (status == "Turn finished" || status == "Your turn" ? NotchInk.quiet : s.tint(light: false))
      let runs = status == "Running" || status == "Working"
      let action = words?.line ?? (runs ? d?.action ?? (hidden ? "Working..." : status) : status)
      let app = found?.source ?? s.app
      let tokens = Self.number(d?.tokens)
      let rate = runs ? d?.rate.map { Self.rate($0) + " t/s" } : nil
      let now = Date(), time = words.map { $0.spokenTime(at: now) } ?? hub.clock(s).spokenTime
      let group = s.finished != nil ? .over : ranks[id] ?? .working
      let summary = [title, app, group == .waiting ? group.name : status, action == status ? nil : action, d?.tokens.map { "\($0) tokens" }, rate ?? time]
        .compactMap { $0 }.joined(separator: ", ")
      if row.chosen { inspect(s, d, status: status, acts: told?.action != nil || told?.summary != nil, title: title, rate: rate, words: words) }
      row.time = words?.brief(at: now) ?? (d == nil || s.finished != nil ? hub.about(s) + WatchSession.span(s.elapsed(at: now)) : "")
      // A command by itself, the job it waits for, or "Run npm test" in its own words.
      let said = hub.agent(id)?.said, does = d?.action ?? said?.words
      row.command = hidden || s.finished != nil || words?.moves == false ? nil
        : AgentCommandList.newest(hub.agents.commands[id] ?? [])?.text ?? said?.job ?? does.map { $0.hasPrefix("Run ") ? String($0.dropFirst(4)) : $0 }
      row.paint = { [weak row] rect, hot in
        guard let row else { return }
        AgentSessionLook.draw(.init(agent: name, title: title, line: action, time: row.time, group: group, program: row.program, chosen: row.chosen), in: rect, hot: hot)
      }
      guard row.summary != summary else { continue }
      // Only new words fade in. A time that goes on doesn't.
      let spoken = [title, status, action].joined(separator: "\n")
      if let old = shown[id], old != spoken { Self.crossfade(row) }
      shown[id] = spoken
      row.summary = summary
      row.toolTip = summary
    }
    inspector.isHidden = selected == nil
    needsLayout = true
  }

  private func inspect(_ s: WatchSession, _ d: AgentDetails?, status: String, acts: Bool, title: String, rate: String?, words: AgentWords?) {
    let now = Date(), hidden = hub.agentPrivacy
    let tint = s.finished != nil ? words?.ink ?? s.tint(light: false) : AgentSessionLook.ink(ranks[s.id] ?? .working)
    let steps = d?.plan ?? []
    let working = words?.moves ?? (status == "Working") || status == "Running" && d != nil
    let folder = hidden ? nil : d?.project ?? hub.detected[s.id]?.project?.value
    let host = hub.agent(s.id).map { $0.app == nil } == true ? nil : s.app
    let about = [title == s.agent && !hidden ? nil : s.agent, folder == title ? nil : folder, d?.model].compactMap { $0 }.joined(separator: " · ")
    let subtitle = [about, host ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    let logo = host.flatMap(CompanyLogo.named) ?? CompanyLogo.app(s.bundle), bundle = s.bundle, agent = s.agent ?? s.app
    if host != nil, logo == nil { hosts.request(bundle) }
    let pill = status == "Working" ? "Working..." : status
    pillWidth = ceil(Study.width(pill, .study(11, 550))) + 18
    let pillWidth = self.pillWidth
    header.describe(title, subtitle + ", " + status)
    header.toolTip = title + " · " + subtitle
    header.paint = { [hosts] rect in
      let left = rect.width - pillWidth, x: CGFloat = 43, soft = NSColor.study(0xADA9BA), room = rect.width - x - (steps.isEmpty ? 0 : 96)
      UsageInk.box(NSRect(x: left, y: 2, width: pillWidth, height: 22), tint.withAlphaComponent(0.24), 11)
      NotchInk.text(pill, 11, 550, tint.mixed(0.25, with: .white), x: left, mid: 13, width: pillWidth, align: .center)
      AgentMark.draw(agent, in: NSRect(x: 0, y: 4, width: 32, height: 32))
      NotchInk.text(title, 14, 600, .white, x: x, mid: 11.5, width: left - x - (working ? 34 : 9))
      // The app it runs in keeps its name and logo. The rest gives way.
      let icon = hosts.icon(bundle), pictured = host != nil && (logo != nil || icon != nil)
      let last = host.map { Study.width($0, .study(11, 450)) + 1 } ?? 0, lead = about.isEmpty ? "" : host == nil ? about : about + " · "
      let used = lead.isEmpty ? 0 : min(Study.width(lead, .study(11, 450)) + 1, max(0, room - last - (pictured ? 16 : 0)))
      NotchInk.text(lead, 11, 450, soft, x: x, mid: 33, width: used)
      guard let host else { return }
      var at = x + used + (lead.isEmpty ? 0 : 2)
      if pictured {
        let box = NSRect(x: at, y: 27, width: 12, height: 12)
        if logo?.draw(in: box, light: false) != true { icon?.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil) }
        at += 16
      }
      NotchInk.text(host, 11, 450, soft, x: at, mid: 33, width: x + room - at)
    }
    spinner.kind = .icon(hub.agentThinking)
    square.kind = .square(hub.agentEffect)
    square.inks = hub.agentSquareInks
    spinner.running = working
    works = working
    if !working { square.running = false }
    toggle.isHidden = steps.isEmpty
    if planWatch != s.id || steps.isEmpty { planWatch = nil }
    plan.isHidden = planWatch == nil
    stats.isHidden = !plan.isHidden
    commands.alphaValue = plan.isHidden ? 1 : 0
    if !steps.isEmpty {
      let count = (d?.completed.map { String($0) } ?? "–") + "/\(steps.count)"
      toggle.title = plan.isHidden ? "Plan " + count : count
      toggle.setAccessibilityLabel((plan.isHidden ? "Show plan, " : "Show activity, ") + count)
      toggle.isOn = !plan.isHidden
      plan.update(id: s.id, steps: steps, completed: d?.completed, working: working)
    }
    // Only times that a source gave. What nobody knows leaves no gap.
    var times: [(label: String, value: String)] = []
    if let words {
      if let time = words.time(at: now) { times.append((words.clock, time)) }
      if let began = words.began { times.append(("Session", WatchSession.span((s.finished ?? now).timeIntervalSince(began)))) }
    } else {
      if let start = d?.turnStarted, s.state != .paused, status != "Turn finished" {
        let turn = (s.finished ?? now).timeIntervalSince1970 - Double(start)
        if turn >= 0 { times.append(("Turn", WatchSession.span(turn))) }
      }
      times.append(("Session", WatchSession.span(s.elapsed(at: now))))
    }
    let tokens = Self.number(d?.tokens)
    let counts = [("Input", d?.input), ("Output", d?.output), ("Cache", d?.cache), ("Context", d?.context)]
    let activity = words?.detail ?? (s.state == .attention ? "Review this request in the source app" : hidden && acts ? "Hidden" : d?.action ?? d?.summary ?? s.method)
    // A number on its way keeps its place, quietly. One that never comes leaves none.
    let coming = working && hub.detected[s.id]?.began != nil
    let metrics = counts.filter { $0.1 != nil }.map { $0.0 + " " + Self.number($0.1) }
    // Claude Code counts tokens for Orbit only in sessions that started after Connect.
    let restart = d != nil && d?.tokens == nil && s.agent == "Claude" && hub.detected[s.id].map { $0.key != nil && $0.began == nil && $0.ended == nil } == true
    let used = d?.contextUsed, capacity = d?.context
    let said = [title, subtitle, pill, activity].joined(separator: "\n")
    if let inspected, inspected.words != said { [header, stats].forEach(Self.crossfade) }
    inspected = (s.id, said)
    // Privacy mode hides commands everywhere, and VoiceOver reads what this view holds.
    commands.show(hidden ? [] : hub.agents.commands[s.id] ?? [], at: now, activity: 0)
    let lists = !commands.isHidden
    let runs = AgentCommandList.newest(hidden ? [] : hub.agents.commands[s.id] ?? []) != nil
    @MainActor func clocks(_ rect: NSRect, _ soft: NSColor) -> CGFloat {
      // Each as wide as it needs, so a long one never runs into the next.
      var right = rect.width
      for time in times.reversed() {
        let width = max(Study.width(time.value, .study(16.5, 650, tabular: true)), Study.width(time.label, .study(10.5, 500))) + 1
        NotchInk.text(time.label, 10.5, 500, soft, x: right - width, mid: 10, width: width, align: .right)
        NotchInk.text(time.value, 16.5, 650, .white, x: right - width, mid: 29, width: width, align: .right, tabular: true)
        right -= width + 13
      }
      return right
    }
    // A running command stands where the activity line would say it again.
    commandTop = runs ? 91 : 118
    let beside = times.reduce(0) { $0 + 14 + max(Study.width($1.value, .study(16.5, 650, tabular: true)), Study.width($1.label, .study(10.5, 500))) }
    room = AgentSquareRoom(commands: lists ? hub.agents.commands[s.id] ?? [] : [])
    // One that asks has Turn on Allow at its foot instead.
    offer.isHidden = !(AgentConnectSheet.suggests && s.agent == "Claude" && s.finished == nil && s.state != .attention && d == nil && plan.isHidden)
    let spokenTimes = times.map { $0.label + " " + $0.value }
    if d?.hasLiveNumbers != true {
      var facts: [(String, String)] = []
      if words == nil { facts.append(("Started", s.started.formatted(date: .abbreviated, time: .shortened))) }
      if let end = s.finished { facts.append((status, hub.about(s) + end.formatted(date: .abbreviated, time: .shortened))) }
      if let percent = s.percent { facts.append(("Progress", "\(percent)%")) }
      if restart { facts.append(("Tokens", "After a restart")) }
      let factTop: CGFloat = runs ? 58 : 84
      commandTop = facts.isEmpty ? runs ? 48 : 70 : factTop + CGFloat(facts.count) * 21 - 6
      stats.describe("Session", ([activity, status] + spokenTimes + facts.map { $0.0 + " " + $0.1.spokenTime }).joined(separator: ", "))
      // No counts, so what it does takes their place.
      let line = NSAttributedString(string: activity, attributes: [
        .font: NSFont.study(15, 600), .foregroundColor: words?.rank == .yourTurn ? NSColor.study(0xADADB4) : NSColor.white, .kern: -0.2])
      let height: CGFloat = runs ? 20 : facts.isEmpty ? 60 : 70
      room.say(line, height: height, beside: beside + 6)
      room.keep(facts.map { 96 + Study.width($0.1, .study(11.5, 500)) } + [beside + 126])
      stats.paint = { rect in
        let soft = NSColor.study(0xADA9BA), room = clocks(rect, soft)
        line.draw(with: NSRect(x: 0, y: 3, width: max(120, room - 6), height: height), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        for (i, fact) in facts.enumerated() {
          let y = factTop + CGFloat(i) * 21
          NotchInk.text(fact.0, 11.5, 450, soft, x: 0, mid: y, width: 90)
          NotchInk.text(fact.1, 11.5, 500, .white, x: 90, mid: y, width: rect.width - 90, align: .right)
        }
      }
    } else {
      stats.describe("Activity", (["\(tokens) tokens", rate ?? "Rate unavailable", "Context used \(Self.number(used))"] + spokenTimes + metrics + [activity]).joined(separator: ", "))
      let speed = rate.map { $0.replacingOccurrences(of: "t/s", with: "tok/s") }
      let line = NSAttributedString(string: activity, attributes: [
        .font: NSFont.study(11.5, 550), .foregroundColor: s.state == .attention ? tint : .study(0xDADADF), .kern: -0.16])
      if !runs { room.say(line, height: lists ? 17 : 34) }
      let rows = AgentSquareRoom.rows(tokens: tokens, speed: speed, times: beside, counts: counts.map { ($0.0, $0.1.map(Self.number)) }, coming: coming)
      // The gaps between the counts can close that much without anything else giving way.
      room.keep([rows[0], rows[1] - 14, rows[2]])
      stats.paint = { rect in
        let w = rect.width, soft = NSColor.study(0xADA9BA)
        var x = NotchInk.text(tokens, 29, 700, .white, x: 0, mid: 24.5, width: w * 0.4, tabular: true) + 8
        x += NotchInk.text("tokens", 11, 500, soft, x: x, mid: 30.5, width: 60) + 8
        if let speed { NotchInk.text(speed, 11, 550, tint, x: x, mid: 30.5, width: 80, tabular: true) }
        _ = clocks(rect, soft)
        AgentSessionLook.bar(capacity.map { $0 > 0 ? CGFloat(used ?? 0) / CGFloat($0) : 0 } ?? 0, in: NSRect(x: 0, y: 51, width: w, height: 5.5))
        // In a narrow card the gaps give way first, then the little squares, so that no number runs into the next.
        let short = rows[1] - 10.5 - w, marked = short <= 13, tight = min(6.5, (max(0, marked ? short : short - 31.5) / 2).rounded(.up))
        x = 0
        for (i, metric) in counts.enumerated() {
          if metric.1 == nil {
            guard coming else { continue }
            UsageInk.box(NSRect(x: i == 3 ? w - 74 : x, y: 70, width: i == 3 ? 74 : 62, height: 8), .white.withAlphaComponent(0.08), 4)
            if i < 3 { x += 77 }
            continue
          }
          let value = Self.number(metric.1), width = Study.width(value, .study(11.25, 600))
          if i == 3 {
            let label = Study.width(metric.0, .study(11.25, 500))
            NotchInk.text(metric.0, 11.25, 500, soft, x: w - width - label - 5, mid: 74, width: label + 1)
            NotchInk.text(value, 11.25, 600, .white, x: w - width - 1, mid: 74, width: width + 1)
          } else {
            if marked { UsageInk.box(NSRect(x: x, y: 71.5, width: 5, height: 5), AgentHeat.ink([0.6, 0.74, 0.88][i]), 1.2) } else { x -= 10.5 }
            x += NotchInk.text(metric.0, 11.25, 500, soft, x: x + 10.5, mid: 74, width: 60) + 16.5
            x += NotchInk.text(value, 11.25, 600, .white, x: x, mid: 74, width: 60) + 15.5 - tight
          }
        }
        guard !runs else { return }
        line.draw(with: NSRect(x: 0, y: 98, width: w, height: lists ? 17 : 34), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
      }
    }
    room.commandTop = commandTop
    if composer == nil {
      let footer = AgentDashboardComposer(s, destination: .init(s, hub: hub), hub: hub)
      footer.review = { [weak self] in self?.review?($0) }
      footer.connect = { [weak self] in self?.connect?($0) }
      inspector.addSubview(footer)
      composer = footer
    }
  }

  /// The square's side. A number that grows by a digit and back doesn't make it breathe.
  /// It stands beside the numbers, or `low`: under them, beside the commands. Where it can be bigger, it goes.
  private func fit(_ size: NSSize) -> (side: CGFloat, low: Bool) {
    if let fitted, fitted.room == room, fitted.size == size, fitted.id == selected { return (fitted.side, fitted.low) }
    let top = room.side(in: size, commands: commands), under = room.low(in: size, commands: commands)
    var (side, low) = under > top ? (under, true) : (top, false)
    if let fitted, fitted.id == selected, fitted.size == size, fitted.side > 0, side - fitted.side < 24, (fitted.low ? under : top) >= fitted.side { (side, low) = (fitted.side, fitted.low) }
    fitted = (selected, room, size, side, low)
    return (side, low)
  }

  override func layout() {
    super.layout()
    let w = max(560, contentSize.width), h = max(250, contentSize.height)
    canvas.setFrameSize(NSSize(width: w, height: h))
    let left = floor(w * 0.35), gap: CGFloat = 14, inset = AgentSessionLook.inset, across = left - inset * 2
    side.frame = NSRect(x: 0, y: 0, width: left, height: h)
    let begins = AgentSessionLook.begins.map { 14 + $0 * (left - 28) / 200 } + [left - 11]
    let fits = AgentSessionLook.across(begins[2] - begins[1])
    if fits != abreast { abreast = fits; piles.forEach { $0.needsDisplay = true } }
    let tall = AgentSessionLook.tall(highest, across: abreast), above = live.isEmpty ? 5 : 14 + tall + 13
    for (i, pile) in piles.enumerated() {
      pile.isHidden = live.isEmpty
      pile.frame = NSRect(x: begins[i] - AgentSessionLook.edge, y: 14, width: begins[i + 1] - begins[i], height: tall)
    }
    // Under the piles and inside the card's round corners. The scroller runs over its right edge.
    list.frame = NSRect(x: 0, y: above, width: left - 1, height: h - 5 - above)
    var y: CGFloat = 0
    func place(_ ids: [UUID]) {
      for id in ids {
        let tall = AgentSessionLook.height(finished.contains(id) ? .over : ranks[id] ?? .working)
        if let row = rows[id] { Self.glide(row, to: NSRect(x: inset, y: y, width: across, height: tall)) }
        y += tall + 1
      }
    }
    place(live)
    if !groups.isEmpty, y > 0 { y += 6 }
    for line in groups {
      line.frame = NSRect(x: inset, y: y, width: across, height: 32)
      y += 34
    }
    if !finished.isEmpty {
      if y > 0 { y += 5 }
      Self.glide(folder, to: NSRect(x: inset, y: y, width: across, height: 27))
      y += 28
      if expanded { place(finished) }
    }
    // Scrolled to its end, the last line stands clear of the fade.
    y += y + 3 > list.frame.height ? 18 : 3
    column.setFrameSize(NSSize(width: left - 1, height: max(list.frame.height, y)))
    // More below: the last line fades out instead of being cut.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    veil.frame = NSRect(origin: .zero, size: list.frame.size)
    veil.locations = [0, NSNumber(value: Double(1 - 20 / max(40, list.frame.height))), 1]
    list.layer?.mask = y > list.frame.height + 1 ? veil : nil
    CATransaction.commit()
    inspector.frame = NSRect(x: left + gap, y: 0, width: w - left - gap, height: h)
    let inner = inspector.frame.width - 32
    header.frame = NSRect(x: 16, y: 12, width: inner, height: 44)
    let (side, low) = works && plan.isHidden ? fit(NSSize(width: inner, height: (offer.isHidden ? h - 52 : h - 126) - 58)) : (0, false)
    let room = side > 0 ? side + AgentSquareRoom.gap : 0, aside = low ? 0 : room, below = low || side > 0 && self.room.reaches(side) ? room : 0
    square.frame = NSRect(x: 16, y: 58 + (low ? commandTop : AgentSquareRoom.top), width: side, height: side)
    square.running = side > 0
    stats.frame = NSRect(x: 16 + aside, y: 58, width: inner - aside, height: low ? commandTop : h - 130)
    commands.frame = NSRect(x: 16 + below, y: stats.frame.minY + commandTop, width: inner - below, height: max(0, h - 52 - stats.frame.minY - commandTop))
    offer.frame = NSRect(x: 16, y: h - 72 - 46, width: inner, height: 34)
    toggle.frame = NSRect(x: 16 + inner - 89, y: 38, width: 89, height: 21)
    plan.frame = NSRect(x: 16, y: 64, width: inner, height: h - 138)
    spinner.frame = NSRect(x: 16 + inner - pillWidth - 25, y: 17, width: 16, height: 16)
    composer?.frame = NSRect(x: 15, y: h - 44, width: inner + 1, height: 31)
  }
}
