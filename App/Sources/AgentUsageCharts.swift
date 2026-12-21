import AppKit

private func amount(_ n: Int, cost: Bool = false) -> String {
  let value = Double(n) / (cost ? 1_000_000 : 1)
  if cost && n > 0 && n < 10_000 { return "<$0.01" }
  if value >= 1000 {
    return (cost ? "$" : "") + value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))
  }
  return cost ? String(format: "$%.2f", value) : String(n)
}

private func share(_ n: Int, of total: Int) -> String {
  guard total > 0 else { return "Unavailable" }
  let percent = (100 * Double(n) / Double(total)).rounded()
  return n > 0 && percent < 1 ? "<1%" : "\(Int(percent))%"
}

private extension AgentChart {
  func spoken(cost: Bool = false) -> String {
    let counts = bars
    return starts.indices.compactMap { i in
      guard counts[i] > 0 else { return nil }
      let date = starts[i].formatted(date: .abbreviated, time: starts.count == 24 ? .shortened : .omitted)
      return "\(date) \(amount(counts[i], cost: cost))"
    }.joined(separator: ", ")
  }

  @MainActor
  func plot(_ rect: NSRect, palette p: StudyPalette, paired: Bool = false, grid: Bool = false) {
    let totals = bars
    let peak = max(1, totals.max() ?? 0)
    let colors = series.map { UsageInk.tint($0.name, p) }
    let height = rect.height - 18
    let columns = grid ? (labels.count == 30 ? 10 : labels.count == 24 ? 8 : labels.count == 12 ? 6 : 7) : labels.count
    let step = rect.width / CGFloat(columns)
    let band = height / CGFloat(labels.count / columns)
    let base = rect.minY + height
    if paired {
      for i in 0...3 {
        UsageInk.box(NSRect(x: rect.minX, y: base - height * CGFloat(i) / 4, width: rect.width, height: 1), p.sep)
      }
    }
    for i in labels.indices {
      let mid = rect.minX + (CGFloat(i % columns) + 0.5) * step
      let bottom = rect.minY + CGFloat(i / columns + 1) * band
      let width = step * (paired || grid ? 0.86 : 0.66)
      let x = mid - width / 2
      if grid {
        let cell = NSRect(x: x, y: bottom - band + 1, width: width, height: band - 3)
        UsageInk.box(cell, p.surface, 4)
        if let index = series.indices.max(by: { series[$0].values[i] < series[$1].values[i] }), totals[i] > 0 {
          UsageInk.box(cell, colors[index].withAlphaComponent(0.16 + 0.54 * CGFloat(totals[i]) / CGFloat(peak)), 4)
        }
        NotchInk.text(labels[i], 10, 550, p.ink, x: x, mid: cell.midY, width: width, align: .center)
        continue
      }
      var y = bottom
      for j in series.indices {
        let n = series[j].values[i]
        guard n > 0 else { continue }
        let h = CGFloat(n) / CGFloat(peak) * height
        if paired {
          let slot = width / CGFloat(series.count)
          let bar = NSRect(x: x + CGFloat(j) * slot, y: base - max(1, h), width: max(0.5, slot * 0.86), height: max(1, h))
          UsageInk.box(bar, colors[j], min(3, bar.width / 2))
        } else {
          y -= h
          UsageInk.box(NSRect(x: x, y: y, width: width, height: h), colors[j], min(2, h / 2))
        }
      }
      if !paired {
        // Segment the entire stack on the same scale, including its unfilled track.
        UsageInk.box(NSRect(x: x, y: rect.minY, width: width, height: y - rect.minY), p.surface, 2)
        for k in 1..<10 {
          UsageInk.box(NSRect(x: x, y: base - height * CGFloat(k) / 10, width: width, height: 1.5), p.panel)
        }
      }
      let sparse = step < 34
      guard !sparse || i == 0 || i == labels.count / 2 || i == labels.count - 1 else { continue }
      let label = paired ? (i == labels.count - 1 ? "Today" : starts[i].formatted(.dateTime.month(.abbreviated).day())) : labels[i]
      let w = sparse ? 70 : step
      NotchInk.text(label, 10.5, 500, p.dim, x: min(rect.maxX - w, max(rect.minX, mid - w / 2)), mid: base + 11, width: w, align: .center)
    }
    if paired {
      let mean = CGFloat(total) / CGFloat(totals.count)
      let line = NSBezierPath(), y = base - height * mean / CGFloat(peak)
      line.move(to: NSPoint(x: rect.minX, y: y))
      line.line(to: NSPoint(x: rect.maxX, y: y))
      line.setLineDash([3, 3], count: 2, phase: 0)
      p.dim.setStroke()
      line.stroke()
    }
  }
}

final class AgentOverviewPage: AgentUsageBody {
  let range: StudySegments, mode: StudySegments

  override init(palette: StudyPalette, hub: OrbitWorkspace) {
    range = StudySegments(["Day", "Week", "Month", "Year"], palette: palette, fontSize: 11, padding: 6, height: 20)
    mode = StudySegments(["Bars", "Grid"], palette: palette, fontSize: 11, padding: 6, height: 20)
    super.init(palette: palette, hub: hub)
    range.selected = 1
    for (control, title) in [(range, "Observed period"), (mode, "Chart style")] {
      control.setAccessibilityLabel(title)
      control.onPick = { [weak self] _ in self?.render() }
      canvas.addSubview(control)
    }
    update(now: Date())
  }
  required init?(coder: NSCoder) { nil }

  override func arrange(_ left: NSRect, _ right: NSRect) {
    range.place(at: NSPoint(x: right.minX + 10, y: 9))
    mode.place(at: NSPoint(x: right.maxX - mode.width() - 10, y: 9))
  }

  override func render() {
    let span = AgentSpan.allCases[range.selected]
    let chart = hub.agents.chart(hub.data.sessions, span: span, now: now)
    let total = chart.total, p = palette, grid = mode.selected == 1
    let sum = chart.series.isEmpty ? "Unavailable" : "\(amount(total)) tokens"
    var change = "Previous unavailable"
    if chart.hasPrevious, chart.previous > 0 {
      let delta = (Double(total) / Double(chart.previous) - 1) * 100
      change = String(format: "%+.0f%% vs previous", delta)
    }
    let shares = chart.series.map { share($0.values.reduce(0, +), of: total) }
    for row in rows {
      let name = row.name, remaining = quotas[name]?.remaining
      let quota = remaining.map { "\($0)% left" + (quotas[name]?.period.map { " · \($0)" } ?? "") } ?? "No limits reported"
      let fraction = chart.series.firstIndex { $0.name == name }.map { shares[$0] } ?? "Unavailable"
      row.summary = "\(quota), observed share \(fraction)"
      row.paint = { rect, _ in
        UsageInk.box(rect, p.paper, 12)
        let ring = NSRect(x: 9, y: rect.midY - 15, width: 30, height: 30)
        AgentMark.draw(name, in: ring.insetBy(dx: 6, dy: 6))
        let track = NSBezierPath(ovalIn: ring)
        track.lineWidth = 2.5
        p.sep.setStroke()
        track.stroke()
        if let remaining, remaining > 0 {
          let arc = NSBezierPath()
          arc.appendArc(withCenter: NSPoint(x: ring.midX, y: ring.midY), radius: 15, startAngle: -90, endAngle: -90 + CGFloat(remaining) * 3.6)
          arc.lineWidth = 2.5
          (remaining < 25 ? NotchInk.orange : p.green).setStroke()
          arc.stroke()
        }
        let w = rect.width - 54
        let hasShare = fraction != "Unavailable"
        NotchInk.text(name, 12, 600, p.ink, x: 46, mid: rect.midY - 8, width: w - (hasShare ? 37 : 0))
        if hasShare { NotchInk.text(fraction, 11, 550, UsageInk.tint(name, p), x: 46, mid: rect.midY - 8, width: w, align: .right) }
        NotchInk.text(quota, w < 110 ? 10 : 11, 450, p.dim, x: 46, mid: rect.midY + 8, width: w)
      }
    }
    detail.describe("Observed tokens", "\(grid ? "Grid" : "Bars"), \(span.rawValue), \(sum), \(change), \(chart.spoken())")
    detail.paint = { rect in
      UsageInk.box(rect, p.panel, 15)
      let w = rect.width - 24
      NotchInk.text(sum, w < 330 ? 16 : 20, 650, p.ink, x: 12, mid: 53, width: w - 125)
      NotchInk.text(change, 11, 500, p.dim, x: 12, mid: 53, width: w, align: .right)
      if chart.series.isEmpty {
        NotchInk.text("No token observations", 12, 450, p.dim, x: 12, mid: rect.midY + 12, width: w, align: .center)
      } else {
        chart.plot(NSRect(x: 12, y: 73, width: w, height: rect.height - 119), palette: p, grid: grid)
      }
      var x: CGFloat = 12
      if total > 0 {
        let bar = NSRect(x: x, y: rect.height - 40, width: w, height: 16)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: bar, xRadius: 8, yRadius: 8).addClip()
        for (i, series) in chart.series.enumerated() {
          let portion = w * CGFloat(series.values.reduce(0, +)) / CGFloat(total)
          let label = "\(series.name)  \(shares[i])"
          UsageInk.box(NSRect(x: x, y: bar.minY, width: portion, height: 16), UsageInk.tint(series.name, p))
          if Study.width(label, .study(10, 600)) + 12 < portion {
            NotchInk.text(label, 10, 600, p.isLight ? .white : .black, x: x, mid: bar.midY, width: portion, align: .center)
          }
          x += portion
        }
        NSGraphicsContext.restoreGraphicsState()
      }
      NotchInk.text(grid ? "Observed · color shows top provider" : "Observed · share by provider", 10.5, 500, p.dim, x: 12, mid: rect.height - 13, width: w)
    }
  }
}
