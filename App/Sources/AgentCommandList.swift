import AppKit

/// The command an agent runs, whole and scrollable, and the last ones it finished under it.
/// Everything comes from memory, and nothing here shows under Privacy mode.
@MainActor
final class AgentCommandList: NSView {
  static let line: CGFloat = 12.5
  static let font = NSFont.code(10.5, .medium)
  let command = AgentRequestCard.Command(), text = NSTextView()
  private let face = AgentUsageCanvas()
  /// Room for a program's logo in front of each command, and for the time behind the running one.
  static let lead: CGFloat = 15, tail: CGFloat = 84
  private var program: AgentProgram?, programs: [AgentProgram?] = []
  private var running: AgentCommand?
  private var finished: [AgentCommand] = []
  private var others = 0
  private var clock = ""
  /// Room kept free above, for a line of the page's own when no command runs.
  private var top: CGFloat = 0
  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    text.isEditable = false
    text.isSelectable = false
    text.drawsBackground = false
    text.font = Self.font
    text.textColor = .study(0xEDEDEF)
    text.textContainerInset = .zero
    text.textContainer?.lineFragmentPadding = 0
    text.isVerticallyResizable = true
    let style = NSMutableParagraphStyle()
    (style.minimumLineHeight, style.maximumLineHeight, style.lineBreakMode) = (Self.line, Self.line, .byWordWrapping)
    text.defaultParagraphStyle = style
    text.typingAttributes = [.font: Self.font, .foregroundColor: NSColor.study(0xEDEDEF), .paragraphStyle: style]
    text.setAccessibilityLabel("Running command")
    text.layoutManager?.delegate = self // the height comes from it, so it has to be there before the container is measured
    command.documentView = text
    command.drawsBackground = false
    command.hasVerticalScroller = true
    command.autohidesScrollers = true
    command.scrollerStyle = .overlay
    command.focusRingType = .exterior
    addSubview(face)
    addSubview(command)
  }
  required init?(coder: NSCoder) { nil }

  static func newest(_ all: [AgentCommand]) -> AgentCommand? { all.last { $0.ended == nil } }

  /// `activity` is drawn by the page above the finished ones when no command runs.
  func show(_ all: [AgentCommand], at now: Date, activity: CGFloat) {
    let next = Self.newest(all), done = Array(all.filter { $0.ended != nil }.sorted { $0.ended! < $1.ended! }.suffix(3).reversed())
    let more = max(0, all.count { $0.ended == nil } - 1)
    let time = next?.time(at: now).map(WatchSession.span) ?? ""
    let changed = next != running || done != finished
    guard changed || time != clock || more != others || top != activity else { return }
    if next?.id != running?.id || next?.text != running?.text {
      let words = next.map { $0.text + ($0.cut ? " …" : "") } ?? ""
      text.textStorage?.setAttributedString(NSAttributedString(string: words, attributes: text.typingAttributes))
      command.contentView.scroll(to: .zero)
    }
    if next?.text != running?.text { program = next.flatMap { AgentProgram($0.text) } }
    if done != finished { programs = done.map { AgentProgram($0.text) } }
    (running, finished, clock, others, top) = (next, done, time, more, activity)
    isHidden = next == nil && done.isEmpty
    command.isHidden = next == nil
    describe()
    if changed { needsLayout = true }
  }

  private func describe() {
    let done = finished
    func time(_ c: AgentCommand) -> String? { c.time(at: c.ended!).map(WatchSession.span) }
    let spoken = [running == nil ? nil : clock.isEmpty ? "Command runs" : "Command runs for " + clock]
      + done.map { ($0.failed ? "Failed" : "OK") + (time($0).map { " after " + $0 } ?? "") + ": " + $0.text }
    face.describe("Commands", spoken.compactMap { $0 }.joined(separator: ". "))
    let others = others, clock = clock, runs = running != nil, program = program, programs = programs
    /// A command without a logo of its own gets the terminal's sign.
    @MainActor func mark(_ program: AgentProgram?, mid: CGFloat, fade: CGFloat) {
      guard let c = NSGraphicsContext.current?.cgContext else { return }
      c.saveGState()
      c.setAlpha(fade)
      let box = NSRect(x: 0, y: mid - 5.25, width: 10.5, height: 10.5)
      if program?.draw(in: box) != true { StudyIcon.terminal.draw(in: box, color: AgentSessionLook.quiet) }
      c.restoreGState()
    }
    face.paint = { [weak self] rect in
      guard let self else { return }
      if runs {
        mark(program, mid: Self.line / 2 + 0.5, fade: 1)
        var words = [clock, others > 0 ? "\(others + 1) run" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        // A command that goes on below its room says so, in the second line when there is one.
        let below = unseen == 1 ? "1 more line" : "\(unseen) more lines"
        if unseen > 0, seen < 2 { words += (words.isEmpty ? "" : " · ") + below }
        NotchInk.text(words, 10.5, 550, AgentSessionLook.violet, x: rect.width - 110, mid: Self.line / 2 + 0.5, width: 110, align: .right, tabular: true)
        if unseen > 0, seen > 1 { NotchInk.text(below, 10, 500, NotchInk.orange, x: rect.width - Self.tail, mid: Self.line * 1.5, width: Self.tail, align: .right) }
      }
      for (i, c) in done.prefix(kept).enumerated() {
        let mid = foot + (CGFloat(i) + 0.5) * Self.line, fade = CGFloat([0.62, 0.5, 0.4][i])
        let words = (c.failed ? "failed" : "ok") + (time(c).map { "  " + $0 } ?? ""), width = Study.width(words, .study(10, 500, tabular: true)) + 2
        NotchInk.text(words, 10, 500, c.failed ? NotchInk.red.withAlphaComponent(0.85) : .white.withAlphaComponent(fade),
                      x: rect.width - width, mid: mid, width: width, align: .right, tabular: true)
        mark(programs.indices.contains(i) ? programs[i] : nil, mid: mid, fade: fade + 0.25)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let line = c.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? c.text
        (line as NSString).draw(in: NSRect(x: Self.lead, y: mid - 6.5, width: rect.width - Self.lead - width - 10, height: 13), withAttributes: [
          .font: NSFont.code(10, .regular), .foregroundColor: NSColor.white.withAlphaComponent(fade), .paragraphStyle: style])
      }
    }
  }

  /// Where the finished ones start, and how many have room.
  private var foot: CGFloat = 0, kept = 0
  /// Lines of the running command in sight, and those below.
  private(set) var seen = 0, unseen = 0

  override func layout() {
    super.layout()
    face.frame = bounds
    let room = bounds.width - Self.lead - Self.tail
    // The container follows the text's own width.
    text.setFrameSize(NSSize(width: room, height: max(1, text.frame.height)))
    text.textContainer?.containerSize = NSSize(width: room, height: .greatestFiniteMagnitude)
    let lines = max(1, Int((bounds.height + 0.5) / Self.line)), was = (foot, kept, seen, unseen)
    if running != nil, let container = text.textContainer, let manager = text.layoutManager {
      manager.ensureLayout(for: container)
      let height = ceil(manager.usedRect(for: container).height), wants = max(1, Int((height / Self.line).rounded()))
      // The running one comes first. One that is longer than its room still leaves the last finished one in sight.
      kept = min(finished.count, max(lines - wants, lines > 2 ? 1 : 0))
      seen = min(wants, lines - kept)
      unseen = wants - seen
      command.frame = NSRect(x: Self.lead, y: 0, width: room, height: CGFloat(seen) * Self.line)
      text.frame = NSRect(x: 0, y: 0, width: room, height: max(height, command.frame.height))
      foot = command.frame.height + (bounds.height - CGFloat(seen + kept) * Self.line > 4 ? 4 : 0)
    } else {
      (seen, unseen, foot) = (0, 0, top)
      kept = min(finished.count, max(0, Int((bounds.height + 0.5 - top) / Self.line)))
    }
    if was != (foot, kept, seen, unseen) { face.needsDisplay = true }
  }
}

extension AgentCommandList: @preconcurrency NSLayoutManagerDelegate {
  /// A line ends at a space, not after a slash, so a path stays whole when it fits.
  func layoutManager(_ layoutManager: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt index: Int) -> Bool {
    guard index > 0, let string = layoutManager.textStorage?.mutableString, index <= string.length else { return true }
    return UnicodeScalar(string.character(at: index - 1)).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
  }
}
