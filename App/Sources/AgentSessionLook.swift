import AppKit

/// The groups of the sessions list, in their order. An agent whose turn is over but whose jobs still run waits:
/// it is neither at work nor done.
enum AgentSessionGroup: Int, Comparable {
  case needsYou, working, waiting, running, yourTurn, over
  static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

  init(_ words: AgentWords?, asks: Bool) {
    self = switch words?.rank {
    case .needsYou: .needsYou
    case .working: words?.clock == "Waiting" ? .waiting : .working
    case .running: .running
    case .yourTurn: .yourTurn
    case .over: .over
    case nil: asks ? .needsYou : .working
    }
  }

  var name: String {
    switch self {
    case .needsYou: "Needs you"
    case .working: "Working"
    case .waiting: "Waiting for jobs"
    case .running: "Running"
    case .yourTurn: "Your turn"
    case .over: "Completed"
    }
  }
}

/// The sessions list. Above, one square for each agent, piled up by what it does; below, their names with the same squares.
/// Orange is only for what needs you. The brighter a square, the more goes on.
@MainActor
enum AgentSessionLook {
  static let inset: CGFloat = 6, square: CGFloat = 8, step: CGFloat = 11, across = 4, most = 16
  static let piles: [AgentSessionGroup] = [.needsYou, .working, .waiting, .yourTurn]
  /// Where each pile begins, so that the words under them stand equally far apart. `edge` is room for the ring at its left.
  static let begins: [CGFloat] = [0, 57, 105, 153], edge: CGFloat = 3
  static let hot = NSColor.study(0x37373B)
  static func height(_ group: AgentSessionGroup) -> CGFloat { group == .needsYou ? 42 : 27 }
  /// One that runs without a word on what it does stands with those that work.
  static func pile(_ group: AgentSessionGroup) -> AgentSessionGroup { group == .running ? .working : group }

  static func ink(_ group: AgentSessionGroup) -> NSColor {
    switch group {
    case .needsYou: NotchInk.orange
    case .working, .running: .study(0xF6F5F2)
    case .waiting: .white.withAlphaComponent(0.5)
    case .yourTurn, .over: .white.withAlphaComponent(0.24)
    }
  }

  static func label(_ text: String, _ size: CGFloat, _ color: NSColor, x: CGFloat, mid: CGFloat, right: Bool = false) {
    let line = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: color])
    let size = line.size()
    line.draw(at: NSPoint(x: right ? x - size.width : x, y: (mid - size.height / 2).rounded()))
  }

  /// What the piles take, with the number over the highest and the words under all.
  static func tall(_ highest: Int) -> CGFloat { 24 + CGFloat(max(1, (min(most, highest) + across - 1) / across)) * step + 16 }

  /// One pile: its number stands on its squares, which grow from the ground. `chosen` is the agent on the right side.
  static func pile(_ count: Int, _ group: AgentSessionGroup, _ name: String, chosen: Int?, in rect: NSRect, hot: Bool) {
    let shown = min(most, count), rows = (shown + across - 1) / across, ground = rect.height - 16, asks = group == .needsYou && count > 0
    for i in 0..<shown {
      let cell = NSRect(x: edge + CGFloat(i % across) * step, y: ground - CGFloat(i / across + 1) * step + 1, width: square, height: square)
      UsageInk.box(cell, ink(group), 1.5)
      if i == chosen {
        let ring = NSBezierPath(roundedRect: cell.insetBy(dx: -1.75, dy: -1.75), xRadius: 2.75, yRadius: 2.75)
        ring.lineWidth = 1
        (asks ? NotchInk.orange : .white).setStroke()
        ring.stroke()
      }
    }
    // Thin and large, as only a number that stands alone can be.
    let number = NSAttributedString(string: "\(count)", attributes: [
      .font: NSFont.systemFont(ofSize: 23, weight: .light), .foregroundColor: asks ? NotchInk.orange : count == 0 ? .study(0x77777F) : .white, .kern: -1])
    number.draw(at: NSPoint(x: edge - 1, y: (ground - CGFloat(rows) * step - 11 - number.size().height / 2).rounded()))
    label(name, 8.5, asks ? NotchInk.orange : hot ? .white : .study(0xA9A9B0), x: edge, mid: rect.height - 6)
  }

  struct Row { var title: String, line: String, time: String, group: AgentSessionGroup, chosen: Bool }

  static func draw(_ r: Row, in rect: NSRect, hot: Bool) {
    if r.chosen || hot { UsageInk.box(rect, r.chosen ? UsageInk.lifted : Self.hot, 9) }
    let asks = r.group == .needsYou, w = rect.width - 9, x: CGFloat = 24, mid = asks ? rect.midY - 7.5 : rect.midY
    UsageInk.box(NSRect(x: 8, y: mid - 3.5, width: 7, height: 7), ink(r.group), 1.5)
    let time = r.time.isEmpty ? 0 : ceil((r.time as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)]).width)
    label(r.time, 10, .study(r.chosen ? 0xD0D0D5 : 0x96969E), x: w, mid: mid, right: true)
    NotchInk.text(r.title, 12.5, 500, r.group >= .yourTurn && !r.chosen ? .study(0xC4C4CB) : .white, x: x, mid: mid, width: w - x - (time > 0 ? time + 8 : 0))
    if asks { NotchInk.text(r.line, 11, 450, NotchInk.orange, x: x, mid: rect.midY + 8.5, width: w - x) }
  }

  /// All that is over, behind one line.
  static func completed(_ count: Int, expanded: Bool, in rect: NSRect, hot: Bool) {
    if hot { UsageInk.box(rect, Self.hot, 9) }
    label("COMPLETED \(count)", 8.5, .study(0xA9A9B0), x: 24, mid: rect.midY)
    (expanded ? StudyIcon.up : .down).draw(in: NSRect(x: rect.width - 18, y: rect.midY - 4, width: 9, height: 9), color: NotchInk.quiet)
  }
}
