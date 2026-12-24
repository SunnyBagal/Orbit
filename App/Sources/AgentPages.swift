import AppKit

/// Overview, Usage and Limits. Every number comes from what an agent reported while it was connected:
/// what nobody counted is said in words, never drawn as an empty chart or a zero.
@MainActor
final class AgentPages: NSView {
  private let hub: OrbitWorkspace
  private(set) var cards: [AgentUsageCanvas] = []
  /// The usual week, once an hour was counted.
  private(set) var week: AgentWeekCard?
  let silk = AgentSilkView()
  private let scroll = NSScrollView(), column = AgentUsageCanvas(), cloud = AgentDustView(), tip = AgentHourTip()
  private var shown: (tab: Int, print: String) = (1, "")
  /// How far the silk and the dust reach past the cards, to the edges of what holds the page.
  var bleed = NSEdgeInsets() { didSet { needsLayout = true } }
  /// The page comes into sight: its dust flies.
  private var arrives = true
  override var isHidden: Bool { didSet { if isHidden != oldValue { arrives = true; refresh() } } }
  private var dust: AgentDust?
  private var link: CADisplayLink?, last: CFTimeInterval = 0
  private var asleep = false
  override var isFlipped: Bool { true }

  init(hub: OrbitWorkspace) {
    self.hub = hub
    super.init(frame: .zero)
    wantsLayer = true
    addSubview(silk)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.documentView = column
    addSubview(scroll)
    addSubview(cloud)
    addSubview(tip)
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(slept), name: NSWorkspace.screensDidSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(woke), name: NSWorkspace.screensDidWakeNotification, object: nil)
    center.addObserver(self, selector: #selector(refresh), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }
  required init?(coder: NSCoder) { nil }

  func show(_ tab: Int) {
    guard !isHidden, let live = hub.live else { return }
    defer { refresh() }
    let now = Date(), limits = Self.standing(live.limits), sessions = hub.data.sessions.filter { $0.agent != nil && $0.finished == nil }
    // By the minute, for the time left.
    let hours = live.hours, print = "\(live.usage.hashedShape)/\(hours.reduce(into: Hasher()) { $0.combine($1.hour); $0.combine($1.tokens) }.finalize())/\(limits.map { "\($0.provider)\($0.window)\($0.used)\($0.resets?.timeIntervalSince1970 ?? 0)" })/\(sessions.map { "\($0.agent ?? "")\($0.state)\(hub.word($0) ?? "")" })/\(Int(now.timeIntervalSince1970 / 60))/\(hub.agentChart)/\(bounds.size)"
    guard arrives || shown.tab != tab || shown.print != print else { return }
    let w = bounds.width, h = bounds.height
    guard w > 0 else { return }
    let before = week, enters = arrives || shown.tab != tab, known = AgentWeek(hours, now: now)
    // The dust of the chart that goes makes the one that comes.
    let left = enters && !arrives ? before.map { old in
      dust?.places(old.time, moved: old.convert(NSPoint.zero, to: self)) ?? old.dust(from: [], room: .zero).places(0, home: true, moved: old.convert(NSPoint.zero, to: self))
    } : nil
    shown = (tab, print)
    arrives = false
    cards.forEach { $0.removeFromSuperview() }
    before?.removeFromSuperview()
    (cards, week) = ([], nil)
    let chart = AgentUsageChart(live.usage, now: now)
    switch tab {
    case 0:
      let words = sessions.map { hub.word($0) ?? $0.dashboardStatus(hub.agents.details[$0.id]) }
      let asks = sessions.count { $0.state == .attention }, quarter = (w - 3 * 10) / 4
      let counted = chart.first != nil
      let tiles = [("Working", "\(words.count { $0 == "Working" || $0 == "Running" })"), ("Waiting for you", "\(asks)"),
                   ("Tokens today", counted ? AgentUsageChart.amount(chart.total(last: 1)) : "—"),
                   ("Last 7 days", counted ? AgentUsageChart.amount(chart.total(last: 7)) : "—")]
      for (i, tile) in tiles.enumerated() {
        add(NSRect(x: CGFloat(i) * (quarter + 10), y: 0, width: quarter, height: 62), tile.0, tile.1) { rect in
          NotchInk.text(tile.0, 11, 500, .study(0xADADB4), x: 14, mid: 19, width: rect.width - 24)
          NotchInk.text(tile.1, 20, 650, i == 1 && asks > 0 ? NotchInk.orange : .white, x: 14, mid: 41, width: rect.width - 24, tabular: true)
        }
      }
      let left = floor(w * 0.6), main = NSRect(x: 0, y: 72, width: left, height: h - 72)
      if let known { add(known, .grid, main) } else { usage(chart, main, now: now, legend: false) }
      meters(limits, NSRect(x: left + 10, y: 72, width: w - left - 10, height: h - 72), now: now, most: 4)
    case 2:
      guard let known else { usage(chart, NSRect(x: 0, y: 0, width: w, height: h), now: now, legend: true); break }
      // The thirty days follow below. Their top edge shows that there is more.
      add(known, .ridge, NSRect(x: 0, y: 0, width: w, height: h - 26))
      if chart.first != nil { usage(chart, NSRect(x: 0, y: h - 16, width: w, height: min(h, 260)), now: now, legend: true) }
    default:
      if let known {
        let card = add(known, .wheel, NSRect(x: 0, y: 0, width: w, height: max(h, CGFloat(limits.count) * Self.room + 130)))
        card.setAccessibilityLabel("Limits")
        card.setAccessibilityValue((limits.isEmpty ? Self.none.title + ". " + Self.none.hint : limits.map { Self.spoken($0, now: now) }.joined(separator: ". ")) + " " + known.spoken)
        card.aside = { room, since in Self.limits(limits, in: room, now: now, since: since) }
        break
      }
      meters(limits, NSRect(x: 0, y: 0, width: w, height: max(h, CGFloat(limits.count) * 52 + 24)), now: now, most: .max)
    }
    needsLayout = true
    layoutSubtreeIfNeeded()
    silk.shape = week?.shape ?? (tab == 0 ? .grid : tab == 2 ? .ridge : .wheel)
    arrange(before, left, enters: enters)
  }

  /// The newest word on each limit.
  static func standing(_ limits: [AgentLimit]) -> [AgentLimit] {
    var kept: [AgentLimit] = []
    for limit in limits {
      if let i = kept.firstIndex(where: { $0.provider == limit.provider && $0.window == limit.window }) {
        if limit.at > kept[i].at { kept[i] = limit }
      } else { kept.append(limit) }
    }
    return kept
  }

  @discardableResult
  private func add(_ known: AgentWeek, _ shape: AgentWeekShape, _ frame: NSRect) -> AgentWeekCard {
    let card = AgentWeekCard(known, shape, title: "When your agents work", spoken: known.spoken)
    card.frame = frame
    card.onHover = { [weak self] _ in self?.pointed() }
    column.addSubview(card)
    week = card
    return card
  }

  /// The card everything lies on: nearly black, so that the silk only just comes through.
  static func ground(_ rect: NSRect) {
    UsageInk.box(rect, AgentHeat.rim, 18)
    UsageInk.box(rect.insetBy(dx: 0.75, dy: 0.75), AgentHeat.ground, 17.25)
  }

  private func add(_ frame: NSRect, _ title: String, _ value: String, _ paint: @escaping (NSRect) -> Void) {
    let card = AgentUsageCanvas()
    card.frame = frame
    card.describe(title, value)
    card.paint = { rect in
      Self.ground(rect)
      paint(rect)
    }
    column.addSubview(card)
    cards.append(card)
  }

  private func say(_ frame: NSRect, _ title: String, _ hint: String) {
    add(frame, title, hint) { rect in
      NotchInk.text(title, 14, 600, .white, x: 12, mid: rect.midY - 11, width: rect.width - 24, align: .center)
      let line = NSMutableParagraphStyle()
      line.alignment = .center
      (hint as NSString).draw(in: NSRect(x: 18, y: rect.midY + 1, width: rect.width - 36, height: 48), withAttributes: [
        .font: NSFont.study(11.5, 450), .foregroundColor: NotchInk.quiet, .paragraphStyle: line])
    }
  }

  private func usage(_ chart: AgentUsageChart, _ frame: NSRect, now: Date, legend: Bool) {
    guard let first = chart.first else {
      say(frame, "No tokens yet", "Orbit counts from today, \(now.formatted(.dateTime.day().month(.wide))), while an agent is connected.")
      return
    }
    let sum = AgentUsageChart.amount(chart.total()), style = hub.agentChart
    let since = first > 0 ? "Since " + chart.date(first).formatted(.dateTime.day().month(.wide)) : "Last 30 days"
    add(frame, "Usage, \(since)", chart.spoken) { rect in
      let used = NotchInk.text("Usage", 13.75, 600, .white, x: 16, mid: 23, width: 80)
      NotchInk.text(since, 11, 500, .study(0xADADB4), x: 16 + used + 7, mid: 23.5, width: 160)
      NotchInk.text(sum, 13.75, 650, .white, x: rect.width - 116, mid: 23, width: 100, align: .right)
      let bottom: CGFloat = legend ? 54 : 34
      let plot = NSRect(x: 16, y: 46, width: rect.width - 32, height: rect.height - 46 - bottom)
      chart.draw(style, in: plot)
      NotchInk.text(chart.date(0).formatted(.dateTime.day().month(.abbreviated)), 10.5, 500, .study(0x8E8E96), x: 16, mid: plot.maxY + 12, width: 80)
      NotchInk.text("Today", 10.5, 500, .study(0x8E8E96), x: rect.width - 96, mid: plot.maxY + 12, width: 80, align: .right)
      guard legend else { return }
      var x: CGFloat = 16
      for line in chart.lines.prefix(5) {
        UsageInk.box(NSRect(x: x, y: rect.height - 23.5, width: 6, height: 6), AgentUsageChart.tint(line.provider), 1.5)
        x += NotchInk.text(line.provider, 11.25, 500, .study(0xADADB4), x: x + 11, mid: rect.height - 20.5, width: 110) + 16
        x += NotchInk.text(AgentUsageChart.amount(line.values.reduce(0, +)), 11.25, 600, .white, x: x, mid: rect.height - 20.5, width: 70) + 16
      }
    }
  }

  private func meters(_ limits: [AgentLimit], _ frame: NSRect, now: Date, most: Int) {
    guard !limits.isEmpty else {
      say(NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(frame.height, max(bounds.height - frame.minY, 0))), Self.none.title, Self.none.hint)
      return
    }
    let shown = Array(limits.prefix(most))
    add(frame, "Limits", shown.map { Self.spoken($0, now: now) }.joined(separator: ". ")) { rect in
      Self.limits(shown, in: NSRect(x: 16, y: 14, width: rect.width - 32, height: rect.height - 14), now: now, since: .infinity)
    }
  }

  private static let none = (title: "No limits yet", hint: "A limit shows here once a connected agent reports it.")
  private static let room: CGFloat = 48

  /// One row for each limit. The bars fill one after another in the first seconds.
  private static func limits(_ limits: [AgentLimit], in box: NSRect, now: Date, since: Double) {
    guard !limits.isEmpty else {
      NotchInk.text(none.title, 13, 600, .white, x: box.minX, mid: box.minY + 14, width: box.width)
      (none.hint as NSString).draw(in: NSRect(x: box.minX, y: box.minY + 28, width: box.width, height: 36), withAttributes: [
        .font: NSFont.study(11.5, 450), .foregroundColor: NotchInk.quiet])
      return
    }
    for (i, limit) in limits.enumerated() {
      let y = box.minY + CGFloat(i) * room, current = current(limit, now: now)
      guard y + 38 < box.maxY else { break }
      AgentMark.draw(limit.provider, in: NSRect(x: box.minX, y: y + 2, width: 15, height: 15))
      NotchInk.text(limit.provider + " · " + limit.window, 12, 550, .white, x: box.minX + 22, mid: y + 9.5, width: box.width - 78)
      let heat = CGFloat(min(100, current ?? 0)) / 100
      NotchInk.text(current.map { "\($0)%" } ?? "—", 12, 600, current == nil ? NotchInk.quiet : AgentHeat.ink(heat), x: box.maxX - 60, mid: y + 9.5, width: 60, align: .right, tabular: true)
      let bar = NSRect(x: box.minX, y: y + 21, width: box.width, height: 5)
      UsageInk.box(bar, .white.withAlphaComponent(0.08), 2.5)
      let t = CGFloat(min(1, max(0, (since - Double(i) * 0.12) / 0.7))), fill = 1 - pow(1 - t, 3)
      if heat > 0, fill > 0 { UsageInk.box(NSRect(x: bar.minX, y: bar.minY, width: max(5, bar.width * heat * fill), height: 5), AgentHeat.ink(heat), 2.5) }
      NotchInk.text(time(limit, now: now), 10.5, 450, .study(0xA0A0A8), x: box.minX, mid: y + 34.5, width: box.width)
    }
  }

  // MARK: Motion

  /// How the page stands at one moment. Only probes call it with a time of their own.
  func pose(_ time: Double) {
    guard let week else { cloud.clear(); return }
    week.time = min(time, AgentDust.end)
    if let dust, time < AgentDust.settled + 0.1 { cloud.show(dust, time, origin: week.convert(NSPoint.zero, to: cloud)) } else { dust = nil; cloud.clear() }
  }

  /// Only for probes: whether anything moves by itself, and a stop that keeps the dust for `pose`.
  var moves: Bool { link != nil }
  func freeze() { link?.invalidate(); link = nil }

  /// The new card takes over from the one before: its dust, or its place in time and the hour under the pointer.
  private func arrange(_ before: AgentWeekCard?, _ left: [SIMD2<Float>]?, enters: Bool) {
    guard let week else { dust = nil; cloud.clear(); point(nil); return }
    if enters {
      point(nil)
      guard mayMove else { dust = nil; pose(AgentDust.end); return }
      let at = week.convert(NSPoint.zero, to: self), by = SIMD2(Float(at.x), Float(at.y))
      dust = week.dust(from: left?.map { $0 - by } ?? [], room: week.convert(cloud.frame, from: self))
      pose(0)
    } else if let before {
      if dust != nil { dust = week.dust(from: [], room: week.convert(cloud.frame, from: self)) }
      pose(before.time)
      week.dim = before.dim
      week.hover(before.hovered)
    }
  }

  private var mayMove: Bool { window.map(AgentMotionView.isSeen) == true && !isHiddenOrHasHiddenAncestor && !AgentMotionView.reduceMotion() && !asleep }
  @objc private func slept() { asleep = true; refresh() }
  @objc private func woke() { asleep = false; refresh() }
  override func viewWillMove(toWindow next: NSWindow?) {
    super.viewWillMove(toWindow: next)
    let name = NSWindow.didChangeOcclusionStateNotification
    if let window { NotificationCenter.default.removeObserver(self, name: name, object: window) }
    if let next { NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: next) }
    if next == nil { rest() }
  }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
  override func viewDidHide() { super.viewDidHide(); refresh() }
  override func viewDidUnhide() { super.viewDidUnhide(); refresh() }

  /// Unseen, nothing moves and nothing wakes Orbit: the page is a still picture of its end.
  @objc private func refresh() {
    let moves = mayMove && shown.tab != 1
    silk.run(moves)
    if moves { run() } else { rest() }
  }
  private func rest() {
    link?.invalidate()
    link = nil
    silk.run(false)
    if dust != nil || (week?.time ?? AgentDust.end) < AgentDust.end { dust = nil; pose(AgentDust.end) }
    settle(1)
  }

  private var unsettled: Bool {
    guard let week else { return tip.alphaValue > 0 }
    let to: CGFloat = week.hovered == nil ? 0 : 1
    return week.time < AgentDust.end || week.dim != to || tip.alphaValue != to || (to == 1 && tip.frame.origin != goal)
  }
  private func run() {
    guard link == nil, unsettled else { return }
    let link = displayLink(target: self, selector: #selector(step))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    last = 0
    link.add(to: .main, forMode: .common)
    self.link = link
  }
  @objc private func step(_ link: CADisplayLink) {
    // A slow frame holds the dust up instead of making it jump.
    let dt = last == 0 ? 1.0 / 60 : min(0.04, link.timestamp - last)
    last = link.timestamp
    if let week, week.time < AgentDust.end { pose(week.time + dt) }
    settle(1 - exp(-dt * 17))
    if !unsettled { link.invalidate(); self.link = nil }
  }

  // MARK: The hour under the pointer

  private var goal = NSPoint.zero
  private func pointed() {
    guard let week else { return }
    point(week.hovered)
    if mayMove { run() } else { settle(1) }
  }
  private func point(_ slot: AgentWeek.Slot?) {
    guard let week, let slot else { return }
    let p = week.convert(week.center(slot), to: self), size = AgentHourTip.size, room = cloud.frame.insetBy(dx: 6, dy: 6)
    var x = p.x + 15
    if x + size.width > room.maxX { x = p.x - 15 - size.width }
    goal = NSPoint(x: max(room.minX, x).rounded(), y: min(max(room.minY, p.y - 18), room.maxY - size.height).rounded())
    tip.setFrameSize(size)
    if tip.alphaValue == 0 { tip.setFrameOrigin(NSPoint(x: goal.x, y: goal.y + 6)) }
    tip.show(week.week, slot)
  }
  /// Brings the tip and the light a part of the way to where they belong.
  private func settle(_ part: CGFloat) {
    let to: CGFloat = week?.hovered == nil ? 0 : 1
    func near(_ a: CGFloat, _ b: CGFloat, _ close: CGFloat) -> CGFloat { abs(b - a) < close ? b : a + (b - a) * part }
    week?.dim = near(week?.dim ?? 0, to, 0.02)
    tip.alphaValue = near(tip.alphaValue, to, 0.02)
    if to == 1 { tip.setFrameOrigin(NSPoint(x: near(tip.frame.minX, goal.x, 0.5), y: near(tip.frame.minY, goal.y, 0.5))) }
  }

  /// Nil once its window began again: the old percentage says nothing about the new one.
  static func current(_ limit: AgentLimit, now: Date) -> Int? {
    if let resets = limit.resets, resets <= now { return nil }
    return max(0, limit.used)
  }
  static func time(_ limit: AgentLimit, now: Date) -> String {
    let said = "reported " + limit.at.formatted(date: Calendar.current.isDate(limit.at, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
    guard let resets = limit.resets else { return "Used, " + said }
    if resets <= now { return "Reset since, no new report yet" }
    let left = resets.timeIntervalSince(now)
    return "Used, resets in " + (left < 60 ? "a minute" : WatchSession.span(ceil(left / 60) * 60).replacingOccurrences(of: " 0s", with: "")) + ", " + said
  }
  private static func spoken(_ limit: AgentLimit, now: Date) -> String {
    "\(limit.provider), \(limit.window), " + (current(limit, now: now).map { "\($0) percent. " } ?? "") + time(limit, now: now)
  }

  override func layout() {
    super.layout()
    scroll.frame = bounds
    let all = NSRect(x: -bleed.left, y: -bleed.top, width: bounds.width + bleed.left + bleed.right, height: bounds.height + bleed.top + bleed.bottom)
    cloud.frame = all
    silk.frame = NSRect(x: all.minX, y: all.minY + all.height * 0.2, width: all.width, height: all.height * 0.8)
    column.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, (cards.map(\.frame.maxY) + [week?.frame.maxY ?? 0]).max() ?? 0))
    if shown.tab != 1 { show(shown.tab) }
  }
}

private extension [AgentUsageDay] {
  var hashedShape: Int { reduce(into: Hasher()) { $0.combine($1.day); $0.combine($1.provider); $0.combine($1.tokens) }.finalize() }
}
