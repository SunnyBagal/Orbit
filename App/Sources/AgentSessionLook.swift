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

/// The sessions list: one card, a heading for each group and one line for each agent. The heading says the state once,
/// the right side says the rest. Only an agent that needs you has a second line, with what it wants.
@MainActor
enum AgentSessionLook {
  static let inset: CGFloat = 6, head: CGFloat = 24
  static func height(_ group: AgentSessionGroup) -> CGFloat { group == .needsYou ? 42 : 27 }

  static func ink(_ group: AgentSessionGroup) -> NSColor {
    switch group {
    case .needsYou: NotchInk.orange
    case .working, .running: NotchInk.mint
    case .waiting: NotchInk.mint.withAlphaComponent(0.5)
    case .yourTurn, .over: .study(0x8E8E96)
    }
  }

  static func heading(_ group: AgentSessionGroup, _ count: Int, in rect: NSRect) {
    let mid = rect.midY + 1.5
    UsageInk.box(NSRect(x: 14.5, y: mid - 3, width: 6, height: 6), ink(group), 3)
    let used = NotchInk.text(group.name, 11, 600, group == .needsYou ? NotchInk.orange : NotchInk.quiet, x: 31, mid: mid, width: rect.width - 66)
    NotchInk.text("\(count)", 11, 500, .study(0x85858D), x: 31 + used + 5, mid: mid, width: 30, tabular: true)
  }

  struct Row { var agent: String, title: String, line: String, time: String, group: AgentSessionGroup, chosen: Bool }

  static func draw(_ r: Row, in rect: NSRect, hot: Bool) {
    let asks = r.group == .needsYou
    if r.chosen || hot || asks {
      UsageInk.box(rect, r.chosen ? UsageInk.lifted : asks ? NotchInk.orange.withAlphaComponent(hot ? 0.17 : 0.12) : .study(0x37373B), 11)
    }
    let w = rect.width - 10, x: CGFloat = 31, mid = asks ? rect.midY - 8 : rect.midY
    AgentMark.draw(r.agent, in: NSRect(x: 10, y: mid - 7.5, width: 15, height: 15))
    let time = r.time.isEmpty ? 0 : Study.width(r.time, .study(11, 500, tabular: true)) + 1
    NotchInk.text(r.time, 11, 500, r.chosen ? .study(0xC8C8CE) : .study(0x96969E), x: w - time, mid: mid, width: time, align: .right, tabular: true)
    // White while there is something to follow, softer once the agent rests.
    NotchInk.text(r.title, 12.5, 550, !r.chosen && r.group >= .yourTurn ? .study(0xCFCFD5) : .white, x: x, mid: mid, width: w - x - (time > 0 ? time + 8 : 0))
    if asks { NotchInk.text(r.line, 11, 500, NotchInk.orange, x: x, mid: rect.midY + 8.5, width: w - x) }
  }

  /// All that is over, behind one line.
  static func completed(_ count: Int, expanded: Bool, in rect: NSRect, hot: Bool) {
    if hot { UsageInk.box(rect, .study(0x37373B), 9) }
    heading(.over, count, in: rect)
    (expanded ? StudyIcon.up : .down).draw(in: NSRect(x: rect.width - 19, y: rect.midY - 3, width: 9, height: 9), color: NotchInk.quiet)
  }
}
