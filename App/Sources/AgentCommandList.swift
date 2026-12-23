import AppKit

/// The command an agent runs, whole and scrollable, and the last ones it finished under it.
/// Everything comes from memory, and nothing here shows under Privacy mode.
@MainActor
final class AgentCommandList: NSView {
  static let line: CGFloat = 12.5
  static let font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
  let command = AgentRequestCard.Command(), text = NSTextView()
  private let face = AgentUsageCanvas()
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
    (style.minimumLineHeight, style.maximumLineHeight, style.lineBreakMode) = (Self.line, Self.line, .byCharWrapping)
    text.defaultParagraphStyle = style
    text.typingAttributes = [.font: Self.font, .foregroundColor: NSColor.study(0xEDEDEF), .paragraphStyle: style]
    text.setAccessibilityLabel("Running command")
    _ = text.layoutManager // the height comes from it, so it has to be there before the container is measured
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
    let time = next.map { WatchSession.span(now.timeIntervalSince($0.started)) } ?? ""
    let changed = next != running || done != finished
    guard changed || time != clock || more != others || top != activity else { return }
    if next?.id != running?.id || next?.text != running?.text {
      let words = next.map { $0.text + ($0.cut ? " …" : "") } ?? ""
      text.textStorage?.setAttributedString(NSAttributedString(string: words, attributes: text.typingAttributes))
      command.contentView.scroll(to: .zero)
    }
    (running, finished, clock, others, top) = (next, done, time, more, activity)
    isHidden = next == nil && done.isEmpty
    command.isHidden = next == nil
    describe()
    if changed { needsLayout = true }
  }

  private func describe() {
    let done = finished
    func time(_ c: AgentCommand) -> String { WatchSession.span(c.ended!.timeIntervalSince(c.started)) }
    let spoken = [running == nil ? nil : "Command runs for " + clock] + done.map { "\($0.failed ? "Failed" : "OK") after \(time($0)): \($0.text)" }
    face.describe("Commands", spoken.compactMap { $0 }.joined(separator: ". "))
    let others = others, clock = clock, runs = running != nil
    face.paint = { [weak self] rect in
      guard let self else { return }
      if runs {
        let words = others > 0 ? "\(clock) · \(others + 1) run" : clock
        NotchInk.text(words, 10.5, 550, NotchInk.mint, x: rect.width - 110, mid: Self.line / 2 + 0.5, width: 110, align: .right, tabular: true)
      }
      for (i, c) in done.enumerated() {
        let mid = foot + (CGFloat(i) + 0.5) * Self.line, fade = CGFloat([0.62, 0.5, 0.4][i])
        guard mid + 6 <= rect.height + 1 else { break }
        let words = (c.failed ? "failed" : "ok") + "  " + time(c), width = Study.width(words, .study(10, 500, tabular: true)) + 2
        NotchInk.text(words, 10, 500, c.failed ? NotchInk.red.withAlphaComponent(0.85) : .white.withAlphaComponent(fade),
                      x: rect.width - width, mid: mid, width: width, align: .right, tabular: true)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let line = c.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? c.text
        (line as NSString).draw(in: NSRect(x: 0, y: mid - 6.5, width: rect.width - width - 10, height: 13), withAttributes: [
          .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.white.withAlphaComponent(fade), .paragraphStyle: style])
      }
    }
  }

  /// Where the finished ones start.
  private var foot: CGFloat = 0

  override func layout() {
    super.layout()
    face.frame = bounds
    let room = bounds.width - 84
    // The container follows the text's own width.
    text.setFrameSize(NSSize(width: room, height: max(1, text.frame.height)))
    text.textContainer?.containerSize = NSSize(width: room, height: .greatestFiniteMagnitude)
    var height: CGFloat = 0
    if running != nil, let container = text.textContainer, let manager = text.layoutManager {
      manager.ensureLayout(for: container)
      height = ceil(manager.usedRect(for: container).height)
      let shown = min(height, max(Self.line, bounds.height - CGFloat(finished.count) * Self.line))
      command.frame = NSRect(x: 0, y: 0, width: room, height: shown)
      text.frame = NSRect(x: 0, y: 0, width: room, height: max(height, shown))
      height = shown
    }
    let next = running == nil ? top : height + (bounds.height - height > CGFloat(finished.count) * Self.line + 4 ? 4 : 0)
    if foot != next { foot = next; face.needsDisplay = true }
  }
}
