import AppKit
import ClipCore

/// One destination of the notch. Its content decides how tall the shape is.
@MainActor
protocol NotchPage: NSView {
  func height(for width: CGFloat) -> CGFloat
  /// The data changed: rebuild what is shown.
  func refresh()
  /// Progress or the clock moved: update labels in place, so no pressed control is replaced.
  func tick()
}

@MainActor
enum NotchInk {
  static let quiet = NSColor.study(0xA5A5AC), red = NSColor.study(0xFF857B), mint = NSColor.study(0x62DFB1), orange = NSColor.study(0xFFAB76)
  static let rule = NSColor.study(0x29292C)

  @discardableResult
  static func text(_ value: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, x: CGFloat, mid: CGFloat, width: CGFloat,
                   align: NSTextAlignment = .natural, kern: CGFloat = -0.16, tabular: Bool = false, cut: NSLineBreakMode = .byTruncatingTail) -> CGFloat {
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = cut
    style.alignment = align
    let string = NSAttributedString(string: value, attributes: [
      .font: NSFont.study(size, weight, tabular: tabular), .foregroundColor: color, .kern: kern, .paragraphStyle: style])
    let s = string.size()
    string.draw(in: NSRect(x: x, y: (mid - s.height / 2).rounded(), width: max(0, width), height: ceil(s.height)))
    return ceil(s.width)
  }

  /// A progress ring with the study's 5 pt band: filled to the percentage, or a play or check mark.
  static func ring(_ session: WatchSession?, in rect: NSRect) {
    let path = NSBezierPath(ovalIn: rect.insetBy(dx: 2.5, dy: 2.5))
    path.lineWidth = 5
    let tint = session?.state == .attention ? orange : session?.state == .failure ? red : mint
    tint.mixed(0.82, with: .black).setStroke()
    path.stroke()
    let done = session?.state == .success, part = done ? 1 : CGFloat(session?.percent ?? 0) / 100
    if part > 0 {
      let arc = NSBezierPath()
      arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2 - 2.5, startAngle: -90, endAngle: -90 + 360 * part)
      arc.lineWidth = 5
      tint.setStroke()
      arc.stroke()
    }
    if let percent = session?.percent, session?.finished == nil {
      text("\(percent)%", 16, 550, tint, x: rect.minX, mid: rect.midY, width: rect.width, align: .center, tabular: true)
    } else if session?.state != .running || session?.logo?.draw(in: rect.insetBy(dx: 15, dy: 15), light: false) != true {
      let glyph: StudyIcon = session == nil ? .play : done ? .check : session?.state == .failure ? .close : session?.state == .attention ? .shield
        : session?.state == .paused ? .pause : session?.finished != nil ? .check : .pulse
      glyph.draw(in: CGRect(x: rect.midX - 10.5, y: rect.midY - 10.5, width: 21, height: 21), color: tint)
    }
  }
}

/// A transparent button over drawn content: a real control for clicks, keys and VoiceOver.
final class NotchHit: NSButton {
  var run: (() -> Void)?
  var paint: ((NSRect, Bool) -> Void)? { didSet { needsDisplay = true } }
  private(set) var hovering = false
  var onHover: ((Bool) -> Void)?
  var radius: CGFloat = 9

  init(_ label: String, paint: ((NSRect, Bool) -> Void)? = nil, run: @escaping () -> Void) {
    self.run = run
    self.paint = paint
    super.init(frame: .zero)
    title = ""
    isBordered = false
    setButtonType(.momentaryChange)
    target = self
    action = #selector(press)
    wantsLayer = true
    setAccessibilityLabel(label)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }
  @objc private func press() { run?() }
  /// How many clicks the press in progress is part of; 1 for a key or VoiceOver.
  private(set) var clicks = 1
  /// Set where a press can also become a drag. It then runs to the end of that drag.
  var drag: ((NSEvent) -> Void)?
  /// A drag can also begin up or down. In a row that is sorted by dragging it only begins sideways.
  var dragsAnyWay = false
  /// A click here gives its panel the keyboard.
  var takesKeyboard = false
  override var needsPanelToBecomeKey: Bool { takesKeyboard }

  /// A white ring in place of the system's, whose accent colour can be too dim on the notch's black.
  var hasClearRing = false { didSet { focusRingType = hasClearRing ? .none : .default } }
  var ringGap: CGFloat = 2.5
  private var ring: CALayer?
  private var isFocused = false { didSet { showRing() } }
  override func becomeFirstResponder() -> Bool { isFocused = super.becomeFirstResponder(); return isFocused }
  override func resignFirstResponder() -> Bool {
    guard super.resignFirstResponder() else { return false }
    isFocused = false
    return true
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NotificationCenter.default
    for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
      center.removeObserver(self, name: name, object: nil)
      if hasClearRing, let window { center.addObserver(self, selector: #selector(showRing), name: name, object: window) }
    }
  }
  @objc private func showRing() {
    guard hasClearRing, isFocused, window?.isKeyWindow == true else { ring?.removeFromSuperlayer(); ring = nil; return }
    guard ring == nil else { return }
    let ring = CALayer()
    ring.cornerRadius = radius + ringGap
    ring.borderWidth = 2.5
    ring.borderColor = .white
    layer?.addSublayer(ring)
    self.ring = ring
    placeRing()
  }
  private func placeRing() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ring?.frame = bounds.insetBy(dx: -ringGap, dy: -ringGap)
    CATransaction.commit()
  }
  override func layout() { super.layout(); placeRing() }
  /// The keyboard is visibly here (probes).
  var showsRing: Bool { ring != nil }

  override func mouseDown(with event: NSEvent) {
    clicks = event.clickCount
    defer { clicks = 1 }
    guard let drag else { super.mouseDown(with: event); return }
    let start = event.locationInWindow
    while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
      if next.type == .leftMouseUp {
        if bounds.contains(convert(next.locationInWindow, from: nil)) { run?() }
        return
      }
      let x = next.locationInWindow.x - start.x, y = next.locationInWindow.y - start.y
      if (dragsAnyWay ? hypot(x, y) : abs(x)) > 4 { drag(event); return }
    }
  }
  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true; onHover?(true) }
  override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true; onHover?(false) }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill() }
  override var focusRingMaskBounds: NSRect { bounds }
  override func draw(_ dirtyRect: NSRect) { paint?(bounds, hovering) }
}

// MARK: - Workspace

@MainActor
final class NotchHomePage: NSView, NotchPage {
  private let hub = OrbitWorkspace.shared
  private let store: ClipStore
  private let thumbs = ClipThumbs()
  var editing = false
  var go: ((WorkspaceNotch.Destination) -> Void)?
  var pickDay: ((Date) -> Void)?
  var paste: ((ItemID) -> Void)?
  var onResize: (() -> Void)?
  private var recent: [ItemSummary] = []
  private var onShelf: [FolderPrint] = []
  private var job: Task<Void, Never>?
  private var ringView: NotchHit?
  private var agentLine: NotchHit?
  /// A clip got the rest of its copy, so the same clips can look different.
  private var isStale = false
  override var isFlipped: Bool { true }

  init(store: ClipStore) {
    self.store = store
    super.init(frame: .zero)
    wantsLayer = true
    thumbs.store = store
    NotificationCenter.default.addObserver(self, selector: #selector(clipsCompleted), name: OrbitWorkspace.clipsCompleted, object: nil)
  }
  @objc private func clipsCompleted() {
    isStale = true
    if window != nil { refresh() }
  }
  required init?(coder: NSCoder) { nil }
  override func viewWillMove(toWindow newWindow: NSWindow?) { if newWindow == nil { job?.cancel(); thumbs.clear() } }

  private var order: [WorkspaceWidget] {
    let saved = hub.data.widgetOrder ?? []
    return saved.count == 4 && Set(saved).count == 4 ? saved : WorkspaceWidget.allCases
  }
  private func wide(_ width: CGFloat) -> Bool { width > 850 }
  func height(for width: CGFloat) -> CGFloat { wide(width) ? (editing ? 199 : 195) : 390 }

  /// Widths from the study's flex: a fixed 46 pt of padding each, the rest shared 0.95 / 1.1 / 1 / 1.
  private func columns(_ width: CGFloat) -> [NSRect] {
    let order = self.order
    guard wide(width) else {
      let half = (width - 12) / 2
      return order.indices.map { NSRect(x: 6 + CGFloat($0 % 2) * half, y: 13 + CGFloat($0 / 2) * 181, width: half, height: 157) }
    }
    func grow(_ w: WorkspaceWidget) -> CGFloat { w == .calendar ? 0.95 : w == .clipboard ? 1.1 : 1 }
    let unit = (width - 12 - 46 * 4) / 4.05
    var x: CGFloat = 6
    return order.map { widget in
      defer { x += 46 + grow(widget) * unit }
      return NSRect(x: x, y: 13, width: 46 + grow(widget) * unit, height: editing ? 161 : 157)
    }
  }

  func refresh() {
    let store = self.store, ids = Array((hub.data.current?.ids ?? []).suffix(3))
    rebuild()
    job?.cancel()
    job = Task { [weak self] in
      let (recent, shelf) = await Task.detached(priority: .userInitiated) {
        let recent = (try? store.libraryPage(limit: 3).items) ?? []
        let shelf = ids.compactMap { try? store.summary(ItemID($0)) }.map { FolderPrint(id: $0.id, title: String($0.title.prefix(120)), category: .classify($0)) }
        return (recent, shelf)
      }.value
      guard !Task.isCancelled, let self else { return }
      guard isStale || recent.map(\.id) != self.recent.map(\.id) || shelf.map(\.id) != onShelf.map(\.id) else { return }
      self.recent = recent
      onShelf = shelf
      if isStale { thumbs.clear() }
      isStale = false
      rebuild()
    }
  }
  func tick() { ringView?.needsDisplay = true; agentLine?.needsDisplay = true }
  override func layout() { super.layout(); if subviews.isEmpty { rebuild() } }

  private func rebuild() {
    subviews.forEach { $0.removeFromSuperview() }
    ringView = nil
    agentLine = nil
    guard bounds.width > 0 else { return }
    for (i, frame) in columns(bounds.width).enumerated() {
      let widget = order[i], inner = NSRect(x: frame.minX + 23, y: frame.minY, width: frame.width - 46, height: frame.height)
      if i > 0, wide(bounds.width) || i % 2 == 1 {
        let rule = StudyGhostBox(fill: NotchInk.rule)
        rule.frame = NSRect(x: frame.minX, y: frame.minY, width: 1, height: frame.height)
        addSubview(rule)
      }
      let target: WorkspaceNotch.Destination, glyph: StudyIcon
      switch widget {
      case .calendar: (target, glyph) = (.tool(.calendar), .date)
      case .clipboard: (target, glyph) = (.clipboard, .clips)
      case .shelf: (target, glyph) = (.tool(.shelves), .shelf)
      case .agents: (target, glyph) = (.tool(.agents), .agents)
      }
      var top = inner.minY
      if editing {
        for step in [-1, 1] {
          let arrow = StudyButton("", glyph: step < 0 ? .left : .right, look: .notchCircle, palette: .night) { [weak self] in self?.move(widget, by: step) }
          arrow.glyphSide = 15
          arrow.setAccessibilityLabel("Move \(widget.rawValue) " + (step < 0 ? "left" : "right"))
          arrow.frame = NSRect(x: step < 0 ? inner.minX : inner.maxX - 28, y: top + 1, width: 28, height: 28)
          addSubview(arrow)
        }
        let name = Study.label(widget.rawValue, 14, 600, .white)
        name.alignment = .center
        Study.set(name, widget.rawValue, 14, 600, .white)
        Study.place(name, x: inner.minX + 32, midY: top + 15, width: inner.width - 64)
        addSubview(name)
        top += 4
      } else {
        let title = NotchHit("Open \(widget.rawValue)", paint: { rect, hot in
          let ink: NSColor = hot ? .study(0x78BDFF) : .white
          glyph.draw(in: CGRect(x: 0, y: rect.midY - 8.5, width: 17, height: 17), color: ink)
          NotchInk.text(widget.rawValue, 14, 550, ink, x: 27, mid: rect.midY, width: rect.width - 50)
          StudyIcon.right.draw(in: CGRect(x: rect.width - 13, y: rect.midY - 6.5, width: 13, height: 13), color: hot ? ink : NotchInk.quiet)
        }) { [weak self] in self?.go?(target) }
        title.frame = NSRect(x: inner.minX, y: top, width: inner.width, height: 24)
        addSubview(title)
      }
      let body = NSRect(x: inner.minX, y: top + 38, width: inner.width, height: 119)
      switch widget {
      case .calendar: calendar(body)
      case .clipboard: clipboard(body)
      case .shelf: shelf(body)
      case .agents: agents(body)
      }
    }
  }

  /// Reorders at once and is kept for next time.
  private func move(_ widget: WorkspaceWidget, by step: Int) {
    var next = order
    guard let i = next.firstIndex(of: widget) else { return }
    next.remove(at: i)
    next.insert(widget, at: (i + step + 4) % 4)
    hub.update { $0.widgetOrder = next }
    rebuild()
  }

  private func calendar(_ r: NSRect) {
    let now = Date()
    var cal = Calendar.autoupdatingCurrent
    cal.firstWeekday = 2
    let face = NotchDrawing { rect in
      let number = now.formatted(.dateTime.day()), width = Study.width(number, .study(48, 500), kern: -2)
      NotchInk.text(number, 48, 500, .white, x: 0, mid: 24, width: width + 6, kern: -2)
      NotchInk.text(now.formatted(.dateTime.weekday(.wide)), 14, 600, NotchInk.red, x: width + 9, mid: 15.5, width: rect.width - width - 9)
      NotchInk.text(now.formatted(.dateTime.month(.wide)), 14, 400, NotchInk.quiet, x: width + 9, mid: 34.5, width: rect.width - width - 9)
    }
    face.frame = NSRect(x: r.minX, y: r.minY, width: r.width, height: 50)
    face.setAccessibilityElement(true)
    face.setAccessibilityRole(.staticText)
    face.setAccessibilityLabel(now.formatted(date: .complete, time: .omitted))
    addSubview(face)
    let start = cal.dateInterval(of: .weekOfYear, for: now)?.start ?? now, cell = (r.width - 18) / 7
    let names = cal.veryShortStandaloneWeekdaySymbols
    for i in 0..<7 {
      guard let day = cal.date(byAdding: .day, value: i, to: start) else { continue }
      let x = r.minX + CGFloat(i) * (cell + 3), name = Study.label("", 11, 400, .study(0x93939C))
      name.alignment = .center
      Study.set(name, names[(i + 1) % 7], 11, 400, .study(0x93939C))
      Study.place(name, x: x, midY: r.minY + 83.5, width: cell)
      addSubview(name)
      let button = DayButton(day, number: cal.component(.day, from: day), chosen: cal.isDateInToday(day), today: cal.isDateInToday(day), marked: false,
                             ink: .white, red: NotchInk.red, hover: .white.withAlphaComponent(0.09))
      button.run = { [weak self] in self?.pickDay?(day) }
      button.frame = NSRect(x: x + (cell - 27) / 2, y: r.minY + 92, width: 27, height: 27)
      addSubview(button)
    }
  }

  private func clipboard(_ r: NSRect) {
    if recent.isEmpty {
      let note = Study.label("Nothing copied yet", 14, 400, NotchInk.quiet)
      Study.place(note, x: r.minX - 2, midY: r.minY + 16, width: r.width)
      addSubview(note)
    }
    for (i, item) in recent.enumerated() {
      let category = LibraryCategory.classify(item), title = String(item.title.prefix(160)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
      let row = NotchHit("Paste " + (category == .images ? "image clip" : "text clip"), paint: { rect, hot in
        if hot { NSColor.white.withAlphaComponent(0.09).setFill(); NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill() }
        NotchBadge.draw(category, in: NSRect(x: 0, y: 2, width: 29, height: 29))
        NotchInk.text(title, 14, 400, .white, x: 39, mid: rect.midY, width: rect.width - 41)
      }) { [weak self] in self?.paste?(item.id) }
      row.setAccessibilityValue(title)
      row.frame = NSRect(x: r.minX, y: r.minY + CGFloat(i) * 42, width: r.width, height: 33)
      addSubview(row)
    }
  }

  private func shelf(_ r: NSRect) {
    let pile = NotchPile(onShelf, thumbs: thumbs)
    let open = NotchHit("Open Shelf, \(hub.data.current?.ids.count ?? 0) items") { [weak self] in self?.go?(.tool(.shelves)) }
    open.onHover = { [weak pile] in pile?.setFanned($0) }
    pile.frame = NSRect(x: r.minX, y: r.minY, width: r.width, height: 90)
    open.frame = pile.frame
    addSubview(pile)
    addSubview(open)
    let n = hub.data.current?.ids.count ?? 0, count = Study.label("", 12, 400, NotchInk.quiet)
    count.alignment = .center
    Study.set(count, n == 0 ? "Empty shelf" : "\(n.formatted(.number)) \(n == 1 ? "item" : "items")", 12, 400, NotchInk.quiet)
    Study.place(count, x: r.minX, midY: r.minY + 111, width: r.width)
    addSubview(count)
  }

  private func agents(_ r: NSRect) {
    let hub = self.hub
    func shown() -> WatchSession? { hub.data.featured ?? hub.data.sessions.first }
    let ring = NotchHit("Open Watch", paint: { rect, hot in
      let session = shown()
      NotchInk.ring(session, in: NSRect(x: 0, y: 0, width: 63, height: 63))
      NotchInk.text(session?.app ?? "Nothing running", 14, 600, hot ? .study(0x78BDFF) : .white, x: 73, mid: 22, width: rect.width - 73)
      let note = session.map { $0.percent != nil && $0.finished == nil || $0.state == .attention ? $0.shown : [$0.shown, hub.time($0)].filter { !$0.isEmpty }.joined(separator: " · ") }
      NotchInk.text(note ?? "Start a timer in the Library", 12, 400, NotchInk.quiet, x: 73, mid: 44, width: rect.width - 73)
    }) { [weak self] in self?.go?(.tool(.activity)) }
    ring.frame = NSRect(x: r.minX, y: r.minY, width: r.width, height: 63)
    addSubview(ring)
    ringView = ring
    let line = NotchHit("Open Agents", paint: { rect, hot in
      let agent = hub.data.sessions.first { $0.agent != nil && $0.state == .attention } ?? hub.data.sessions.first { $0.agent != nil }
      if agent?.logo?.draw(in: NSRect(x: 0, y: rect.midY - 7, width: 14, height: 14), light: false) != true {
        StudyIcon.burst.draw(in: CGRect(x: 0, y: rect.midY - 6, width: 12, height: 12), color: NotchInk.orange)
      }
      NotchInk.text(agent?.agent ?? "Agents", 14, 400, hot ? .study(0x78BDFF) : .white, x: 21, mid: rect.midY, width: rect.width - 110)
      NotchInk.text(agent?.shown ?? "None running", 12, 400, agent?.state == .attention ? NotchInk.orange : NotchInk.quiet,
                    x: rect.width - 100, mid: rect.midY, width: 100, align: .right)
    }) { [weak self] in self?.go?(.tool(.agents)) }
    line.frame = NSRect(x: r.minX, y: r.minY + 77, width: r.width, height: 33)
    addSubview(line)
    agentLine = line
  }
}

/// Only the empty tray accepts a drop. Bind it to the shelf that drew the invitation.
private final class ShelfTrayDrop: NSView {
  var shelfID: UUID?
  weak var drops: DropToNotchController?

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    guard sender.draggingSourceOperationMask.contains(.copy) else { return [] }
    wantsLayer = true
    layer?.cornerRadius = 18
    layer?.borderColor = NotchInk.mint.cgColor
    layer?.borderWidth = 2
    return .copy
  }

  override func draggingExited(_ sender: (any NSDraggingInfo)?) { layer?.borderWidth = 0 }
  override func draggingEnded(_ sender: any NSDraggingInfo) { layer?.borderWidth = 0 }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    layer?.borderWidth = 0
    let hub = OrbitWorkspace.shared, board = sender.draggingPasteboard
    guard window != nil, let shelf = hub.data.current, shelf.id == shelfID, shelf.ids.isEmpty,
          sender.draggingSourceOperationMask.contains(.copy) else { return false }
    if board.types?.contains(ClipDrag.type) == true {
      let ids = ClipDrag.clips(in: board)
      guard !ids.isEmpty else { return false }
      ClipDrag.landed()
      hub.update { record in for id in ids { record.add(id, to: shelf.id) } }
      return true
    }
    return drops?.handleShelfDrop(snapshot: LivePasteboardSnapshot(board), target: shelf) ?? false
  }
}

/// Draws once; for faces that are not controls.
final class NotchDrawing: NSView {
  private let paint: (NSRect) -> Void
  init(_ paint: @escaping (NSRect) -> Void) { self.paint = paint; super.init(frame: .zero); wantsLayer = true }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) { paint(bounds) }
  /// Shows a new picture now, on the wake that asked. Going through the window's display cycle wakes
  /// the Mac about twice more for each picture, and the layer's own display() leaves the old one up.
  /// Only while no subview shows: the picture would hold it too.
  func redraw() {
    guard let layer, layer.contents != nil, !subviews.contains(where: { !$0.isHidden }),
          let picture = bitmapImageRepForCachingDisplay(in: bounds) else { needsDisplay = true; return }
    cacheDisplay(in: bounds, to: picture)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.contents = picture.cgImage
    CATransaction.commit()
    CATransaction.flush()
  }
}

/// Three prints from the shelf, fanned a little; pointing at them fans them wide.
final class NotchPile: NSView {
  private var cards: [CALayer] = []
  private let ids: [ItemID]
  private var fanned = false
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// The print at a point, the front one first, as it stands now.
  func print(at point: NSPoint) -> (id: ItemID, picture: CGImage?, frame: NSRect)? {
    guard let layer else { return nil }
    let place = convertToLayer(point)
    for (id, card) in zip(ids, cards).reversed() where card.contains((card.presentation() ?? card).convert(place, from: layer)) {
      let face = card.sublayers?.first?.contents
      return (id, face.map { $0 as! CGImage }, NSRect(x: point.x - card.bounds.midX, y: point.y - card.bounds.midY,
                                                       width: card.bounds.width, height: card.bounds.height))
    }
    return nil
  }

  init(_ prints: [FolderPrint], thumbs: ClipThumbs) {
    ids = prints.suffix(3).map(\.id)
    super.init(frame: .zero)
    wantsLayer = true
    for (i, print) in prints.suffix(3).enumerated() {
      let holder = CALayer(), card = CALayer(), size = CGRect(x: 0, y: 0, width: 96, height: 80)
      holder.bounds = size
      holder.shadowColor = .black
      holder.shadowOpacity = 0.38
      holder.shadowRadius = 9
      holder.shadowOffset = CGSize(width: 0, height: 7)
      holder.shadowPath = CGPath(roundedRect: size, cornerWidth: 10, cornerHeight: 10, transform: nil)
      card.frame = size
      card.cornerRadius = 10
      card.masksToBounds = true
      card.borderWidth = 2
      card.borderColor = NSColor.white.withAlphaComponent(0.4).cgColor
      card.contentsGravity = .resizeAspectFill
      card.backgroundColor = NSColor.study(0x25252A).cgColor
      card.contents = print.isImage ? thumbs.picture(print.id) { [weak card] in card?.contents = $0 } : NotchPaper.image(print, size: CGSize(width: 96, height: 80))
      card.allowsEdgeAntialiasing = true
      holder.addSublayer(card)
      holder.zPosition = i == 2 || prints.count == 1 ? 3 : CGFloat(i)
      layer?.addSublayer(holder)
      cards.append(holder)
    }
  }
  required init?(coder: NSCoder) { nil }

  private func pose(_ i: Int) -> CATransform3D {
    guard cards.count > 1, i < 2 else { return CATransform3DIdentity }
    let side: CGFloat = i == 0 ? -1 : 1, turn: CGFloat = fanned ? (i == 0 ? 17 : 16) : (i == 0 ? 13 : 12)
    return CATransform3DRotate(CATransform3DMakeTranslation(side * (fanned ? 53 : 33), 0, 0), side * turn * .pi / 180, 0, 0, 1)
  }
  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for (i, card) in cards.enumerated() { card.position = CGPoint(x: bounds.midX, y: bounds.midY); card.transform = pose(i) }
    CATransaction.commit()
  }
  func setFanned(_ on: Bool) {
    guard on != fanned else { return }
    fanned = on
    CATransaction.begin()
    CATransaction.setDisableActions(Study.reduceMotion)
    CATransaction.setAnimationDuration(0.25)
    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
    for (i, card) in cards.enumerated() { card.transform = pose(i) }
    CATransaction.commit()
  }
}

/// The cream slip that stands for a text or a file on a shelf.
@MainActor
enum NotchPaper {
  static func image(_ print: FolderPrint, size: CGSize) -> CGImage? {
    guard let context = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.translateBy(x: 0, y: size.height * 2)
    context.scaleBy(x: 2, y: -2)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    NSGradient(starting: .study(0xFFFDF6), ending: .study(0xEAE4DC))?.draw(in: NSRect(origin: .zero, size: size), angle: 65)
    let isFile = print.category == .files, side: CGFloat = isFile ? 20 : 15
    (isFile ? StudyIcon.save : print.category == .links ? .link : print.category == .code ? .code : .text)
      .draw(in: CGRect(x: 10, y: 10, width: side, height: side), color: .study(0xAB6E33))
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byCharWrapping
    style.lineHeightMultiple = 1.06
    NSAttributedString(string: String(print.title.prefix(90)), attributes: [
      .font: NSFont.study(12, 500), .foregroundColor: NSColor.study(0x29232C), .paragraphStyle: style, .kern: -0.16
    ]).draw(with: NSRect(x: 10, y: 16 + side, width: size.width - 20, height: size.height - side - 22), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    return context.makeImage()
  }
}

// MARK: - Watch

@MainActor
final class NotchSessionsPage: NSView, NotchPage {
  private let hub = OrbitWorkspace.shared
  var onOpenLibrary: (() -> Void)?
  var onReview: ((UUID) -> Void)?
  var onDashboard: (() -> Void)?
  var preferred: UUID?
  private var shape: [String] = []
  private var rows: [(view: NotchHit, id: UUID)] = []
  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
  }
  required init?(coder: NSCoder) { nil }

  /// The request or running work first, then the rest; three read at a glance.
  private var shown: [WatchSession] {
    func rank(_ s: WatchSession) -> Int {
      if s.id == preferred, s.finished == nil { return -1 }
      if s.finished != nil { return 3 }
      return s.state == .attention ? 0 : AgentWords(s.id, hub: hub)?.rank == .yourTurn ? 2 : 1
    }
    let sorted = hub.data.sessions.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    let live = sorted.filter { $0.finished == nil }
    return Array((live.isEmpty ? Array(sorted.prefix(1)) : live).prefix(3))
  }
  func height(for width: CGFloat) -> CGFloat {
    let n = CGFloat(max(1, shown.count))
    return 14 + 47 + n * 63 + (n - 1) * 14 + 25
  }

  private func fingerprint() -> [String] {
    shown.map { s in
      let found = AgentRowText(s, hub: hub)
      return "\(s.id)/\(s.state)/\(s.signalUnavailable ?? false)/\(found?.title ?? "")/\(found?.source ?? "")/\(found?.open ?? "")/\(found?.line ?? "")/\(hub.word(s) ?? "")/\(hub.sourceTrouble(s.id) ?? "")"
    }
  }
  func refresh() { rebuild() }
  func tick() {
    guard fingerprint() == shape else { rebuild(); return }
    subviews.forEach { $0.needsDisplay = true }
    for row in rows { if let s = hub.data.sessions.first(where: { $0.id == row.id }) { row.view.setAccessibilityLabel(spoken(s)) } }
  }
  private func spoken(_ s: WatchSession) -> String {
    if let found = AgentRowText(s, hub: hub) {
      return [found.title, found.source, found.state, found.line, found.words.spokenTime(at: Date())].compactMap { $0 }.joined(separator: ", ")
    }
    return [s.agent ?? "", s.app, s.shown, s.percent.map { "\($0)%" } ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
  }
  override func layout() { super.layout(); if subviews.isEmpty { rebuild() } }

  private func rebuild() {
    shape = fingerprint()
    rows = []
    subviews.forEach { $0.removeFromSuperview() }
    guard bounds.width > 0 else { return }
    let w = bounds.width - 50, hub = self.hub
    let live = hub.data.sessions.count { $0.finished == nil }, room = 3
    let title = NotchHit("Open Live Activity in the Library", paint: { rect, hot in
      NotchInk.text("Watch", 17, 600, hot ? .study(0x78BDFF) : .white, x: 0, mid: rect.midY, width: 200, kern: -0.45)
      let note = live > room ? "\(live) running, \(room) shown" : live == 0 ? "Nothing running" : "\(live) running"
      NotchInk.text(note, 12, 400, NotchInk.quiet, x: rect.width - 200, mid: rect.midY, width: 200, align: .right)
    }) { [weak self] in self?.onOpenLibrary?() }
    title.frame = NSRect(x: 25, y: 14, width: w, height: 31)
    // When agents are among those that have no room here, this is the way to them.
    if let onDashboard, live > room, hub.data.sessions.contains(where: { $0.finished == nil && $0.agent != nil }) {
      let button = StudyButton("All agents", glyph: .rows, look: .notch, palette: .night, run: onDashboard)
      button.frame = NSRect(x: 25 + w - button.naturalWidth, y: 14, width: button.naturalWidth, height: 31)
      title.frame.size.width -= button.naturalWidth + 10
      addSubview(button)
    }
    addSubview(title)
    let sessions = shown
    guard !sessions.isEmpty else {
      let face = NotchDrawing { rect in
        NotchInk.ring(nil, in: NSRect(x: 0, y: 0, width: 63, height: 63))
        NotchInk.text("Nothing running", 14, 600, .white, x: 73, mid: 22, width: 220)
        NotchInk.text("Time an app or follow a build", 12, 400, NotchInk.quiet, x: 73, mid: 44, width: 220)
      }
      face.setAccessibilityElement(true)
      face.setAccessibilityRole(.staticText)
      face.setAccessibilityLabel("Nothing running")
      face.frame = NSRect(x: 25, y: 61, width: w, height: 63)
      addSubview(face)
      let start = StudyButton("Start a timer", look: .notchHot, palette: .night) { [weak self] in self?.onOpenLibrary?() }
      start.padding = 14
      start.fontSize = 13
      start.frame = NSRect(x: 25 + w - start.naturalWidth, y: face.frame.midY - 16, width: start.naturalWidth, height: 32)
      addSubview(start)
      return
    }
    for (i, session) in sessions.enumerated() {
      let id = session.id
      func current() -> WatchSession { hub.data.sessions.first { $0.id == id } ?? session }
      let y = 61 + CGFloat(i) * 77
      var right = 25 + w
      func add(_ button: StudyButton, _ width: CGFloat, _ height: CGFloat) {
        button.frame = NSRect(x: right - width, y: y + 31.5 - height / 2, width: width, height: height)
        right -= width + 10
        addSubview(button)
      }
      if let found = AgentRowText(session, hub: hub) {
        // Orbit didn't start a detected agent, so it can't pause or stop it.
        if let title = found.open {
          let open = StudyButton(title, look: .notch, palette: .night) { [weak self] in self?.onReview?(id) }
          open.padding = 14
          open.fontSize = 13
          add(open, open.naturalWidth, 32)
        }
      } else if session.finished == nil {
        let stop = StudyButton(session.state == .attention ? "Review" : "Stop", look: session.state == .attention ? .notchHot : .notch, palette: .night) { [weak self] in
          if session.state == .attention { self?.onReview?(id) } else { hub.change(id, to: .stopped) }
        }
        stop.padding = 14
        stop.fontSize = 13
        if session.state == .attention { stop.block(hub.sourceTrouble(id)) }
        add(stop, stop.naturalWidth, 32)
        if session.state != .attention {
          let held = session.state == .paused
          let hold = StudyButton("", glyph: held ? .play : .pause, look: .notchCircle, palette: .night) { hub.change(id, to: held ? .running : .paused) }
          hold.glyphSide = 15
          hold.setAccessibilityLabel(held ? "Resume" : "Pause")
          hold.toolTip = held ? "Resume" : "Pause"
          add(hold, 28, 28)
        }
      }
      let face = NotchHit(spoken(session), paint: { rect, hot in
        let s = current()
        NotchInk.ring(s, in: NSRect(x: 0, y: 0, width: 63, height: 63))
        let words = hub.detected[s.id] == nil ? nil : AgentWords(s.id, hub: hub)
        NotchInk.text(words?.title ?? s.agent.map { "\(s.app) · \($0)" } ?? s.app, 14, 600, hot ? .study(0x78BDFF) : .white, x: 73, mid: 22, width: rect.width - 73)
        let trouble = s.state == .attention && s.trouble != nil ? " · Can’t read file" : ""
        NotchInk.text([words?.line ?? s.shown, hub.time(s)].filter { !$0.isEmpty }.joined(separator: " · ") + trouble, 12, 400, s.state == .attention ? NotchInk.orange : NotchInk.quiet,
                      x: 73, mid: 44, width: rect.width - 73, tabular: true)
      }) { [weak self] in self?.onOpenLibrary?() }
      face.frame = NSRect(x: 25, y: y, width: right - 25, height: 63)
      face.setAccessibilityHelp(session.trouble)
      addSubview(face)
      rows.append((face, id))
    }
  }
}

// MARK: - Calendar

@MainActor
final class NotchCalendarPage: NSView, NotchPage {
  let calendar = CalendarPage(inNotch: true)
  override var isFlipped: Bool { true }
  init() { super.init(frame: .zero); wantsLayer = true; addSubview(calendar) }
  required init?(coder: NSCoder) { nil }
  func height(for width: CGFloat) -> CGFloat { 14 + calendar.naturalHeight + 25 }
  func refresh() { calendar.needsLayout = true }
  func tick() {}
  override func layout() { super.layout(); calendar.frame = NSRect(x: 25, y: 14, width: bounds.width - 50, height: bounds.height - 39) }
}

// MARK: - Shelf

@MainActor
final class NotchShelfPage: NSView, NotchPage {
  weak var drops: DropToNotchController?
  private let hub = OrbitWorkspace.shared
  private let store: ClipStore, queue: Bool
  private let thumbs = ClipThumbs()
  var paste: ((ItemID) -> Void)?
  /// Return on a shelf's clip, with the modifiers that choose how it is pasted or copied.
  var deliver: ((ItemID, NSEvent.ModifierFlags) -> Void)?
  var leave: (() -> Void)?
  private var items: [String: ItemSummary] = [:]
  private var picked: [String] = []
  private var shown: [String] = []
  private var shownShelf: UUID?
  private var confirming = false
  private var job: Task<Void, Never>?
  /// The cards, and the one the keyboard is on.
  private var cards: [String: ShelfItemCard] = [:]
  private var focused: String?
  /// On a shelf page: which row the keyboard is on. Nil until a click or the shortcut asks for it.
  private enum Place { case shelf, clip }
  private var place: Place?
  /// Clips of this page are still being read, so a card can be missing for a moment.
  private var isReading = false
  private var tabHits: [UUID: NotchHit] = [:]
  private var mirrored: Bool { !queue && userInterfaceLayoutDirection == .rightToLeft }
  private var dragging = false
  /// The switch was used, so ⌘V should reach the app again.
  var releaseKeyboard: (() -> Void)?
  private let strip = NSScrollView(), row = StudyBox(), tabs = NSScrollView(), tabRow = StudyBox()
  override var isFlipped: Bool { true }

  init(store: ClipStore, queue: Bool) {
    self.store = store
    self.queue = queue
    super.init(frame: .zero)
    wantsLayer = true
    thumbs.store = store
    NotificationCenter.default.addObserver(self, selector: #selector(clipsCompleted), name: OrbitWorkspace.clipsCompleted, object: nil)
    for (scroll, doc) in [(strip, row), (tabs, tabRow)] {
      scroll.drawsBackground = false
      scroll.hasHorizontalScroller = true
      scroll.hasVerticalScroller = false
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
      scroll.scrollerKnobStyle = .light
      scroll.horizontalScroller?.controlSize = .small
      scroll.documentView = doc
    }
  }
  required init?(coder: NSCoder) { nil }
  override func viewWillMove(toWindow newWindow: NSWindow?) { if newWindow == nil { job?.cancel(); thumbs.clear() } }
  func height(for width: CGFloat) -> CGFloat { queue ? 308 : 350 }
  func tick() {}
  override func layout() { super.layout(); if subviews.isEmpty { rebuild() } }

  /// These clips got the rest of their copy: read them again, and one that is being read too.
  @objc private func clipsCompleted(_ note: Notification) {
    guard let clips = note.userInfo?["clips"] as? Set<String> else { return }
    clips.forEach { items[$0] = nil }
    guard !clips.isDisjoint(with: ids) else { return }
    job?.cancel()
    thumbs.clear()
    if window != nil { refresh() }
  }

  private var ids: [String] { queue ? hub.data.queue : hub.data.current?.ids ?? [] }
  private var tint: NSColor { queue ? .study(0x78BDFF) : (hub.data.current?.tint ?? .blue).dot }

  func refresh() {
    guard !dragging else { return } // the drop looks again
    let wanted = ids
    let shelf = queue ? nil : hub.data.current?.id
    if shelf != shownShelf {
      shownShelf = shelf; picked = []; focused = nil; confirming = false
      // The clip that had the keyboard is on the shelf before.
      if place != nil { place = .shelf; window?.makeFirstResponder(nil) }
    }
    if shown != wanted { picked.removeAll { !wanted.contains($0) }; confirming = false }
    // A shelf can hold thousands: read in blocks, and only what is missing.
    let missing = Array(wanted.filter { items[$0] == nil }.prefix(400)), store = self.store
    isReading = !missing.isEmpty
    rebuild()
    guard !missing.isEmpty else { return }
    job?.cancel()
    job = Task { [weak self] in
      let found = await Task.detached(priority: .userInitiated) { missing.compactMap { try? store.summary(ItemID($0)) } }.value
      guard !Task.isCancelled, let self else { return }
      for item in found { items[item.id.rawValue] = item }
      isReading = false
      rebuild()
    }
  }

  private func rebuild() {
    if !queue { followFocus() }
    let was = focused.flatMap(shown.firstIndex(of:))
    shown = ids
    // The clip the keyboard was on is gone: the one that took its place has it.
    if !queue, let was, let focused, !shown.contains(focused) { self.focused = shown.isEmpty ? nil : shown[min(was, shown.count - 1)] }
    let scrolled = lead(strip), tabsScrolled = lead(tabs), rtl = mirrored
    let hadKeyboard = focused != nil && (window?.firstResponder as? NSView)?.isDescendant(of: row) == true
    let hadPage = queue && window?.isKeyWindow == true && (window?.firstResponder as? NSView)?.isDescendant(of: self) == true
    let held = window?.isKeyWindow == true ? subviews.first { $0 is StudyButton && $0 === window?.firstResponder } as? StudyButton : nil
    cards = [:]
    tabHits = [:]
    subviews.forEach { $0.removeFromSuperview() }
    guard bounds.width > 0 else { return }
    let w = bounds.width - 50, x0: CGFloat = 25, hub = self.hub, data = hub.data, current = data.current
    let heading = Study.label(queue ? "Paste queue" : "Shelves", 17, 600, .white, kern: -0.45)
    Study.place(heading, x: x0 - 2, midY: 30, width: 130)
    addSubview(heading)
    func circle(_ glyph: StudyIcon, _ name: String, _ x: CGFloat, _ run: @escaping () -> Void) {
      let b = StudyButton("", glyph: glyph, look: .notchCircle, palette: .night, run: run)
      b.glyphSide = 15
      b.toolTip = name
      b.setAccessibilityLabel(name)
      b.frame = NSRect(x: x, y: 16, width: 28, height: 28)
      addSubview(b)
    }
    var trayY: CGFloat = 60
    if !queue {
      let groups = data.groups, menu = StudyPopUp(palette: .night)
      menu.fontSize = 13
      menu.setAccessibilityLabel("Collection")
      menu.setChoices(groups, selected: groups.firstIndex(of: current?.group ?? "") ?? 0)
      menu.onPick = { i in
        guard groups.indices.contains(i), let shelf = hub.data.shelves.first(where: { $0.group == groups[i] }) else { return }
        hub.update { $0.selected = shelf.id }
      }
      let menuX = x0 + Study.width("Shelves", .study(17, 600), kern: -0.45) + 14
      menu.frame = NSRect(x: menuX, y: 15, width: min(150, menu.fittingTitleWidth + 40), height: 30)
      addSubview(menu)
      circle(.plus, "New collection", menu.frame.maxX + 8) { [weak self] in self?.leave?(); hub.editShelf(newCollection: true) }
      circle(.pop, "Float this shelf", x0 + w - 28) { if let current { hub.floatShelf?(current, NSEvent.mouseLocation) } }
      circle(.edit, "Customize shelf", x0 + w - 64) { [weak self] in self?.leave?(); hub.editShelf(hub.data.current) }
      let new = StudyButton("New shelf", glyph: .plus, look: .notch, palette: .night) { [weak self] in self?.leave?(); hub.editShelf(in: current?.group) }
      new.glyphSide = 13
      new.fontSize = 13
      new.padding = 14
      new.frame = NSRect(x: x0 + w - 72 - new.naturalWidth, y: 14, width: new.naturalWidth, height: 32)
      addSubview(new)

      tabRow.subviews.forEach { $0.removeFromSuperview() }
      var x: CGFloat = 2
      for shelf in data.shelves where shelf.group == current?.group {
        let on = shelf.id == current?.id, tint = (shelf.tint ?? .blue).dot, count = shelf.ids.count.formatted(.number)
        let nameW = min(130, Study.width(shelf.name, .study(13, 500))), countW = Study.width(count, .study(12))
        let tab = NotchHit("\(shelf.name), \(shelf.ids.count) items", paint: { rect, hot in
          if on || hot {
            (on ? tint.mixed(0.83, with: .study(0x080809)) : NSColor.white.withAlphaComponent(0.09)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
          }
          func x(_ x: CGFloat, _ width: CGFloat) -> CGFloat { rtl ? rect.width - x - width : x }
          tint.setFill()
          NSBezierPath(ovalIn: NSRect(x: x(13, 9), y: rect.midY - 4.5, width: 9, height: 9)).fill()
          NotchInk.text(shelf.name, 13, 500, on ? tint : .study(0xC3C3CA), x: x(29, nameW + 2), mid: rect.midY, width: nameW + 2)
          NotchInk.text(count, 12, 400, NotchInk.quiet, x: x(36 + nameW, countW + 3), mid: rect.midY, width: countW + 3)
        }) { [weak self] in self?.choose(shelf.id) }
        tab.takesKeyboard = true
        tab.hasClearRing = true
        tab.setAccessibilityHelp("In \(shelf.group)")
        tabHits[shelf.id] = tab
        tab.radius = 16
        tab.setAccessibilityValue(on ? "Selected" : "")
        tab.frame = NSRect(x: x, y: 3, width: nameW + countW + 50, height: 32)
        x += tab.frame.width + 5
        tabRow.addSubview(tab)
      }
      tabs.frame = NSRect(x: x0, y: 58, width: w, height: 40)
      tabRow.frame = NSRect(x: 0, y: 0, width: max(w, x), height: 40)
      tabRow.setAccessibilityElement(true)
      tabRow.setAccessibilityRole(.group)
      tabRow.setAccessibilityLabel("Shelves")
      if rtl { tabRow.mirrorSubviews() }
      setLead(tabs, tabsScrolled)
      addSubview(tabs)
      trayY = 102
    } else { queueHeader(right: x0 + w) }

    // The tray
    let tint = self.tint, tray = NotchDrawing { rect in
      NSGradient(starting: tint.mixed(0.88, with: .study(0x101014)), ending: .study(0x111115))?
        .draw(in: NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18), angle: 30)
    }
    tray.frame = NSRect(x: x0, y: trayY, width: w, height: 148)
    addSubview(tray)
    row.subviews.forEach { $0.removeFromSuperview() }
    if shown.isEmpty {
      let queue = self.queue, canDrop = !queue && current != nil
      let icon = NotchDrawing { rect in
        (StudyIcon.shelf).draw(in: CGRect(x: rect.midX - 13, y: 34, width: 26, height: 26), color: .white)
        NotchInk.text(canDrop ? "Drop items here" : queue ? "Queue is empty" : "No items", 14, 600, .white, x: 0, mid: 78, width: rect.width, align: .center)
        NotchInk.text(canDrop ? "Add clips in the Library, or shake a file while you drag it." : queue ? "Point at a clip in Clipboard or on a shelf, then press its queue button." : "Add clips in the Library.", 12, 400, NotchInk.quiet, x: 0, mid: 100, width: rect.width, align: .center)
      }
      icon.setAccessibilityElement(true)
      icon.setAccessibilityRole(.staticText)
      icon.setAccessibilityLabel(canDrop ? "Empty shelf. Drop items here." : queue ? "Queue is empty. Add clips from Clipboard, a shelf or the Library." : "No items")
      icon.frame = tray.frame
      addSubview(icon)
      if !queue, let current {
        let target = ShelfTrayDrop(frame: tray.frame)
        target.shelfID = current.id
        target.drops = drops
        target.registerForDraggedTypes(DropCardView.acceptedDraggedTypes + [ClipDrag.type])
        addSubview(target)
      }
    } else {
      for (i, id) in shown.prefix(400).enumerated() {
        guard let item = items[id] else { continue }
        let card = ShelfItemCard(item, tint: tint, thumbs: thumbs)
        card.mirrored = rtl
        card.isPicked = picked.contains(id)
        card.run = { [weak self] twice in self?.press(id, twice: twice) }
        let queue = self.queue
        card.remove = {
          if queue { hub.editQueue { $0.removeAll { $0 == id } } }
          else { hub.update { record in
            if let i = record.shelves.firstIndex(where: { $0.id == current?.id }) { record.shelves[i].ids.removeAll { $0 == id } }
          } }
        }
        card.frame = NSRect(x: Self.slot(i), y: 14, width: 118, height: 120)
        row.addSubview(card)
        if queue { arrange(card, id, i) }
        else {
          cards[id] = card
          card.hit.takesKeyboard = true
          card.hit.hasClearRing = true
          card.hit.ringGap = 5.5 // clear of the ring around a selected clip
          card.hit.setAccessibilityHelp("Return pastes, Command-C copies")
          card.showQueued(data.queue.contains(id)) { hub.toggleQueued(id) }
        }
      }
      strip.frame = tray.frame
      row.frame = NSRect(x: 0, y: 0, width: max(w, 16 + CGFloat(min(400, shown.count)) * 123 + 8), height: 148)
      strip.wantsLayer = true
      strip.layer?.cornerRadius = 18
      strip.layer?.masksToBounds = true
      addSubview(strip)
      if !queue {
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityLabel("Clips on " + (current?.name ?? "this shelf"))
      }
      if rtl { row.mirrorSubviews() }
      setLead(strip, scrolled)
    }
    footer(y: trayY + 162)
    if rtl { mirrorSubviews() }
    if let held {
      // The page's own button kept the keyboard: its new self has it, or the next thing when it is gone.
      let buttons = subviews.compactMap { $0 as? StudyButton }, clears = held.title.hasPrefix("Clear")
      // Collect says in its name whether it is on, and counts.
      func collects(_ button: StudyButton) -> Bool { queue && button.accessibilityLabel()?.hasPrefix("Collect") == true }
      if let same = buttons.first(where: { clears ? $0.title.hasPrefix("Clear") : collects(held) ? collects($0) : $0.accessibilityLabel() == held.accessibilityLabel() })
        ?? (queue ? buttons.first { $0.title == "Undo" } : nil) {
        window?.makeFirstResponder(same)
        return
      }
      if place == nil, !queue { place = .shelf }
    }
    if !queue { focusPlace(scrolls: false) } else if hadKeyboard, let focused { focus(focused) }
    if hadPage { keepKeyboard(near: was ?? 0) }
  }

  /// What had the keyboard on the queue's page is gone: a clip has it now, else Undo, else the paste button.
  private func keepKeyboard(near place: Int) {
    guard let window, (window.firstResponder as? NSView)?.isDescendant(of: self) != true else { return }
    let drawn = shown.filter { cards[$0] != nil }
    if !drawn.isEmpty { focus(drawn[min(place, drawn.count - 1)]); return }
    let buttons = subviews.compactMap { $0 as? StudyButton }
    if let next = buttons.first(where: { $0.title == "Undo" }) ?? buttons.first(where: { $0.accessibilityLabel() == "Paste with ⌘V" }) { window.makeFirstResponder(next) }
  }

  /// How far a row is scrolled from the side it starts on.
  private func lead(_ scroll: NSScrollView) -> CGFloat {
    let seen = scroll.contentView.bounds
    return mirrored ? max(0, (scroll.documentView?.frame.width ?? 0) - seen.maxX) : seen.minX
  }
  private func setLead(_ scroll: NSScrollView, _ lead: CGFloat) {
    let room = max(0, (scroll.documentView?.frame.width ?? 0) - scroll.frame.width), at = min(lead, room)
    scroll.contentView.scroll(to: NSPoint(x: mirrored ? room - at : at, y: 0))
  }

  // MARK: A shelf by keyboard

  /// The shortcut asked for the keyboard: it starts on the shelf that is open.
  func takeKeyboard() {
    if place == nil { place = .shelf }
    focusPlace()
  }

  private func choose(_ shelf: UUID) {
    place = .shelf
    hub.update { $0.selected = shelf }
    focusPlace()
  }

  /// Tab and VoiceOver move the focus without the page's arrows, also to a card's own buttons.
  private func followFocus() {
    // Without the keyboard the window can have a first control of its own choosing.
    guard let window, window.isKeyWindow, let view = window.firstResponder as? NSView else { return }
    if let id = cards.first(where: { view.isDescendant(of: $0.value) })?.key { place = .clip; focused = id }
    else if tabHits.contains(where: { $0.value === view }) { place = .shelf }
  }

  /// `scrolls`: a key or a click moved the focus. A page that is only drawn again stays where it was.
  private func focusPlace(scrolls: Bool = true) {
    switch place {
    case .shelf:
      guard let tab = hub.data.current.flatMap({ tabHits[$0.id] }) else { return }
      window?.makeFirstResponder(tab)
      if scrolls { tab.scrollToVisible(tab.bounds.insetBy(dx: -16, dy: 0)) }
    case .clip:
      guard let wanted = focused ?? shown.first else { place = .shelf; focusPlace(scrolls: scrolls); return }
      // A clip still being read gets the keyboard when its card is there, not the one beside it. Until
      // then no shelf has it, or the next key would be for that shelf.
      if cards[wanted] != nil { focus(wanted, scrolls: scrolls) }
      else if isReading { window?.makeFirstResponder(nil) }
      else if let id = shown.first(where: { cards[$0] != nil }) { focus(id, scrolls: scrolls) }
    case nil: break
    }
  }

  /// The panels' and the Library's keys on a shelf. False for a key that isn't one of them.
  func handleShelfKey(_ event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection([.command, .option, .control, .shift]), code = event.keyCode
    followFocus()
    if code == 53, flags.isDisjoint(with: [.command, .option, .control]) {
      if place == .clip { place = .shelf; focusPlace() } else { leave?() }
      return true
    }
    // Any other button that has the focus, a clip's Remove too, keeps its own keys.
    let view = window?.firstResponder as? NSView, tab = tabHits.first { $0.value === view }?.key
    if let view, view !== self, tab == nil, !cards.contains(where: { $0.value.hit === view }) {
      guard code == 49, flags.isEmpty, let button = view as? StudyButton else { return false }
      if !event.isARepeat { button.performClick(nil) }
      return true
    }
    guard let place else { return false }
    if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "c" {
      let ids = !picked.isEmpty ? picked : place == .clip ? focused.map { [$0] } ?? [] : []
      guard !ids.isEmpty else { return false }
      guard !event.isARepeat else { return true }
      let known = ids.compactMap { items[$0] }
      if known.count == ids.count, ClipSaveKind.canCopy(known.map(ClipForm.init)) { hub.copyClips?(known.map(\.id)) } else { NSSound.beep() }
      return true
    }
    let step = (code == 123) == mirrored ? 1 : -1
    switch (place, code) {
    case (.shelf, 123) where flags.isEmpty, (.shelf, 124) where flags.isEmpty:
      let data = hub.data, all = data.groups.flatMap { group in data.shelves.filter { $0.group == group } }
      if let i = all.firstIndex(where: { $0.id == tab ?? data.current?.id }), all.indices.contains(i + step) { choose(all[i + step].id) }
    case (.shelf, 125) where flags.isEmpty, (.shelf, 36) where flags.isEmpty, (.shelf, 76) where flags.isEmpty:
      if let tab, tab != hub.data.current?.id { choose(tab) }
      self.place = .clip
      focusPlace()
    case (.shelf, 49) where flags.isEmpty:
      if let tab, tab != hub.data.current?.id { choose(tab) }
    case (.clip, 123) where flags.isEmpty, (.clip, 124) where flags.isEmpty:
      let row = shown.filter { cards[$0] != nil }
      if let i = focused.flatMap(row.firstIndex(of:)), row.indices.contains(i + step) { focus(row[i + step]) }
    case (.clip, 126) where flags.isEmpty:
      self.place = .shelf
      focusPlace()
    case (.clip, 36), (.clip, 76):
      if !event.isARepeat, let focused, cards[focused] != nil { deliver?(ItemID(focused), flags) }
    case (.clip, 49) where flags.isSubset(of: .shift):
      if !event.isARepeat, let focused, cards[focused] != nil { press(focused, twice: false) }
    default: return false
    }
    return true
  }

  /// ⌘ keys come here before the menu bar's, which has a Copy of its own.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if !queue, event.modifierFlags.contains(.command), handleShelfKey(event) { return true }
    // Also when nothing on the queue's page has the focus.
    if queue, window?.isKeyWindow == true, hub.canUndoQueue, event.charactersIgnoringModifiers?.lowercased() == "z",
       event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
      hub.undoQueueEdit()
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  // MARK: The queue's order

  private static func slot(_ i: Int) -> CGFloat { 16 + CGFloat(i) * 123 }

  private func queueHeader(right: CGFloat) {
    let hub = self.hub, mode = hub.pasteMode, paste = StudyButton("", look: .notch, palette: .night) { [weak self] in
      hub.pasteMode?.toggle()
      if hub.pasteMode?.isOn == true { self?.releaseKeyboard?() }
    }
    paste.fontSize = 13
    paste.padding = 14
    paste.glyphSide = 13
    paste.showPasteMode(mode, queued: shown.count, ink: NotchInk.mint)
    if mode?.isOn == true { paste.onFill = NotchInk.mint.mixed(0.83, with: .study(0x080809)) }
    paste.frame = NSRect(x: right - paste.naturalWidth, y: 14, width: paste.naturalWidth, height: 32)
    addSubview(paste)
    let collect = StudyButton("", look: .notch, palette: .night) { [weak self] in
      hub.collector.toggle()
      if hub.collector.isOn { self?.releaseKeyboard?() }
    }
    collect.fontSize = 13
    collect.padding = 14
    collect.glyphSide = 13
    collect.showCollect(hub.collector, queued: shown.count, ink: NotchInk.mint)
    if hub.collector.isOn { collect.onFill = NotchInk.mint.mixed(0.83, with: .study(0x080809)) }
    collect.frame = NSRect(x: paste.frame.minX - 8 - collect.naturalWidth, y: 14, width: collect.naturalWidth, height: 32)
    addSubview(collect)
    guard hub.canUndoQueue else { return }
    let undo = StudyButton("Undo", look: .notch, palette: .night) { hub.undoQueueEdit() }
    undo.fontSize = 13
    undo.padding = 14
    undo.toolTip = "Undo the last change to the queue"
    undo.frame = NSRect(x: collect.frame.minX - 8 - undo.naturalWidth, y: 14, width: undo.naturalWidth, height: 32)
    addSubview(undo)
  }

  private func arrange(_ card: ShelfItemCard, _ id: String, _ i: Int) {
    cards[id] = card
    card.showPlace(i, of: shown.count) { [weak self] step in self?.move(id, by: step) }
    card.hit.takesKeyboard = true
    card.hit.drag = { [weak self, weak card] event in if let card { self?.drag(card, id, from: event) } }
  }

  private func focus(_ id: String, scrolls: Bool = true) {
    focused = id
    guard let card = cards[id] else { return }
    window?.makeFirstResponder(card.hit)
    if scrolls { card.scrollToVisible(card.bounds.insetBy(dx: -16, dy: 0)) }
  }

  private func move(_ id: String, by step: Int) {
    hub.editQueue { queue in
      if let i = queue.firstIndex(of: id), queue.indices.contains(i + step) { queue.swapAt(i, i + step) }
    }
  }

  /// ← → go from clip to clip, with ⌥ they move it. Delete removes it and ⌘Z takes a change back.
  override func keyDown(with event: NSEvent) {
    let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
    let at = (window?.firstResponder as? NotchHit).flatMap { hit in cards.first { $0.value.hit === hit }?.key } ?? focused
    guard queue, !shown.isEmpty || flags == .command else { return super.keyDown(with: event) }
    let i = at.flatMap(shown.firstIndex(of:))
    switch (event.keyCode, flags) {
    case (123, []), (124, []):
      let step = event.keyCode == 123 ? -1 : 1
      focus(shown[min(max(0, i.map { $0 + step } ?? 0), min(400, shown.count) - 1)])
    case (123, .option), (124, .option):
      guard let i else { return }
      focused = shown[i]
      move(shown[i], by: event.keyCode == 123 ? -1 : 1)
    case (51, []), (117, []):
      guard let i else { return }
      let gone = shown[i]
      focused = i + 1 < shown.count ? shown[i + 1] : i > 0 ? shown[i - 1] : nil
      hub.editQueue { $0.removeAll { $0 == gone } }
    case (_, .command) where event.charactersIgnoringModifiers?.lowercased() == "z": hub.undoQueueEdit()
    default: super.keyDown(with: event)
    }
  }

  /// The card follows the pointer along the tray and the others make room. Orbit's own tracking, not
  /// a system drag, so nothing reaches a pasteboard and no drop card appears.
  private func drag(_ card: ShelfItemCard, _ id: String, from event: NSEvent) {
    let others = shown.filter { $0 != id }, last = min(400, shown.count) - 1
    guard let window, last > 0, var place = shown.firstIndex(of: id) else { return }
    dragging = true
    row.addSubview(card, positioned: .above, relativeTo: nil)
    let grab = row.convert(event.locationInWindow, from: nil).x - card.frame.minX
    var at = event
    NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 0.03)
    while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic]) {
      if next.type == .leftMouseUp { break }
      if next.type == .leftMouseDragged { at = next }
      strip.contentView.autoscroll(with: at) // only past the tray's edges
      let x = row.convert(at.locationInWindow, from: nil).x - grab
      card.setFrameOrigin(NSPoint(x: min(max(Self.slot(0), x), Self.slot(last)), y: 14))
      let now = min(max(0, Int(((card.frame.minX - Self.slot(0)) / 123).rounded())), last)
      guard now != place else { continue }
      place = now
      NSAnimationContext.runAnimationGroup { context in
        context.duration = OrbitMotion.reduceMotion ? 0 : 0.16
        for (n, other) in others.enumerated() {
          cards[other]?.animator().setFrameOrigin(NSPoint(x: Self.slot(n < place ? n : n + 1), y: 14))
        }
      }
    }
    NSEvent.stopPeriodicEvents()
    dragging = false
    focused = id
    // This clip, or the one it was put before, may have been pasted during the drag.
    hub.placeInQueue([id], before: others.dropFirst(place).first(where: hub.data.queue.contains), moving: true)
    refresh() // back in its slot, if nothing moved
    focus(id)
  }

  /// One press picks, two paste, as a click on a clip does elsewhere in the notch.
  private func press(_ id: String, twice: Bool) {
    if twice { paste?(ItemID(id)); return }
    if !queue { place = .clip }
    focus(id)
    if let i = picked.firstIndex(of: id) { picked.remove(at: i) } else { picked.append(id) }
    confirming = false
    rebuild()
  }

  private func footer(y: CGFloat) {
    let hub = self.hub, n = shown.count, chosen = picked.isEmpty ? shown : picked
    let count = Study.label(picked.isEmpty ? "\(n.formatted(.number)) \(n == 1 ? "item" : "items")\(n > 400 ? ", first 400 shown" : "")" : "\(picked.count) selected", 12, 400, NotchInk.quiet)
    Study.place(count, x: 23, midY: y + 15.5, width: n > 400 ? 220 : 130)
    addSubview(count)
    var right = bounds.width - 25
    func add(_ title: String, _ glyph: StudyIcon? = nil, _ look: StudyButton.Look = .notch, tinted: Bool = false, _ run: @escaping () -> Void) {
      let b = StudyButton(title, glyph: glyph, look: look, palette: .night, run: run)
      b.fontSize = 12.5
      b.padding = 12
      if tinted { b.textColor = tint; b.onFill = tint.mixed(0.83, with: .study(0x080809)) }
      b.frame = NSRect(x: right - b.naturalWidth, y: y, width: b.naturalWidth, height: 31)
      right -= b.naturalWidth + 7
      addSubview(b)
    }
    let known = chosen.compactMap { items[$0] }
    if !chosen.isEmpty {
      if picked.isEmpty {
        add(confirming ? "Clear \(n)?" : "Clear", nil, confirming ? .notchHot : .notch) { [weak self] in
          guard let self else { return }
          guard confirming else { confirming = true; rebuild(); Spoken.say("Clear \(n)? Press again to clear.", from: self); return }
          confirming = false
          if queue { hub.editQueue { $0.removeAll() } }
          else { hub.update { record in
            if let i = record.shelves.firstIndex(where: { $0.id == record.current?.id }) { record.shelves[i].ids.removeAll() }
          } }
        }
      }
      if queue { add("Paste next", .right, .notchHot) { hub.pasteNext?() } }
      else if known.count == chosen.count {
        let forms = known.map(ClipForm.init), clips = known.map(\.id)
        add("Save " + ClipSaveKind(forms).label, .save, tinted: true) { hub.saveClips?(clips) }
        if ClipSaveKind.canCopy(forms) { add(forms.count == 1 && forms[0] == .image ? "Copy image" : "Copy", .clips) { hub.copyClips?(clips) } }
      }
      if picked.count == 1, !queue { add("Paste", .right) { [weak self] in self?.paste?(ItemID(self?.picked.first ?? "")) } }
      if !picked.isEmpty { add("Deselect") { [weak self] in self?.picked = []; self?.rebuild() } }
    }
    guard !queue else {
      guard n > 1 else { return }
      let hint = Study.label("Drag a clip to reorder, or use ⌥← and ⌥→ after a click. Delete removes it.", 12, 400, .study(0xABAAB3))
      hint.frame = NSRect(x: 23, y: y + 44, width: bounds.width - 50, height: 17)
      addSubview(hint)
      return
    }
    let hint = NSTextField(labelWithString: "")
    let text = NSMutableAttributedString()
    for (part, strong) in [("Click or Space", true), (" selects, ", false), ("double-click or Return", true), (" pastes, ⌘C copies. ←→ move, ↓ clips, ↑ shelf.", false)] {
      text.append(NSAttributedString(string: part, attributes: [.font: NSFont.study(12, strong ? 600 : 400), .foregroundColor: NSColor.study(strong ? 0xDFDFE3 : 0xABAAB3), .kern: -0.16]))
    }
    hint.attributedStringValue = text
    hint.frame = NSRect(x: 23, y: y + 44, width: bounds.width - 50, height: 17)
    addSubview(hint)
  }
}

/// A 110 × 87 print with its name below, a ring when picked and a remove button at its corner.
private final class ShelfItemCard: NSView {
  var run: ((Bool) -> Void)?
  var remove: (() -> Void)?
  var mirrored = false
  var isPicked = false { didSet { ring.isHidden = !isPicked; hit.setAccessibilitySelected(isPicked) } }
  private let picture = StudyBox(radius: 10), ring = StudyGhostBox(radius: 12), name = NSTextField(labelWithString: "")
  let hit: NotchHit
  private let close: StudyButton
  private var queued: StudyButton?
  override var isFlipped: Bool { true }

  /// On a shelf: puts the clip in the paste queue or takes it out.
  func showQueued(_ on: Bool, _ toggle: @escaping () -> Void) {
    let button = StudyButton.queueToggle(on: on, run: toggle)
    queued = button
    addSubview(button)
  }

  /// In the queue: when its turn comes, and moves for VoiceOver.
  func showPlace(_ i: Int, of count: Int, move: @escaping (Int) -> Void) {
    let text = i == 0 ? "Next" : "\(i + 1)", width = Study.width(text, .study(11, 600)) + 14
    let tag = NotchDrawing { rect in
      (i == 0 ? NSColor.study(0x78BDFF) : NSColor.study(0x25252A)).setFill()
      NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9).fill()
      NotchInk.text(text, 11, 600, i == 0 ? .study(0x06192B) : .white, x: 0, mid: rect.midY, width: rect.width, align: .center)
    }
    tag.frame = NSRect(x: 6, y: 69, width: width, height: 18)
    addSubview(tag)
    hit.setAccessibilityLabel((hit.accessibilityLabel() ?? "") + (i == 0 ? ", next, 1 of \(count)" : ", \(i + 1) of \(count)"))
    hit.setAccessibilityCustomActions([(-1, "Move earlier", i > 0), (1, "Move later", i < count - 1)].filter(\.2).map { step, name, _ in
      NSAccessibilityCustomAction(name: name) { move(step); return true }
    })
  }

  init(_ item: ItemSummary, tint: NSColor, thumbs: ClipThumbs) {
    let print = FolderPrint(id: item.id, title: String(item.title.prefix(160)).split(whereSeparator: \.isWhitespace).joined(separator: " "), category: .classify(item))
    hit = NotchHit("Select " + (print.isImage ? "image clip" : "text clip")) {}
    hit.setAccessibilityValue(print.title)
    close = StudyButton("", glyph: .close, look: .notchCircle, palette: .night)
    super.init(frame: .zero)
    wantsLayer = true
    picture.clips = true
    picture.fill = .study(0x25252A)
    picture.stroke = NSColor.white.withAlphaComponent(0.13)
    picture.layer?.contentsGravity = .resizeAspectFill
    let face = CALayer()
    face.frame = CGRect(x: 0, y: 0, width: 110, height: 87)
    face.contentsGravity = .resizeAspectFill
    face.contents = print.isImage ? thumbs.picture(print.id, pixels: 260) { [weak face] in face?.contents = $0 } : NotchPaper.image(print, size: CGSize(width: 110, height: 87))
    picture.layer?.addSublayer(face)
    ring.stroke = tint
    ring.isHidden = true
    name.alignment = .center
    name.usesSingleLineMode = true
    name.lineBreakMode = .byTruncatingTail
    Study.set(name, print.title, 12, 400, .white)
    close.glyphSide = 13
    close.toolTip = "Remove"
    close.setAccessibilityLabel("Remove " + (print.isImage ? "image clip" : "text clip"))
    close.run = { [weak self] in self?.remove?() }
    close.solid = true
    for v in [ring, picture, name, hit, close] as [NSView] { addSubview(v) }
    hit.run = { [weak self] in self.map { $0.run?($0.hit.clicks >= 2) } }
  }
  required init?(coder: NSCoder) { nil }
  override func layout() {
    super.layout()
    picture.frame = NSRect(x: 0, y: 6, width: 110, height: 87)
    ring.frame = picture.frame.insetBy(dx: -3, dy: -3)
    hit.frame = NSRect(x: 0, y: 6, width: 110, height: 112)
    Study.place(name, x: 0, midY: 108, width: 110)
    close.frame = NSRect(x: 95, y: 1, width: 20, height: 20)
    queued?.frame = NSRect(x: 84, y: 67, width: 20, height: 20)
    if mirrored { mirrorSubviews() }
  }
}

private extension NSView {
  /// Right to left: what was placed from the left edge sits as far from the right one.
  func mirrorSubviews() {
    for view in subviews {
      view.setFrameOrigin(NSPoint(x: bounds.width - view.frame.maxX, y: view.frame.minY))
      guard let label = view as? NSTextField, label.alignment != .center else { continue }
      let style = NSMutableParagraphStyle(), text = NSMutableAttributedString(attributedString: label.attributedStringValue)
      style.alignment = .right
      style.lineBreakMode = label.lineBreakMode
      text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
      label.attributedStringValue = text
    }
  }
}
