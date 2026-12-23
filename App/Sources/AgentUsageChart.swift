import AppKit

/// Thirty days of tokens, one column for each day, ending today. Built only from what the source counted.
struct AgentUsageChart: Equatable {
  struct Line: Equatable { let provider: String; var values: [Int] }
  static let days = 30
  private(set) var lines: [Line] = []
  /// The column of the first day Orbit counted. Nothing is known about the days before it.
  private(set) var first: Int?
  private(set) var start = Date()

  init(_ usage: [AgentUsageDay], now: Date, calendar: Calendar = .current) {
    let today = calendar.startOfDay(for: now)
    start = calendar.date(byAdding: .day, value: 1 - Self.days, to: today) ?? today
    for day in usage where day.tokens >= 0 {
      // Counted in another time zone, a day may start on this one's evening before: its noon is still inside it.
      var place = calendar.dateComponents([.day], from: start, to: calendar.startOfDay(for: day.day.addingTimeInterval(43_200))).day ?? -1
      // Further east tomorrow may have begun already: what was counted there belongs to today.
      if place == Self.days, day.day <= now { place -= 1 }
      guard (0..<Self.days).contains(place) else { continue }
      first = min(first ?? place, place)
      let i = lines.firstIndex { $0.provider == day.provider } ?? lines.count
      if i == lines.count { lines.append(Line(provider: day.provider, values: Array(repeating: 0, count: Self.days))) }
      lines[i].values[place] += day.tokens
    }
    lines.sort { $0.values.reduce(0, +) > $1.values.reduce(0, +) }
  }

  var totals: [Int] { (0..<Self.days).map { i in lines.reduce(0) { $0 + $1.values[i] } } }
  func total(last days: Int = AgentUsageChart.days) -> Int { totals.suffix(days).reduce(0, +) }
  func date(_ column: Int) -> Date { Calendar.current.date(byAdding: .day, value: column, to: start) ?? start }

  /// "152K", "17.3M": the pages' words are English, so the short forms are too, whatever the Mac's region.
  static func amount(_ n: Int) -> String {
    n.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(Locale(identifier: "en_US")))
  }

  var spoken: String {
    guard let first else { return "No tokens counted" }
    let sums = totals, top = sums.indices.max { sums[$0] < sums[$1] } ?? first
    return (["\(Self.amount(total())) tokens"] + lines.map { "\($0.provider) \(Self.amount($0.values.reduce(0, +)))" }
      + ["most on \(date(top).formatted(.dateTime.day().month(.wide))), \(Self.amount(sums[top]))"]).joined(separator: ", ")
  }

  @MainActor static func tint(_ provider: String) -> NSColor {
    let name = provider.lowercased()
    return name.contains("claude") ? .study(0xE0B288) : name.contains("codex") ? .study(0xA9BBF7) : name.contains("gemini") ? .study(0x6FCBE0)
      : name.contains("copilot") ? .study(0xC29BF0) : name.contains("cursor") ? .study(0xD0D0D6) : .study(0x8FD6A4)
  }

  // MARK: Drawing

  /// `small` is a tile's picture: no lines behind it and thinner ink.
  @MainActor func draw(_ style: AgentChartStyle, in rect: NSRect, small: Bool = false) {
    guard let first else { return }
    let peak = CGFloat(max(1, lines.flatMap(\.values).max() ?? 0))
    let step = rect.width / CGFloat(Self.days), top = rect.height * (small ? 1 : 0.98)
    let base = rect.maxY
    if !small {
      for part in [0.29, 0.57, 0.86] { UsageInk.box(NSRect(x: rect.minX, y: base - rect.height * part, width: rect.width, height: 1), .white.withAlphaComponent(0.17)) }
      let mean = CGFloat(total()) / CGFloat(Self.days - first), y = base - min(1, mean / peak) * top
      let line = NSBezierPath()
      line.move(to: NSPoint(x: rect.minX, y: y))
      line.line(to: NSPoint(x: rect.maxX, y: y))
      line.setLineDash([2.5, 1.5], count: 2, phase: 0)
      NSColor.white.withAlphaComponent(0.5).setStroke()
      line.stroke()
    }
    UsageInk.box(NSRect(x: rect.minX, y: base - (small ? 0.5 : 1), width: rect.width, height: small ? 0.5 : 1), .white.withAlphaComponent(0.3))
    if style == .bars {
      for i in first..<Self.days {
        let live = lines.filter { $0.values[i] > 0 }
        guard !live.isEmpty else { continue }
        let slot = step * 0.66 / CGFloat(live.count)
        for (j, line) in live.enumerated() {
          let h = max(small ? 1 : 2, CGFloat(line.values[i]) / peak * top), w = live.count > 1 ? slot * 0.92 : slot
          let x = rect.minX + CGFloat(i) * step + step * 0.17 + CGFloat(j) * slot, r = min(2.5, w / 2, h)
          let bar = NSBezierPath()
          bar.move(to: NSPoint(x: x, y: base))
          bar.line(to: NSPoint(x: x, y: base - h + r))
          bar.appendArc(withCenter: NSPoint(x: x + r, y: base - h + r), radius: r, startAngle: 180, endAngle: 270)
          bar.line(to: NSPoint(x: x + w - r, y: base - h))
          bar.appendArc(withCenter: NSPoint(x: x + w - r, y: base - h + r), radius: r, startAngle: 270, endAngle: 0)
          bar.line(to: NSPoint(x: x + w, y: base))
          bar.close()
          Self.tint(line.provider).setFill()
          bar.fill()
        }
      }
      return
    }
    for line in lines {
      let points = (first..<Self.days).map { i in
        NSPoint(x: rect.minX + (CGFloat(i) + 0.5) * step, y: base - CGFloat(line.values[i]) / peak * top)
      }
      let color = Self.tint(line.provider), curve = NSBezierPath()
      guard let head = points.first, let tail = points.last else { continue }
      if points.count == 1 {
        UsageInk.box(NSRect(x: head.x - 2, y: head.y - 2, width: 4, height: 4), color, 2)
        continue
      }
      curve.move(to: head)
      // Level at every peak and dip, so the line never passes above or below what was counted.
      let slopes = zip(points, points.dropFirst()).map { ($1.y - $0.y) / step }
      let lean = points.indices.map { i -> CGFloat in
        guard i > 0, i < slopes.count, slopes[i - 1] * slopes[i] > 0 else { return 0 }
        return 2 * slopes[i - 1] * slopes[i] / (slopes[i - 1] + slopes[i])
      }
      for i in slopes.indices {
        let a = points[i], b = points[i + 1], third = step / 3
        curve.curve(to: b, controlPoint1: NSPoint(x: a.x + third, y: a.y + lean[i] * third),
                    controlPoint2: NSPoint(x: b.x - third, y: b.y - lean[i + 1] * third))
      }
      if style == .area, let fill = curve.copy() as? NSBezierPath {
        fill.line(to: NSPoint(x: tail.x, y: base))
        fill.line(to: NSPoint(x: head.x, y: base))
        fill.close()
        NSGradient(starting: color.withAlphaComponent(0.5), ending: color.withAlphaComponent(0.04))?.draw(in: fill, angle: 90)
      }
      curve.lineWidth = small ? 1.3 : 2
      curve.lineJoinStyle = .round
      curve.lineCapStyle = .round
      color.setStroke()
      curve.stroke()
    }
  }
}
