import AppKit

/// How the list of sessions looks: one card like those of Overview, with a heading for each group.
@MainActor
enum AgentSessionLook {
  static let inset: CGFloat = 7, row: CGFloat = 44, step: CGFloat = 46, head: CGFloat = 25
  static let chosen = NSColor.study(0x2C2449), hot = NSColor.study(0x1C1829)

  static func name(_ rank: AgentWords.Rank) -> String {
    switch rank {
    case .needsYou: "Needs you"
    case .working: "Working"
    case .running: "Running"
    case .yourTurn: "Your turn"
    case .over: "Completed"
    }
  }

  static func heading(_ title: String, _ count: Int, asks: Bool, in rect: NSRect) {
    let used = NotchInk.text(title, 10.5, 600, asks ? NotchInk.orange : NotchInk.quiet, x: 9, mid: rect.midY + 1, width: rect.width - 40)
    NotchInk.text("\(count)", 10.5, 500, .study(0x8B8698), x: 9 + used + 6, mid: rect.midY + 1, width: 30, tabular: true)
  }

  struct Row {
    var agent: String, title: String, line: String
    /// The time or the speed, and what it used.
    var corner: String, tokens: String
    /// From nothing to the most that a session here used.
    var heat: CGFloat
    var tint: NSColor, asks: Bool, chosen: Bool
  }

  static func draw(_ r: Row, in rect: NSRect, hot: Bool) {
    if r.chosen {
      UsageInk.box(rect, AgentHeat.rim, 11)
      UsageInk.box(rect.insetBy(dx: 0.75, dy: 0.75), chosen, 10.25)
    } else if hot { UsageInk.box(rect, Self.hot, 11) }
    let w = rect.width - 9, x: CGFloat = 42, top = rect.midY - 8, below = rect.midY + 8.5
    AgentMark.draw(r.agent, in: NSRect(x: 11, y: rect.midY - 10, width: 20, height: 20))
    // The ground shows around the dot, so it stands clear of the logo.
    UsageInk.box(NSRect(x: 25, y: rect.midY + 3, width: 11, height: 11), r.chosen ? chosen : hot ? Self.hot : AgentHeat.ground, 5.5)
    UsageInk.box(NSRect(x: 27, y: rect.midY + 5, width: 7, height: 7), r.tint, 3.5)
    func right(_ text: String, _ size: CGFloat, _ color: NSColor, _ mid: CGFloat) -> CGFloat {
      guard !text.isEmpty else { return 0 }
      let width = Study.width(text, .study(size, 500, tabular: true))
      NotchInk.text(text, size, 500, color, x: w - width - 1, mid: mid, width: width + 1, align: .right, tabular: true)
      return width + 8
    }
    let time = right(r.corner, 10.75, NotchInk.quiet, top), used = right(r.tokens, 10.75, AgentHeat.ink(r.heat), below)
    NotchInk.text(r.title, 12.5, 550, .white, x: x, mid: top, width: w - x - time)
    NotchInk.text(r.line, 11, 450, r.asks ? NotchInk.orange : NotchInk.quiet, x: x, mid: below, width: w - x - used)
  }

  /// All that is over, behind one line.
  static func completed(_ count: Int, expanded: Bool, in rect: NSRect, hot: Bool) {
    if hot { UsageInk.box(rect, Self.hot, 9) }
    heading(name(.over), count, asks: false, in: rect)
    (expanded ? StudyIcon.up : .down).draw(in: NSRect(x: rect.width - 19, y: rect.midY - 4, width: 9, height: 9), color: NotchInk.quiet)
  }

  /// A bar filled with the colours of the charts, as far as the part goes.
  static func meter(_ rect: NSRect, _ part: CGFloat) {
    guard part > 0, let context = NSGraphicsContext.current?.cgContext, let space = CGColorSpace(name: CGColorSpace.sRGB),
          let colors = CGGradient(colorsSpace: space, colors: AgentHeat.stops.dropFirst(2).map { AgentHeat.color($0.at) } as CFArray, locations: nil) else { return }
    context.saveGState()
    NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.minY, width: max(rect.height, rect.width * part), height: rect.height), xRadius: rect.height / 2, yRadius: rect.height / 2).addClip()
    context.drawLinearGradient(colors, start: CGPoint(x: rect.minX, y: 0), end: CGPoint(x: rect.maxX, y: 0), options: [])
    context.restoreGState()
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
