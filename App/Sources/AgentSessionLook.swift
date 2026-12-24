import AppKit

/// How the list of sessions looks: one card like those of Overview, with a heading for each group.
@MainActor
enum AgentSessionLook {
  static let inset: CGFloat = 8, row: CGFloat = 44, step: CGFloat = 46, head: CGFloat = 27
  static let chosen = NSColor.study(0x30264F), hot = NSColor.study(0x1D192B), asks = NSColor.study(0x2B1D1E)

  static func name(_ rank: AgentWords.Rank) -> String {
    switch rank {
    case .needsYou: "Needs you"
    case .working: "Working"
    case .running: "Running"
    case .yourTurn: "Your turn"
    case .over: "Completed"
    }
  }

  /// The colour of a group. It stands at its heading only, so that a row needs no mark of its own.
  static func ink(_ rank: AgentWords.Rank) -> NSColor {
    switch rank {
    case .needsYou: NotchInk.orange
    case .working, .running: NotchInk.mint
    case .yourTurn: .study(0xA888FA)
    case .over: .study(0x6F6A7E)
    }
  }

  static func heading(_ rank: AgentWords.Rank, _ count: Int, in rect: NSRect) {
    let mid = rect.midY + 1
    UsageInk.box(NSRect(x: 10, y: mid - 3, width: 6, height: 6), ink(rank), 3)
    let used = NotchInk.text(name(rank), 11.5, 600, rank == .needsYou ? NotchInk.orange : .study(0xD9D5E4), x: 23, mid: mid, width: rect.width - 60)
    NotchInk.text("\(count)", 11.5, 500, .study(0x918CA0), x: 23 + used + 6, mid: mid, width: 30, tabular: true)
  }

  struct Row {
    var agent: String, title: String, line: String, time: String
    var asks: Bool, chosen: Bool
  }

  static func draw(_ r: Row, in rect: NSRect, hot: Bool) {
    if r.chosen {
      UsageInk.box(rect, .study(0x57478A), 12)
      UsageInk.box(rect.insetBy(dx: 0.75, dy: 0.75), chosen, 11.25)
    } else if hot || r.asks { UsageInk.box(rect, r.asks ? asks : Self.hot, 12) }
    let w = rect.width - 11, x: CGFloat = 45, top = rect.midY - 8.5, below = rect.midY + 9
    AgentMark.draw(r.agent, in: NSRect(x: 11, y: rect.midY - 12, width: 24, height: 24))
    let time = r.time.isEmpty ? 0 : Study.width(r.time, .study(11, 500, tabular: true)) + 1
    NotchInk.text(r.time, 11, 500, r.chosen ? .study(0xC9C2DE) : .study(0x918CA0), x: w - time, mid: below, width: time, align: .right, tabular: true)
    NotchInk.text(r.title, 13, 570, .white, x: x, mid: top, width: w - x)
    NotchInk.text(r.line, 11.25, 450, r.asks ? NotchInk.orange : r.chosen ? .study(0xC9C2DE) : NotchInk.quiet, x: x, mid: below, width: w - x - (time > 0 ? time + 9 : 0))
  }

  /// All that is over, behind one line.
  static func completed(_ count: Int, expanded: Bool, in rect: NSRect, hot: Bool) {
    if hot { UsageInk.box(rect, Self.hot, 9) }
    heading(.over, count, in: rect)
    (expanded ? StudyIcon.up : .down).draw(in: NSRect(x: rect.width - 20, y: rect.midY - 3.5, width: 9, height: 9), color: NotchInk.quiet)
  }

  /// A row of cells like those of the heatmap, lit as far as the part goes. The last one is lit by what is left over.
  static func cells(_ rect: NSRect, _ part: CGFloat) {
    let n = max(1, Int((rect.width + 3) / 12)), wide = (rect.width + 3) / CGFloat(n) - 3
    for i in 0..<n {
      let cell = NSRect(x: rect.minX + CGFloat(i) * (wide + 3), y: rect.minY, width: wide, height: rect.height)
      UsageInk.box(cell, .study(0x25203A), 2.5)
      let lit = min(1, max(0, part * CGFloat(n) - CGFloat(i))), heat = 0.3 + 0.7 * CGFloat(i) / CGFloat(max(1, n - 1))
      if lit > 0, let color = NSColor(cgColor: AgentHeat.color(heat, alpha: 0.35 + 0.65 * lit)) { UsageInk.box(cell, color, 2.5) }
    }
  }

  /// A still light in the corner of a card, under what it says.
  static func glow() -> CAGradientLayer {
    let glow = CAGradientLayer()
    glow.type = .radial
    glow.colors = [AgentHeat.color(0.42, alpha: 0.34), AgentHeat.color(0.42, alpha: 0.1), AgentHeat.color(0.42, alpha: 0)]
    glow.locations = [0, 0.45, 1]
    (glow.startPoint, glow.endPoint) = (CGPoint(x: 0.5, y: 0.5), CGPoint(x: 1, y: 1))
    return glow
  }

  /// The ground and the rim of a card, on its layer.
  static func card(_ view: NSView) {
    view.wantsLayer = true
    view.layer?.backgroundColor = AgentHeat.ground.cgColor
    view.layer?.borderColor = AgentHeat.rim.cgColor
    view.layer?.borderWidth = 0.75
    view.layer?.cornerRadius = 18
    view.layer?.cornerCurve = .continuous
  }
}
