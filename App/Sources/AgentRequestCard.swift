import AppKit

/// A permission request, over the whole body of the Sessions page.
@MainActor
final class AgentRequestCard: NSView {
  /// The whole command. The arrow and page keys scroll it.
  final class Command: NSScrollView {
    override var acceptsFirstResponder: Bool { overflows }
    override var canBecomeKeyView: Bool { overflows && !isHiddenOrHasHiddenAncestor }
    var overflows: Bool { (documentView?.frame.height ?? 0) > contentSize.height + 0.5 }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
    override func keyDown(with event: NSEvent) {
      let page = contentSize.height - 16, steps: [UInt16: CGFloat] = [125: 16, 126: -16, 121: page, 116: -page]
      guard let step = steps[event.keyCode], let document = documentView else { super.keyDown(with: event); return }
      let y = min(max(0, contentView.bounds.minY + step), max(0, document.frame.height - contentSize.height))
      contentView.scroll(to: NSPoint(x: 0, y: y))
      reflectScrolledClipView(contentView)
    }
  }

  private let hub: OrbitWorkspace
  private(set) var item: AgentRequestDesk.Item?
  private(set) var buttons: AgentRequestButtons?
  let command = Command()
  let text = NSTextView()
  let clock = Study.label("", 11, 500, .study(0xADADB4), tabular: true)
  private let face = AgentUsageCanvas(), note = AgentUsageCanvas(), rule = AgentUsageCanvas(), dial = NSImageView()
  var open: ((UUID) -> Void)?
  var connect: ((String) -> Void)?
  override var isFlipped: Bool { true }

  init(hub: OrbitWorkspace) {
    self.hub = hub
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = UsageInk.card.cgColor
    layer?.borderColor = AgentHeat.rim.cgColor
    layer?.borderWidth = 0.75
    layer?.cornerRadius = 18
    layer?.cornerCurve = .continuous
    layer?.borderWidth = 1
    layer?.borderColor = NotchInk.orange.withAlphaComponent(0.55).cgColor
    isHidden = true
    text.isEditable = false
    text.isSelectable = false
    text.drawsBackground = false
    text.font = .code(12, .regular)
    text.textColor = .study(0xEDEDEF)
    text.textContainerInset = NSSize(width: 12, height: 12)
    text.textContainer?.lineFragmentPadding = 0
    text.isVerticallyResizable = true
    text.autoresizingMask = [.width]
    command.documentView = text
    command.drawsBackground = false
    command.hasVerticalScroller = true
    command.autohidesScrollers = true
    command.scrollerStyle = .overlay
    command.focusRingType = .exterior
    clock.alignment = .right
    dial.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: 9.5, weight: .medium).applying(.init(paletteColors: [.study(0xADADB4)])))
    dial.setAccessibilityElement(false)
    for view in [face, command, note, rule, clock, dial] as [NSView] { addSubview(view) }
  }
  required init?(coder: NSCoder) { nil }

  /// Follows the request. Nil hides the card.
  func show(_ next: AgentRequestDesk.Item?) {
    let entering = isHidden && next != nil
    isHidden = next == nil
    if let next { tickClock(next) }
    guard next != item || entering else { return }
    if !entering, let next, let old = item, next.asksTheSame(as: old) {
      item = next
      drawFace(next)
      return
    }
    item = next
    for b in all { b.removeFromSuperview() }
    buttons?.end()
    buttons = nil
    guard let next else { text.string = ""; return }
    let made = AgentRequestButtons(next, hub: hub, open: { [weak self] in self?.open?($0) }, connect: { [weak self] in self?.connect?($0) })
    buttons = made
    made.allow.onFill = NotchInk.mint
    made.allow.textColor = .study(0x0B2A1C)
    for b in all { addSubview(b) }
    draw(next)
    needsLayout = true
    layoutSubtreeIfNeeded()
    if entering, window != nil, !OrbitMotion.reduceMotion { enterNotch() }
  }

  private var all: [StudyButton] { buttons.map { [$0.deny, $0.always, $0.allow, $0.show, $0.open, $0.connect] } ?? [] }

  private func tickClock(_ item: AgentRequestDesk.Item) {
    let seconds = hub.desk.now().timeIntervalSince(item.request.asked)
    let next = (item.count > 1 ? "1 of \(item.count) · " : "") + WatchSession.span(seconds)
    if clock.stringValue != next {
      clock.stringValue = next
      placeDial()
      clock.setAccessibilityLabel((item.count > 1 ? "Request 1 of \(item.count), a" : "A") + "sked \(WatchSession.span(seconds)) ago")
    }
  }

  private func draw(_ item: AgentRequestDesk.Item) {
    let request = item.request, covered = item.covered
    drawFace(item)
    command.isHidden = covered || item.hint != nil
    text.string = covered ? "" : request.body.visible
    text.setAccessibilityLabel(request.kind == .command ? "Command" : request.kind == .edit ? "File" : "Request")
    describeNote(item)
  }

  /// What asks and who, the only place that says the title. The clock says how many wait.
  private func drawFace(_ item: AgentRequestDesk.Item) {
    let request = item.request, covered = item.covered
    let hint = item.hint
    let title = hint.map { $0.asks.prefix(1).uppercased() + $0.asks.dropFirst() } ?? (covered ? "Requires approval" : request.question)
    let place = [request.provider, hint.map { $0.about == request.provider ? nil : $0.about } ?? item.who].compactMap { $0 }.joined(separator: " · ")
    face.describe(title, [place, hint?.said, hint?.explanation].compactMap { $0 }.joined(separator: ". "))
    face.paint = { [weak self] rect in
      UsageInk.box(NSRect(x: 14.5, y: 15.5, width: 30, height: 30), NotchInk.orange.withAlphaComponent(0.24), 15)
      NSImage.hand(14, NotchInk.orange)?.draw(in: NSRect(x: 22, y: 22.5, width: 15, height: 16), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
      NotchInk.text(title, 13.75, 600, .white, x: 55, mid: 22.5, width: rect.width - 170)
      NotchInk.text(place, 11, 450, .study(0xADADB4), x: 55, mid: 39.5, width: rect.width - 170, cut: .byTruncatingMiddle)
      let box = NSRect(x: 15, y: 59, width: rect.width - 30, height: covered || hint != nil ? 161 : 139 - (self?.ruleHeight ?? 0) - (self?.noteHeight ?? 20) + 20)
      UsageInk.box(box, UsageInk.well, 12)
      if let hint {
        let style = NSMutableParagraphStyle()
        (style.alignment, style.lineSpacing) = (.center, 3)
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        @MainActor func text(_ words: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, _ width: CGFloat) -> (NSAttributedString, NSSize) {
          let text = NSAttributedString(string: words, attributes: [.font: NSFont.study(size, weight), .foregroundColor: color, .kern: -0.16, .paragraphStyle: style])
          return (text, NSSize(width: width, height: min(60, ceil(text.boundingRect(with: NSSize(width: width, height: 60), options: options).height))))
        }
        // What is known about it, then what Orbit can do about it.
        let lines = [hint.said.map { text($0, 14, 600, .white, box.width - 60) }, text(hint.explanation, 12.5, 500, .study(0xC9C9CF), 300)].compactMap { $0 }
        var y = box.midY - (lines.reduce(CGFloat(lines.count - 1) * 9) { $0 + $1.1.height }) / 2
        for (words, size) in lines {
          words.draw(with: NSRect(origin: NSPoint(x: box.midX - size.width / 2, y: y), size: size), options: options)
          y += size.height + 9
        }
      }
      if covered {
        NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)?
          .withSymbolConfiguration(.init(pointSize: 15, weight: .medium).applying(.init(paletteColors: [.study(0xADADB4)])))?
          .drawCentered(at: NSPoint(x: box.midX, y: box.minY + 51))
        NotchInk.text("Privacy mode", 12, 500, .study(0xADADB4), x: box.minX, mid: box.minY + 77, width: box.width, align: .center)
      }
    }
  }

  /// How tall the note is: what Orbit has to say about a request wraps instead of losing its end.
  private var noteHeight: CGFloat = 20
  /// False when even its four lines don't hold all of it. Then it ends in an ellipsis, and the tooltip has the rest.
  private(set) var noteFits = true
  static let noteLines: CGFloat = 14
  private static let moreRoom: CGFloat = 132

  static func noteText(_ words: String, strong: Bool) -> NSAttributedString {
    let style = NSMutableParagraphStyle()
    (style.minimumLineHeight, style.maximumLineHeight) = (noteLines, noteLines)
    return NSAttributedString(string: words, attributes: [.font: NSFont.study(11, strong ? 550 : 450), .kern: -0.16, .paragraphStyle: style,
                                                          .foregroundColor: strong ? NSColor.white : .study(0xB4B4BB)])
  }
  private func measureNote(_ item: AgentRequestDesk.Item) {
    let words = noteWords(item), text = Self.noteText(words, strong: isStrong(item)), width = bounds.width - 32
    (noteHeight, noteFits) = (20, true)
    guard !words.isEmpty, text.size().width > width - Self.moreRoom else { return }
    let needs = ceil(text.boundingRect(with: NSSize(width: width - Self.moreRoom, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height)
    // The command keeps at least two lines, and scrolls.
    let room = min(4 * Self.noteLines, 139 - ruleHeight - 52 + 14)
    noteHeight = min(needs, floor(room / Self.noteLines) * Self.noteLines) + 6
    noteFits = needs <= noteHeight - 6
  }

  private func isStrong(_ item: AgentRequestDesk.Item) -> Bool { item.phase != .asks || item.request.answers.isEmpty }
  private func noteWords(_ item: AgentRequestDesk.Item) -> String {
    let request = item.request
    return switch item.phase {
    case _ where item.hint != nil: ""
    case .sent: "Sent"
    case .failed: "Not sent. Answer in \(request.provider)."
    // The reason comes with it, when Orbit has one.
    case .asks where request.answers.isEmpty: (["Answer this in \(request.provider)."] + [item.covered ? nil : request.note?.visible].compactMap { $0 }).joined(separator: " ")
    case .asks: item.covered ? "" : request.note?.visible ?? ""
    }
  }

  private func describeNote(_ item: AgentRequestDesk.Item) {
    let words = noteWords(item)
    let more = !item.covered && command.overflows ? "Scroll to see all of it" : nil
    let strong = isStrong(item), lines = noteHeight > 20 ? Self.noteText(words, strong: strong) : nil
    note.isHidden = words.isEmpty && more == nil
    note.describe(words, more ?? "")
    note.setAccessibilityRole(.staticText)
    note.toolTip = words
    note.paint = { rect in
      let right = more.map { Study.width($0, .study(11, 500)) + 8 } ?? 0
      if let lines {
        lines.draw(with: NSRect(x: 0, y: 3, width: rect.width - Self.moreRoom, height: rect.height - 6), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        if let more { NotchInk.text(more, 11, 500, NotchInk.orange, x: rect.width - right, mid: 3 + Self.noteLines / 2, width: right, align: .right) }
        return
      }
      NotchInk.text(words, 11, strong ? 550 : 450, strong ? .white : .study(0xB4B4BB), x: 0, mid: rect.midY, width: rect.width - right - 4)
      if let more { NotchInk.text(more, 11, 500, NotchInk.orange, x: rect.width - right, mid: rect.midY, width: right, align: .right) }
    }
  }

  /// What Always would allow and how far it reaches, whole and in the source's own words, before anybody can press it.
  private var ruleHeight: CGFloat = 0
  private static let ruleRoom: CGFloat = 76

  private func placeRule() {
    var text: NSAttributedString?
    if let item, !item.covered, item.hint == nil, let b = buttons, !b.always.isHidden, let words = item.request.always?.visible {
      let line = NSMutableAttributedString(string: "Always allows: ", attributes: [.font: NSFont.study(11, 600), .foregroundColor: NSColor.white])
      line.append(NSAttributedString(string: words, attributes: [.font: NSFont.study(11, 450), .foregroundColor: NSColor.study(0xC8C8CE)]))
      let height = ceil(line.boundingRect(with: NSSize(width: bounds.width - 32, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height)
      // A rule that can't be read whole can't be agreed to.
      if height <= Self.ruleRoom { (text, ruleHeight) = (line, height + 3) } else { b.always.isHidden = true }
    }
    if text == nil { ruleHeight = 0 }
    rule.isHidden = text == nil
    rule.describe(text?.string ?? "", "")
    rule.setAccessibilityRole(.staticText)
    rule.paint = { rect in text?.draw(with: rect, options: [.usesLineFragmentOrigin]) }
    face.needsDisplay = true
  }

  /// Left of the time, which grows to the left.
  private func placeDial() {
    let width = Study.width(clock.stringValue, .study(11, 500, tabular: true))
    dial.frame = NSRect(x: bounds.width - 15 - ceil(width) - 20, y: 25, width: 12, height: 12)
  }

  override func layout() {
    super.layout()
    let w = bounds.width, foot = bounds.height - 45
    face.frame = bounds
    clock.frame = NSRect(x: w - 133, y: 23.5, width: 120, height: 16)
    placeDial()
    placeRule()
    if let item, let b = buttons, bounds.width > 320 { // not yet in its place before that
      measureNote(item)
      // Allow stands only where all that is said about the request can be read. The rule of Always gives way first.
      if !noteFits, ruleHeight > 0 {
        b.always.isHidden = true
        placeRule()
        measureNote(item)
      }
      if !noteFits, !b.allow.isHidden {
        (b.allow.isHidden, b.always.isHidden, b.open.isHidden) = (true, true, false)
      }
    }
    let extra = noteHeight - 20
    command.frame = NSRect(x: 15, y: 59, width: w - 30, height: 139 - ruleHeight - extra)
    text.textContainer?.containerSize = NSSize(width: command.contentSize.width - 24, height: .greatestFiniteMagnitude)
    if let container = text.textContainer, let manager = text.layoutManager {
      manager.ensureLayout(for: container)
      text.frame = NSRect(x: 0, y: 0, width: command.contentSize.width,
                          height: max(command.contentSize.height, ceil(manager.usedRect(for: container).height) + 24))
    }
    note.frame = NSRect(x: 16, y: 206 - ruleHeight - extra, width: w - 32, height: noteHeight)
    // Without a description the rule takes its place, clear of the buttons.
    rule.frame = NSRect(x: 16, y: 225 - ruleHeight, width: w - 32, height: ruleHeight)
    if let item { describeNote(item) }
    guard let b = buttons else { return }
    b.show.frame = NSRect(x: (w - 121) / 2, y: 155, width: 121, height: 26)
    b.connect.frame = NSRect(x: w - 231, y: foot, width: 216, height: 31)
    b.open.frame = b.connect.isHidden ? b.connect.frame : NSRect(x: 15, y: foot, width: 129, height: 31)
    // Each keeps its own place, so none moves under the pointer when another goes.
    b.deny.frame = NSRect(x: 15, y: foot, width: 129, height: 31)
    b.always.frame = NSRect(x: 153, y: foot, width: 129, height: 31)
    b.allow.frame = NSRect(x: w - 231, y: foot, width: 216, height: 31)
  }
}

extension NSImage {
  /// The raised hand of a request.
  @MainActor static func hand(_ size: CGFloat, _ color: NSColor) -> NSImage? {
    guard let hand = NSImage(systemSymbolName: "hand.raised.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(.init(pointSize: size, weight: .medium).applying(.init(paletteColors: [color]))) else { return nil }
    // Its thumb on the left.
    return NSImage(size: hand.size, flipped: false) { rect in
      NSGraphicsContext.current?.cgContext.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: rect.width, ty: 0))
      hand.draw(in: rect)
      return true
    }
  }
  @MainActor func drawCentered(at point: NSPoint) {
    draw(in: NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
  }
}
