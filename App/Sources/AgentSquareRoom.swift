import AppKit

/// How big the square beside a session's words can be. It takes only room that nothing else needs: no number, word or
/// command is cut or loses a line for it. Without that room it isn't there.
struct AgentSquareRoom: Equatable {
  static let sides = Array(stride(from: CGFloat(104), through: 44, by: -4)), gap: CGFloat = 16
  /// From the top of the numbers down to the square.
  static let top: CGFloat = 4

  /// What the widest row of numbers takes.
  var numbers: CGFloat = 0
  /// Words that wrap, the room their lines have, and what stands at their right.
  var words = NSAttributedString(), height: CGFloat = 0, beside: CGFloat = 0
  var commands: [AgentCommand] = []
  /// From the top of the numbers down to the commands.
  var commandTop: CGFloat = 0

  mutating func say(_ line: NSAttributedString, height: CGFloat, beside: CGFloat = 0) {
    (words, self.height, self.beside) = (line, height, beside)
  }
  mutating func keep(_ rows: [CGFloat]) { numbers = max(numbers, rows.max() ?? 0) }

  /// What the page's two rows of numbers take. `times` are the clocks at the right of the first.
  @MainActor static func rows(tokens: String, speed: String?, times: CGFloat, counts: [(String, String?)], coming: Bool) -> [CGFloat] {
    let big = Study.width(tokens, .study(29, 700, tabular: true)), small = NSFont.study(11.25, 600)
    let first = big + 8 + Study.width("tokens", .study(11, 500)) + 8 + (speed.map { Study.width($0, .study(11, 550, tabular: true)) + 8 } ?? 0) + times
    // The last one stands at the right edge, the others follow each other from the left.
    let second = counts.enumerated().reduce(CGFloat(4)) { x, count in
      let (i, (label, value)) = count, last = i == counts.count - 1
      guard let value else { return coming ? x + (last ? 74 : 77) : x }
      return x + Study.width(label, .study(11.25, 500)) + Study.width(value, small) + (last ? 6 : 32)
    }
    return [first, second, big / 0.4]
  }

  /// The biggest side, or 0. `size` is the room of the numbers, words and commands when no square is there.
  @MainActor func side(in size: NSSize, commands list: AgentCommandList) -> CGFloat {
    Self.sides.first { side in
      let width = size.width - side - Self.gap
      return Self.top + side <= size.height && numbers <= width && wordsFit(width, of: size.width)
        && (!reaches(side) || commandsFit(width, of: size, list))
    } ?? 0
  }

  /// The biggest side under the numbers, with the commands beside it, or 0.
  @MainActor func low(in size: NSSize, commands list: AgentCommandList) -> CGFloat {
    guard numbers > 0 else { return 0 }
    return Self.sides.first { side in
      commandTop + side <= size.height && (commands.isEmpty || commandsFit(size.width - side - Self.gap, of: size, list))
    } ?? 0
  }

  /// Whether the commands start beside the square. One that ends above them leaves them the whole width.
  func reaches(_ side: CGFloat) -> Bool { !commands.isEmpty && Self.top + side > commandTop - 6 }

  private func wordsFit(_ width: CGFloat, of whole: CGFloat) -> Bool {
    func lines(_ width: CGFloat) -> CGFloat {
      ceil(words.boundingRect(with: NSSize(width: max(1, width - beside), height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height)
    }
    guard words.length > 0 else { return true }
    let needs = lines(width)
    // Words too long for the whole card say so already. They keep as many lines.
    return needs <= height || (lines(whole) > height && width - beside >= 200)
  }

  @MainActor private func commandsFit(_ width: CGFloat, of size: NSSize, _ list: AgentCommandList) -> Bool {
    let done = commands.filter { $0.ended != nil }.sorted { $0.ended! > $1.ended! }.prefix(3), room = size.height - commandTop
    let wide = Self.lines(list, done.count, NSSize(width: size.width, height: room)), narrow = Self.lines(list, done.count, NSSize(width: width, height: room))
    guard narrow.below <= wide.below, narrow.finished >= wide.finished else { return false }
    return done.prefix(wide.finished).allSatisfy { Self.width(of: $0) <= width }
  }

  /// Lines of the running command that stay out of sight, and finished commands that have room, as the list lays them out.
  @MainActor private static func lines(_ list: AgentCommandList, _ done: Int, _ size: NSSize) -> (below: Int, finished: Int) {
    let lines = max(1, Int((size.height + 0.5) / AgentCommandList.line))
    guard !list.command.isHidden else { return (0, min(done, lines)) }
    let words = NSTextStorage(string: list.text.string, attributes: list.text.typingAttributes)
    let manager = NSLayoutManager(), container = NSTextContainer(size: NSSize(width: max(1, size.width - AgentCommandList.lead - AgentCommandList.tail), height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    manager.delegate = list
    manager.addTextContainer(container)
    words.addLayoutManager(manager)
    manager.ensureLayout(for: container)
    let wants = max(1, Int((ceil(manager.usedRect(for: container).height) / AgentCommandList.line).rounded()))
    let finished = min(done, max(lines - wants, lines > 2 ? 1 : 0))
    return (wants - min(wants, lines - finished), finished)
  }

  /// What a finished command takes with its result, on one line.
  @MainActor private static func width(of command: AgentCommand) -> CGFloat {
    let line = command.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? command.text
    let result = (command.failed ? "failed" : "ok") + (command.time(at: command.ended!).map { "  " + WatchSession.span($0) } ?? "")
    return ceil((line as NSString).size(withAttributes: [.font: NSFont.code(10, .regular)]).width)
      + Study.width(result, .study(10, 500, tabular: true)) + AgentCommandList.lead + 12
  }
}
