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
  private let scroll = NSScrollView(), column = AgentUsageCanvas(), cloud = AgentDustView(), motes = AgentMotesView(), tip = AgentHourTip()
  private var shown: (tab: Int, print: String) = (1, "")
  /// The tab the page was last asked for, also while it's hidden. 1 is Sessions, which isn't drawn here.
  private var asked = 1
  /// How far the silk and the dust reach past the cards, to the edges of what holds the page.
  var bleed = NSEdgeInsets() { didSet { needsLayout = true } }
  /// The page comes into sight: its dust flies.
  private var arrives = true
  override var isHidden: Bool { didSet { if isHidden != oldValue { arrives = true; refresh() } } }
  private var dust: AgentDust?
  /// The day each chart last came with its dust, in the notch or in the Library. It does so once a day, and is simply there after that.
  private static var flown: [Int: Date] = [:]
  /// Only for probes: every chart is new again.
  static func forgetFlown() { flown = [:] }
  /// What the chart before leaves behind, and where that chart was.
  private var blown: (dust: AgentDust, origin: NSPoint)?
  /// Seconds since the pointer moved here or the page changed. The silk comes to rest when nobody seems to look.
  private var quiet = 0.0, woven = 0.0
  private static let patience = 30.0
  private var link: CADisplayLink?, last: CFTimeInterval = 0
  private var asleep = false, contrast = AgentHeat.strong()
  /// The time the cards show, and what says it aloud again when a minute has passed.
  private var now = Date(), aloud: [() -> Void] = []
  /// Only probes replace it.
  var time: () -> Date = { Date() }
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
    addSubview(motes)
    addSubview(cloud)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil))
    addSubview(tip)
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(slept), name: NSWorkspace.screensDidSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(woke), name: NSWorkspace.screensDidWakeNotification, object: nil)
    center.addObserver(self, selector: #selector(refresh), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }
  required init?(coder: NSCoder) { nil }

  func show(_ tab: Int) {
    asked = tab
    guard !isHiddenOrHasHiddenAncestor, let live = hub.live else { return }
    defer { refresh() }
    let now = time(), limits = Self.standing(live.limits), groups = hub.data.sessions.filter { $0.agent != nil && $0.finished == nil }.map(hub.group)
    // A new hour or day changes the charts, and a limit that ran out has no number any more.
    let hours = live.hours, print = "\(live.usage.hashedShape)/\(hours.reduce(into: Hasher()) { $0.combine($1.hour); $0.combine($1.tokens) }.finalize())/\(limits.map { "\($0.provider)\($0.window)\(Self.current($0, now: now) ?? -1)\($0.resets?.timeIntervalSince1970 ?? 0)\($0.at.timeIntervalSince1970)" })/\(groups.map(\.rawValue))/\(Int(now.timeIntervalSince1970 / 3600))\(Calendar.current.startOfDay(for: now))/\(hub.agentChart)/\(bounds.size)"
    guard arrives || shown.tab != tab || shown.print != print else {
      // Another minute only: the cards stay, and with them VoiceOver's place.
      if Int(now.timeIntervalSince1970 / 60) != Int(self.now.timeIntervalSince1970 / 60) {
        self.now = now
        aloud.forEach { $0() }
        column.redrawAll()
      }
      return
    }
    self.now = now
    aloud = []
    let w = bounds.width, h = bounds.height
    guard w > 0 else { return }
    let before = week, enters = arrives || shown.tab != tab, known = AgentWeek(hours, now: now)
    // The chart that goes is carried off while the next one comes.
    blown = nil
    let flies = enters && mayMove && known != nil && Self.flown[tab].map { Calendar.current.isDate($0, inSameDayAs: now) } != true
    if flies { Self.flown[tab] = now }
    if flies, !arrives, let before {
      blown = (dust?.loosened(before.time) ?? before.dust(floor: 0, leaves: true), before.convert(NSPoint.zero, to: cloud))
    }
    if enters { quiet = 0 }
    shown = (tab, print)
    arrives = false
    let held = before != nil && window?.firstResponder === before
    before?.onHover = nil
    cards.forEach { $0.removeFromSuperview() }
    before?.removeFromSuperview()
    (cards, week) = ([], nil)
    let chart = AgentUsageChart(live.usage, now: now)
    switch tab {
    case 0:
      let works = groups.count { AgentSessionLook.pile($0) == .working }, waits = groups.count { $0 == .waiting }
      let asks = groups.count { $0 == .needsYou }, quarter = (w - 3 * 10) / 4
      let counted = chart.first != nil
      let tiles = [("Working", "\(works)"), ("Waiting for you", "\(asks)"),
                   ("Tokens today", counted ? AgentUsageChart.amount(chart.total(last: 1)) : "—"),
                   ("Last 7 days", counted ? AgentUsageChart.amount(chart.total(last: 7)) : "—")]
      for (i, tile) in tiles.enumerated() {
        // One that waits for its own jobs neither works nor needs anyone, but it is there.
        let more = i == 0 && waits > 0
        add(NSRect(x: CGFloat(i) * (quarter + 10), y: 0, width: quarter, height: 62), tile.0, tile.1 + (more ? ", and \(waits) waiting for jobs" : "")) { rect in
          if more { NotchInk.text("+\(waits) waiting", 11, 500, .study(0xADADB4), x: rect.width - 94, mid: 42, width: 80, align: .right, tabular: true) }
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
        aloud.append { [weak self, weak card] in
          guard let self, let card else { return }
          card.setAccessibilityValue((limits.isEmpty ? Self.none.title + ". " + Self.none.hint : limits.map { Self.spoken($0, now: self.now) }.joined(separator: ". ")) + " " + known.spoken)
        }
        aloud.last?()
        card.aside = { [weak self] room, since in Self.limits(limits, in: room, now: self?.now ?? now, since: since) }
        break
      }
      meters(limits, NSRect(x: 0, y: 0, width: w, height: max(h, CGFloat(limits.count) * 52 + 24)), now: now, most: .max)
    }
    needsLayout = true
    layoutSubtreeIfNeeded()
    silk.shape = week?.shape ?? (tab == 0 ? .grid : tab == 2 ? .ridge : .wheel)
    silk.comeBack()
    arrange(before, enters: enters, flies: flies)
    if held, let week { window?.makeFirstResponder(week) }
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

  @discardableResult
  private func add(_ frame: NSRect, _ title: String, _ value: String, _ paint: @escaping (NSRect) -> Void) -> AgentUsageCanvas {
    let card = AgentUsageCanvas()
    card.frame = frame
    card.describe(title, value)
    card.paint = { rect in
      Self.ground(rect)
      paint(rect)
    }
    column.addSubview(card)
    cards.append(card)
    return card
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
      say(frame, "No tokens yet", "Soltro counts from today, \(now.formatted(.dateTime.day().month(.wide))), while an agent is connected.")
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
    let card = add(frame, "Limits", "") { [weak self] rect in
      Self.limits(shown, in: NSRect(x: 16, y: 14, width: rect.width - 32, height: rect.height - 14), now: self?.now ?? now, since: .infinity)
    }
    aloud.append { [weak self, weak card] in
      if let self { card?.setAccessibilityValue(shown.map { Self.spoken($0, now: self.now) }.joined(separator: ". ")) }
    }
    aloud.last?()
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
      AgentMark.draw(limit.provider, in: NSRect(x: box.minX, y: y, width: 18, height: 18))
      NotchInk.text(limit.provider + " · " + limit.window, 12, 550, .white, x: box.minX + 25, mid: y + 9.5, width: box.width - 81)
      let heat = CGFloat(min(100, current ?? 0)) / 100, ink = (current ?? 0) >= 90 ? NotchInk.orange : AgentHeat.ink(heat)
      NotchInk.text(current.map { "\($0)%" } ?? "—", 12, 600, current == nil ? NotchInk.quiet : ink, x: box.maxX - 60, mid: y + 9.5, width: 60, align: .right, tabular: true)
      let bar = NSRect(x: box.minX, y: y + 21, width: box.width, height: 5)
      UsageInk.box(bar, .white.withAlphaComponent(AgentHeat.strong() ? 0.3 : 0.08), 2.5)
      let t = CGFloat(min(1, max(0, (since - Double(i) * 0.12) / 0.7))), fill = 1 - pow(1 - t, 3)
      if heat > 0, fill > 0 { UsageInk.box(NSRect(x: bar.minX, y: bar.minY, width: max(5, bar.width * heat * fill), height: 5), ink, 2.5) }
      NotchInk.text(time(limit, now: now), 10.5, 450, .study(0xA0A0A8), x: box.minX, mid: y + 34.5, width: box.width)
    }
  }

  // MARK: Motion

  /// How the page stands at one moment. Only probes call it with a time of their own.
  func pose(_ time: Double) {
    week?.time = min(time, AgentDust.end)
    if time > AgentDust.gone { blown = nil }
    if week == nil || time > AgentDust.settled { dust = nil }
    guard dust != nil || blown != nil else { cloud.clear(); return }
    let origin = week?.convert(NSPoint.zero, to: cloud) ?? .zero
    let from = blown?.origin ?? .zero
    cloud.show { pixels, w, h, row, scale in
      blown?.dust.draw(time, into: pixels, w, h, row: row, scale: scale, origin: from)
      dust?.draw(time, into: pixels, w, h, row: row, scale: scale, origin: origin)
    }
  }

  /// Only for probes: whether anything moves by itself, and a stop that keeps the dust for `pose`.
  var moves: Bool { link != nil }
  func freeze() { link?.invalidate(); link = nil }

  /// The new card comes in with its dust, is there at once, or takes over from the one before: its place in time and the hour under the pointer.
  private func arrange(_ before: AgentWeekCard?, enters: Bool, flies: Bool) {
    guard let week else { (dust, blown) = (nil, nil); cloud.clear(); return }
    if !enters, let before {
      if dust != nil { dust = newDust(week) }
      pose(before.time)
      week.dim = before.dim
      week.hover(before.hovered)
    } else {
      dust = flies ? newDust(week) : nil
      pose(flies ? 0 : AgentDust.end)
    }
  }
  private func newDust(_ week: AgentWeekCard) -> AgentDust { week.dust(floor: week.convert(NSPoint(x: 0, y: cloud.bounds.height), from: cloud).y) }

  private var mayMove: Bool { window.map(AgentMotionView.isSeen) == true && !isHiddenOrHasHiddenAncestor && !AgentMotionView.reduceMotion() && !asleep }
  override func mouseMoved(with event: NSEvent) { wake() }
  override func mouseEntered(with event: NSEvent) { wake() }
  private func wake() { quiet = 0; refresh() }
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
  override func viewDidHide() { super.viewDidHide(); refresh(); letGo() }
  override func viewDidUnhide() { super.viewDidUnhide(); if asked == 1 { refresh() } else { show(asked) } }

  /// Unseen, nothing moves and nothing wakes Orbit: the page is a still picture of its end.
  @objc private func refresh() {
    if contrast != AgentHeat.strong() { contrast.toggle(); column.redrawAll() }
    let moves = mayMove && shown.tab != 1
    silk.run(moves && quiet < Self.patience)
    motes.run(silk.isMoving)
    if moves { run() } else { rest() }
  }
  private func rest() {
    link?.invalidate()
    link = nil
    silk.run(false)
    motes.run(false)
    if dust != nil || blown != nil || (week?.time ?? AgentDust.end) < AgentDust.end { (dust, blown) = (nil, nil); pose(AgentDust.end) }
    settle(1)
  }

  /// The page closed, or another tab came: its pictures take megabytes and are quickly made again.
  private func letGo() {
    cards.forEach { $0.removeFromSuperview() }
    week?.removeFromSuperview()
    (cards, week, aloud, dust, blown) = ([], nil, [], nil, nil)
    cloud.clear()
    silk.letGo()
    arrives = true
  }

  private var unsettled: Bool {
    guard let week else { return tip.alphaValue > 0 }
    let to: CGFloat = week.hovered == nil ? 0 : 1
    return week.time < AgentDust.end || week.dim != to || tip.alphaValue != to || (to == 1 && tip.frame.origin != goal)
  }
  private func run() {
    guard unsettled || silk.isMoving else { return }
    if link == nil {
      let new = displayLink(target: self, selector: #selector(step))
      last = 0
      new.add(to: .main, forMode: .common)
      link = new
    }
    pace()
  }
  /// The dust and the tip get every frame; the silk alone is slow enough for thirty.
  private func pace() {
    let rate: Float = unsettled ? 60 : 30
    if link?.preferredFrameRateRange.preferred != rate { link?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: rate, preferred: rate) }
  }
  @objc private func step(_ link: CADisplayLink) {
    // A slow frame holds everything up instead of making it jump.
    let dt = last == 0 ? 1.0 / 60 : min(0.04, link.targetTimestamp - last)
    last = link.targetTimestamp
    if unsettled {
      if let week, week.time < AgentDust.end { pose(week.time + dt) }
      settle(1 - exp(-dt * 15))
    }
    quiet += dt
    woven += dt
    if silk.isMoving, woven > 0.03 {
      silk.flow(woven * min(1, max(0, (Self.patience - quiet) / 3)))
      woven = 0
    }
    if silk.isMoving, quiet >= Self.patience { silk.run(false); motes.run(false) }
    if unsettled || silk.isMoving { pace() } else { link.invalidate(); self.link = nil }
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
    quiet = 0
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
    motes.frame = all
    silk.frame = NSRect(x: all.minX, y: all.minY + all.height * 0.2, width: all.width, height: all.height * 0.8)
    column.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, (cards.map(\.frame.maxY) + [week?.frame.maxY ?? 0]).max() ?? 0))
    // Also a chart that was chosen before there was any room for it.
    if asked != 1 { show(asked) }
  }
}

private extension [AgentUsageDay] {
  var hashedShape: Int { reduce(into: Hasher()) { $0.combine($1.day); $0.combine($1.provider); $0.combine($1.tokens) }.finalize() }
}
