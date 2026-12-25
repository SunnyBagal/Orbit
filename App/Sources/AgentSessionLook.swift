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

extension OrbitWorkspace {
  /// The group an agent stands in, the same on every page.
  func group(_ s: WatchSession) -> AgentSessionGroup {
    s.finished != nil ? .over : .init(detected[s.id].flatMap { _ in AgentWords(s.id, hub: self) }, asks: s.state == .attention)
  }
}

/// The sessions list. Above, the agents themselves, piled up by what they do; below, their names with the same logos.
/// The colours are those of Overview: violet works, pink is your turn, orange needs you.
@MainActor
enum AgentSessionLook {
  static let inset: CGFloat = 6, mark: CGFloat = 13, step: CGFloat = 15.5
  static let piles: [AgentSessionGroup] = [.needsYou, .working, .waiting, .yourTurn]
  /// Where each pile begins, so that the words under them stand equally far apart. `edge` is room for the light behind a logo.
  static let begins: [CGFloat] = [0, 57, 105, 153], edge: CGFloat = 3
  static var quiet: NSColor { .study(AgentHeat.strong() ? 0xD2CEDE : 0x9A96A8) }
  static let lifted = NSColor.study(0x2D2645), hot = NSColor.study(0x1E1A2D)
  static let violet = AgentHeat.ink(0.6), pink = AgentHeat.ink(0.74)
  static func height(_ group: AgentSessionGroup) -> CGFloat { group == .needsYou ? 46 : 32 }
  /// One that runs without a word on what it does stands with those that work.
  static func pile(_ group: AgentSessionGroup) -> AgentSessionGroup { group == .running ? .working : group }

  static func ink(_ group: AgentSessionGroup) -> NSColor {
    switch group {
    case .needsYou: NotchInk.orange
    case .working, .running: violet
    case .waiting: .study(0xE0D6FF) // twice as bright as the violet of Working
    case .yourTurn: pink
    case .over: quiet
    }
  }

  static func label(_ text: String, _ size: CGFloat, _ color: NSColor, x: CGFloat, mid: CGFloat, right: Bool = false) {
    let line = NSAttributedString(string: text, attributes: [.font: NSFont.code(size, .regular), .foregroundColor: color])
    let size = line.size()
    line.draw(at: NSPoint(x: right ? x - size.width : x, y: (mid - size.height / 2).rounded()))
  }

  /// Logos beside each other in a pile, two lines at most.
  static func across(_ width: CGFloat) -> Int { max(1, min(3, Int((width - edge + step - mark) / step))) }
  /// What the piles take, with the number over the highest and the words under all.
  static func tall(_ highest: Int, across: Int) -> CGFloat { 24 + (highest > across ? 2 : 1) * step + 17 }

  /// One pile: its number stands on its logos. `chosen` is the agent on the right side.
  static func pile(_ agents: [String], _ group: AgentSessionGroup, _ name: String, chosen: Int?, in rect: NSRect, across: Int, hot: Bool) {
    let count = agents.count, most = across * 2, more = count > most ? count - most + 1 : 0, shown = count - more
    let rows = count > across ? 2 : 1, ground = rect.height - 17
    func place(_ i: Int) -> NSRect {
      // The first line stands on top, so that a lone one is the last.
      NSRect(x: edge + CGFloat(i % across) * step, y: ground - CGFloat((count == 0 ? 1 : rows) - i / across) * step + 1, width: mark, height: mark)
    }
    for (i, agent) in agents.prefix(shown).enumerated() {
      let cell = place(i)
      if i == chosen { UsageInk.box(cell.insetBy(dx: -2, dy: -2), ink(group).withAlphaComponent(0.42), 4.5) }
      AgentMark.draw(agent, in: cell)
    }
    if more > 0 {
      let cell = place(shown), holds = chosen.map { $0 >= shown } == true
      if holds { UsageInk.box(cell.insetBy(dx: -2, dy: -2), ink(group).withAlphaComponent(0.42), 4.5) }
      label("+\(more)", 8, holds ? .white : quiet, x: cell.minX, mid: cell.midY)
    }
    // Thin and large, as only a number that stands alone can be.
    let number = NSAttributedString(string: "\(count)", attributes: [
      .font: NSFont.systemFont(ofSize: 24, weight: .light), .foregroundColor: count == 0 ? .study(AgentHeat.strong() ? 0xA39EB2 : 0x5E5A6B) : ink(group), .kern: -1])
    number.draw(at: NSPoint(x: edge - 1, y: (ground - (count == 0 ? 0 : CGFloat(rows) * step) - 12 - number.size().height / 2).rounded()))
    label(name, 8.5, hot ? .white : group == .needsYou && count > 0 ? ink(group) : quiet, x: edge, mid: rect.height - 6)
  }

  struct Row { var agent: String, title: String, line: String, time: String, group: AgentSessionGroup, program: AgentProgram?, chosen: Bool }

  static func draw(_ r: Row, in rect: NSRect, hot: Bool) {
    let ground = r.chosen ? lifted : hot ? Self.hot : AgentHeat.ground
    if r.chosen || hot { UsageInk.box(rect, ground, 10) }
    let asks = r.group == .needsYou, w = rect.width - 9, x: CGFloat = 35, mid = asks ? rect.midY - 7.5 : rect.midY
    let logo = NSRect(x: 8, y: rect.midY - 9, width: 18, height: 18)
    if let c = NSGraphicsContext.current?.cgContext {
      c.saveGState()
      c.setAlpha(r.group == .over && !r.chosen && !AgentHeat.strong() ? 0.55 : 1)
      AgentMark.draw(r.agent, in: logo)
      c.restoreGState()
    }
    // Its state, at the corner of its logo. Each has its own shape, so that it doesn't take colour to see it:
    // a dot works, a ring waits for jobs, a diamond is your turn. One that needs you has a line of its own below.
    if r.group != .over {
      let dot = NSRect(x: logo.maxX - 4, y: logo.minY - 3, width: 7, height: 7)
      if r.group == .yourTurn {
        diamond(dot.insetBy(dx: -3, dy: -3), ground)
        diamond(dot.insetBy(dx: -1, dy: -1), ink(r.group))
      } else {
        UsageInk.box(dot.insetBy(dx: -1.5, dy: -1.5), ground, 5)
        UsageInk.box(dot, ink(r.group), 3.5)
      }
      if r.group == .waiting { UsageInk.box(dot.insetBy(dx: 2, dy: 2), ground, 1.5) }
    }
    let time = r.time.isEmpty ? 0 : ceil((r.time as NSString).size(withAttributes: [.font: NSFont.code(10, .regular)]).width)
    label(r.time, 10, r.chosen ? .study(0xD2CDE2) : quiet, x: w, mid: mid, right: true)
    var right = w - (time > 0 ? time + 7 : 0)
    // What it runs now.
    if let program = r.program, program.draw(in: NSRect(x: right - 12, y: mid - 6, width: 12, height: 12)) { right -= 19 }
    NotchInk.text(r.title, 12.5, 500, r.group == .over && !r.chosen ? .study(0xB4B0C0) : .white, x: x, mid: mid, width: right - x)
    if asks { NotchInk.text(r.line, 11, 450, NotchInk.orange, x: x, mid: rect.midY + 8.5, width: w - x) }
  }

  /// Its corners reach the sides of `box`. At 9 points it weighs as much as a dot of 7.
  private static func diamond(_ box: NSRect, _ color: NSColor) {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: box.midX, y: box.minY))
    for point in [NSPoint(x: box.maxX, y: box.midY), NSPoint(x: box.midX, y: box.maxY), NSPoint(x: box.minX, y: box.midY)] { path.line(to: point) }
    path.close()
    color.setFill()
    path.fill()
  }

  /// All that is over, behind one line.
  static func completed(_ count: Int, expanded: Bool, in rect: NSRect, hot: Bool) {
    if hot { UsageInk.box(rect, Self.hot, 10) }
    label("COMPLETED \(count)", 8.5, quiet, x: 35, mid: rect.midY)
    (expanded ? StudyIcon.up : .down).draw(in: NSRect(x: rect.width - 18, y: rect.midY - 4, width: 9, height: 9), color: quiet)
  }

  /// How full the context is: the bar shows as much of Overview's scale as is used.
  static func bar(_ used: CGFloat, in rect: NSRect) {
    let r = rect.height / 2
    UsageInk.box(rect, .white.withAlphaComponent(AgentHeat.strong() ? 0.3 : 0.1), r)
    guard used > 0, let c = NSGraphicsContext.current?.cgContext else { return }
    let stops: [CGFloat] = [0.42, 0.6, 0.74, 0.88, 1]
    guard let scale = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map { AgentHeat.color($0) } as CFArray, locations: [0, 0.35, 0.65, 0.85, 1]) else { return }
    c.saveGState()
    NSBezierPath(roundedRect: NSRect(x: rect.minX, y: rect.minY, width: max(rect.height, rect.width * min(1, used)), height: rect.height), xRadius: r, yRadius: r).addClip()
    c.drawLinearGradient(scale, start: CGPoint(x: rect.minX, y: 0), end: CGPoint(x: rect.maxX, y: 0), options: [])
    c.restoreGState()
  }
}
