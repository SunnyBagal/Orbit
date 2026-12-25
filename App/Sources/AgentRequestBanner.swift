import AppKit

/// The closed notch, grown into one permission request. It never takes the keyboard: its buttons are for the pointer
/// and VoiceOver, and the Agents page has the same ones for the keyboard.
@MainActor
final class AgentRequestBanner {
  static let width: CGFloat = 518, drop: CGFloat = 88

  /// The note of a request under its command, word for word as on the card. Nil when there is none, when privacy covers it,
  /// or when two lines don't hold all of it: a part of a note is never shown.
  static func note(_ item: AgentRequestDesk.Item, width: CGFloat) -> (text: NSAttributedString, height: CGFloat)? {
    guard !item.covered, item.hint == nil, let note = item.request.note?.visible, !note.isEmpty else { return nil }
    let text = AgentRequestCard.noteText(note, strong: false)
    let height = ceil(text.boundingRect(with: NSSize(width: width - Face.left - Face.right, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height)
    return height <= 2 * AgentRequestCard.noteLines ? (text, height) : nil
  }
  private static func width(in g: NotchGeometry) -> CGFloat { min(width, g.screenFrame.width - 38) }
  static func drop(_ item: AgentRequestDesk.Item, width: CGFloat) -> CGFloat { drop + (note(item, width: width)?.height ?? 0) }
  private let hub: OrbitWorkspace
  private(set) var item: AgentRequestDesk.Item?
  private(set) var panels: [OrbitPanel] = []
  private(set) var faces: [Face] = []
  private var places: [NotchGeometry] = []
  private var leaving: [OrbitPanel] = []
  /// Shows the whole request on the Agents page.
  var view: ((NotchGeometry) -> Void)?
  var open: ((UUID) -> Void)?
  /// Shows how to connect that agent.
  var connect: ((String, NotchGeometry) -> Void)?

  init(hub: OrbitWorkspace) { self.hub = hub }

  /// True while a banner is up, so nothing else shows beside the notch.
  func update(_ targets: [NotchGeometry], animated: Bool) -> Bool {
    let next = targets.isEmpty ? nil : hub.desk.item(hub, fresh: true)
    guard next != item || targets.map(\.notchRect) != places.map(\.notchRect) else { return item != nil }
    if let next, let item, next.asksTheSame(as: item), targets.map(\.notchRect) == places.map(\.notchRect) {
      self.item = next
      faces.forEach { $0.write(next) }
      return true
    }
    let grows = item == nil
    // The same shape for the next one, unless its note needs another height.
    let refits = !grows && zip(faces, places).contains { face, g in next.map { Self.drop($0, width: Self.width(in: g)) != face.frame.height } ?? false }
    item = next
    guard let next else { retract(animated: animated); return false }
    if grows || refits || targets.map(\.notchRect) != places.map(\.notchRect) {
      hide()
      item = next
      places = targets
      for g in targets { grow(next, in: g, animated: animated && !refits) }
    } else {
      for (face, g) in zip(faces, places) { face.show(next, hub: hub, view: { [weak self] in self?.view?(g) }, open: { [weak self] in self?.open?($0) },
        connect: { [weak self] in self?.connect?($0, g) }) }
    }
    if next.phase == .asks, hub.desk.announces(next.request.id), let panel = panels.first {
      NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
        .announcement: next.hint.map(next.request.spoken) ?? next.request.spoken(next.who, covered: next.covered), .priority: NSAccessibilityPriorityLevel.high.rawValue,
      ])
    }
    return true
  }

  /// At once, because something covers the notch.
  func hide() {
    faces.forEach { $0.buttons?.end() }
    (panels + leaving).forEach { $0.orderOut(nil) }
    panels = []
    leaving = []
    faces = []
    places = []
    item = nil
  }

  /// As the shape was asked to move, both ways: 61 % of the way after 0.12 s, 93 % after 0.23 s, and never past its size.
  static let duration: CFTimeInterval = 0.38
  static let timing = CAMediaTimingFunction(controlPoints: 0.30, 0.40, 0.25, 1)

  private func grow(_ item: AgentRequestDesk.Item, in g: NotchGeometry, animated: Bool) {
    let w = Self.width(in: g), flare: CGFloat = 19, drop = Self.drop(item, width: w)
    let frame = NSRect(x: g.screenFrame.midX - w / 2 - flare, y: g.notchRect.minY - drop,
                       width: w + 2 * flare, height: g.notchRect.height + drop)
    let panel = OrbitPanel.trackingWindow(frame: frame), base = NSView(frame: NSRect(origin: .zero, size: frame.size))
    panel.appearance = NSAppearance(named: .darkAqua)
    base.wantsLayer = true
    base.layer?.backgroundColor = NSColor.black.cgColor
    panel.contentView = base
    let shape = CAShapeLayer()
    shape.frame = base.bounds
    shape.fillColor = NSColor.black.cgColor
    base.layer?.mask = shape
    let target = NotchOutline(body: NSRect(x: flare, y: 0, width: w, height: frame.height), corner: 33, flare: flare).path
    if animated { NotchMotion.move(shape, to: target, from: Self.rest(frame, g.notchRect), timing: Self.timing, duration: Self.duration) } else { shape.path = target }
    let face = Face(frame: NSRect(x: flare, y: 0, width: w, height: drop))
    face.show(item, hub: hub, view: { [weak self] in self?.view?(g) }, open: { [weak self] in self?.open?($0) },
              connect: { [weak self] in self?.connect?($0, g) })
    base.addSubview(face)
    face.layoutSubtreeIfNeeded()
    if animated { face.enterNotch() }
    panel.orderFrontRegardless()
    panels.append(panel)
    faces.append(face)
  }

  private func retract(animated: Bool) {
    // Every look comes by here while nothing asks: without a banner there is nothing to take back, now or later.
    guard !panels.isEmpty else { return }
    let going = panels, from = places
    faces.forEach { $0.buttons?.end() }
    panels = []
    faces = []
    places = []
    guard animated else { going.forEach { $0.orderOut(nil) }; return }
    for (panel, g) in zip(going, from) {
      guard let base = panel.contentView, let shape = base.layer?.mask as? CAShapeLayer else { panel.orderOut(nil); continue }
      panel.ignoresMouseEvents = true
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = 1
      fade.toValue = 0
      fade.duration = NotchMotion.contentFadeOut
      base.subviews.forEach { $0.alphaValue = 0; $0.layer?.add(fade, forKey: "fade") }
      NotchMotion.move(shape, to: Self.rest(panel.frame, g.notchRect), timing: Self.timing, duration: Self.duration)
    }
    leaving = going
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration) { [weak self] in
      going.forEach { $0.orderOut(nil) }
      self?.leaving.removeAll { going.contains($0) }
    }
  }

  private static func rest(_ frame: NSRect, _ notch: NSRect) -> CGPath {
    let local = notch.insetBy(dx: -WorkspaceNotch.chipWing, dy: 0).offsetBy(dx: -frame.minX, dy: -frame.minY)
    return NotchOutline(body: local, corner: 12, flare: 0).path
  }

  // MARK: What it says

  final class Face: NSView {
    /// Nearer the banner's lower edge than the camera above it.
    static let mid: CGFloat = 51.5
    static let left: CGFloat = 72.5, right: CGFloat = 21
    /// The note as it stands under the command, whole.
    private(set) var note: String?
    private(set) var buttons: AgentRequestButtons?
    /// In place of Allow while some of what the card says about the request can't be read here: a long command, or a long note.
    private(set) var view: StudyButton?
    private let text = AgentUsageCanvas()
    private var trailing: [(StudyButton, CGFloat)] = []
    private var item: AgentRequestDesk.Item?
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      addSubview(text)
    }
    required init?(coder: NSCoder) { nil }

    static let font = NSFont.code(11, .regular)

    func show(_ item: AgentRequestDesk.Item, hub: OrbitWorkspace, view run: @escaping () -> Void, open: @escaping (UUID) -> Void,
              connect: @escaping (String) -> Void = { _ in }) {
      trailing.forEach { $0.0.removeFromSuperview() }
      buttons?.end()
      let request = item.request, line = request.line
      let made = AgentRequestButtons(item, hub: hub, open: open, connect: connect)
      buttons = made
      let look = StudyButton("View", look: .notchHot, palette: .night, run: run)
      look.fontSize = 12
      look.fontWeight = 550
      look.toolTip = "Show the whole request, to allow it there"
      look.setAccessibilityHelp("Show the whole request, to allow it there")
      made.allow.look = .notchHot
      // Two buttons at most, so the room for the words is known before they are measured.
      let room = bounds.width - Self.left - 21 - 62 - 64 - 7 - 14
      let note = AgentRequestBanner.note(item, width: bounds.width)
      self.note = note?.text.string
      // The place is part of the note. If it ever isn't, it can't be read here.
      let said = request.note == nil && request.place == nil || note != nil && (request.place.map { request.note?.contains($0) == true } ?? true)
      let whole = !item.covered && said && !line.contains(where: \.isNewline) && !line.contains("\t") && line == request.lineAsWritten
        && ceil((line as NSString).size(withAttributes: [.font: Self.font]).width) <= room
      let allows = !made.allow.isHidden
      made.allow.isHidden = !allows || !whole
      view = item.phase == .asks && allows && !whole ? look : nil
      trailing = item.hint != nil ? [(made.connect, 106), (made.open, 84)].filter { !$0.0.isHidden }
        : [(made.open, 64), (made.allow, 64), (look, 64), (made.deny, 62)].filter { $0.0 === look ? view != nil : !$0.0.isHidden }
      trailing.forEach { addSubview($0.0) }
      write(item)
      needsLayout = true
    }

    /// The words, beside the buttons that stand there.
    func write(_ item: AgentRequestDesk.Item) {
      self.item = item
      let request = item.request, line = request.line, note = AgentRequestBanner.note(item, width: bounds.width)
      let provider = request.provider
      let title = switch item.phase {
      case .asks: provider + " " + (item.hint?.asks ?? "needs permission")
      case .sent: "Sent"
      case .failed: "Not sent"
      }
      let detail = item.hint.map { [$0.about == provider ? nil : $0.about, $0.said].compactMap { $0 }.joined(separator: " · ") } ?? (item.covered ? "Requires approval" : line.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
      // On a line of its own, above: the command keeps all of its room.
      let who = item.hint == nil ? item.who : nil
      let count = item.count > 1 ? "1 of \(item.count)" : ""
      text.describe(title, [who ?? "", item.covered || item.hint != nil ? detail : line, note?.text.string ?? "", count].filter { !$0.isEmpty }.joined(separator: ", "))
      text.setAccessibilityRole(.staticText)
      let words = trailing.reduce(21) { $0 + $1.1 + 7 }
      text.paint = { rect in
        let mid = Self.mid
        UsageInk.box(NSRect(x: 20.5, y: mid - 20, width: 40, height: 40), .white.withAlphaComponent(0.13), 10)
        AgentMark.draw(provider, in: NSRect(x: 28.5, y: mid - 12, width: 24, height: 24))
        UsageInk.box(NSRect(x: 48, y: mid + 7.5, width: 16, height: 16), .black, 8)
        NSImage.hand(9, NotchInk.orange)?.drawCentered(at: NSPoint(x: 56, y: mid + 15.5))
        let width = rect.width - Self.left - words
        if let who { NotchInk.text(who, 11, 500, NotchInk.quiet, x: Self.left, mid: mid - 27.5, width: rect.width - Self.left - Self.right, cut: .byTruncatingMiddle) }
        let used = NotchInk.text(title, 14, 600, .white, x: Self.left, mid: mid - 9.5, width: width)
        if !count.isEmpty { NotchInk.text(count, 11, 500, NotchInk.quiet, x: Self.left + used + 8, mid: mid - 9, width: 60) }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (detail as NSString).draw(in: NSRect(x: Self.left, y: mid + 3, width: width, height: 15),
          withAttributes: [.font: item.covered || item.hint != nil ? NSFont.study(11.5, 450) : Self.font, .foregroundColor: NSColor.study(0xADADB4), .paragraphStyle: style])
        if let note {
          note.text.draw(with: NSRect(x: Self.left, y: mid + 21, width: rect.width - Self.left - Self.right, height: note.height), options: [.usesLineFragmentOrigin])
        }
      }
    }

    override func layout() {
      super.layout()
      text.frame = bounds
      var x = bounds.width - 21
      for (button, width) in trailing {
        button.frame = NSRect(x: x - width, y: Self.mid - 15.5, width: width, height: 31)
        x -= width + 7
      }
    }
  }
}
