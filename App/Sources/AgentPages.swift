import AppKit

/// Overview, Usage and Limits. Every number comes from what an agent reported while it was connected:
/// what nobody counted is said in words, never drawn as an empty chart or a zero.
@MainActor
final class AgentPages: NSView {
  private let hub: OrbitWorkspace
  private(set) var cards: [AgentUsageCanvas] = []
  private let scroll = NSScrollView(), column = AgentUsageCanvas()
  private var shown: (tab: Int, print: String) = (1, "")
  override var isFlipped: Bool { true }

  init(hub: OrbitWorkspace) {
    self.hub = hub
    super.init(frame: .zero)
    wantsLayer = true
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.scrollerStyle = .overlay
    scroll.documentView = column
    addSubview(scroll)
  }
  required init?(coder: NSCoder) { nil }

  func show(_ tab: Int) {
    guard !isHidden, let live = hub.live else { return }
    let now = Date(), limits = Self.standing(live.limits), sessions = hub.data.sessions.filter { $0.agent != nil && $0.finished == nil }
    // By the minute, for the time left.
    let print = "\(live.usage.hashedShape)/\(limits.map { "\($0.provider)\($0.window)\($0.used)\($0.resets?.timeIntervalSince1970 ?? 0)" })/\(sessions.map { "\($0.agent ?? "")\($0.state)\(hub.word($0) ?? "")" })/\(Int(now.timeIntervalSince1970 / 60))/\(hub.agentChart)/\(bounds.size)"
    guard shown.tab != tab || shown.print != print else { return }
    shown = (tab, print)
    cards.forEach { $0.removeFromSuperview() }
    cards = []
    let chart = AgentUsageChart(live.usage, now: now), w = bounds.width, h = bounds.height
    guard w > 0 else { return }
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
      let left = floor(w * 0.6)
      usage(chart, NSRect(x: 0, y: 72, width: left, height: h - 72), now: now, legend: false)
      meters(limits, NSRect(x: left + 10, y: 72, width: w - left - 10, height: h - 72), now: now, most: 4)
    case 2: usage(chart, NSRect(x: 0, y: 0, width: w, height: h), now: now, legend: true)
    default: meters(limits, NSRect(x: 0, y: 0, width: w, height: max(h, CGFloat(limits.count) * 52 + 24)), now: now, most: .max)
    }
    needsLayout = true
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

  private func add(_ frame: NSRect, _ title: String, _ value: String, _ paint: @escaping (NSRect) -> Void) {
    let card = AgentUsageCanvas()
    card.frame = frame
    card.describe(title, value)
    card.paint = { rect in
      UsageInk.box(rect, UsageInk.card, 18)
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
      say(NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: min(frame.height, max(bounds.height - frame.minY, 0))),
          "No limits yet", "A limit shows here once a connected agent reports it.")
      return
    }
    let shown = Array(limits.prefix(most)), room: CGFloat = 52
    add(frame, "Limits", shown.map { Self.spoken($0, now: now) }.joined(separator: ". ")) { rect in
      for (i, limit) in shown.enumerated() {
        let y = 14 + CGFloat(i) * room * (most < 9 ? 0.92 : 1), current = Self.current(limit, now: now)
        guard y + 40 < rect.height else { break }
        AgentMark.draw(limit.provider, in: NSRect(x: 16, y: y + 2, width: 15, height: 15))
        NotchInk.text(limit.provider + " · " + limit.window, 12, 550, .white, x: 38, mid: y + 9.5, width: rect.width - 110)
        NotchInk.text(current.map { "\($0)%" } ?? "—", 12, 600, .white, x: rect.width - 76, mid: y + 9.5, width: 60, align: .right, tabular: true)
        let bar = NSRect(x: 16, y: y + 22, width: rect.width - 32, height: 5.5)
        UsageInk.box(bar, .white.withAlphaComponent(0.2), 2.75)
        if let current, current > 0 {
          UsageInk.box(NSRect(x: bar.minX, y: bar.minY, width: max(5.5, bar.width * CGFloat(min(100, current)) / 100), height: 5.5),
                       current >= 90 ? NotchInk.orange : .study(0xEDEDEF), 2.75)
        }
        NotchInk.text(Self.time(limit, now: now), 10.5, 450, .study(0xA0A0A8), x: 16, mid: y + 36, width: rect.width - 32)
      }
    }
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
    column.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, cards.map(\.frame.maxY).max() ?? 0))
    if shown.tab != 1 { show(shown.tab) }
  }
}

private extension [AgentUsageDay] {
  var hashedShape: Int { reduce(into: Hasher()) { $0.combine($1.day); $0.combine($1.provider); $0.combine($1.tokens) }.finalize() }
}
