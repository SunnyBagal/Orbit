import AppKit

/// Settings, Agents look: a live preview, and three choices that the pages and the closed notch use at once.
@MainActor
final class AgentLookSettings: NSView {
  private let hub: OrbitWorkspace
  let usage = AgentUsageCanvas(), session = AgentUsageCanvas()
  let square: AgentMotionView, icon: AgentMotionView
  private(set) var groups: [AgentLookGroup] = []
  override var isFlipped: Bool { true }

  /// Made up, and only ever drawn here.
  static let sample: AgentUsageChart = {
    let claude = [48, 118, 34, 62, 15, 192, 97, 159, 52, 0, 90, 79, 28, 25, 0, 6, 125, 51, 45, 30, 31, 49, 63, 92, 37, 118, 78, 58, 106, 71]
    let codex = [0, 0, 9, 0, 0, 19, 0, 13, 0, 0, 0, 23, 0, 0, 0, 0, 32, 14, 0, 6, 17, 0, 28, 11, 8, 34, 21, 14, 25, 28]
    let today = Calendar.current.startOfDay(for: Date())
    return AgentUsageChart(claude.indices.flatMap { i -> [AgentUsageDay] in
      let day = Calendar.current.date(byAdding: .day, value: i - 29, to: today) ?? today
      return [("Claude", claude[i]), ("Codex", codex[i])].map { AgentUsageDay(day: day, provider: $0.0, tokens: $0.1 * 63_600) }
    }, now: today)
  }()

  init(hub: OrbitWorkspace, width: CGFloat) {
    self.hub = hub
    square = AgentMotionView(.square(hub.agentEffect), inks: hub.agentSquareInks)
    icon = AgentMotionView(.icon(hub.agentThinking), inks: [AgentSessionLook.violet])
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: 0))
    for card in [usage, session] {
      card.wantsLayer = true
      card.layer?.backgroundColor = NSColor.black.cgColor
      card.layer?.cornerRadius = 15
      card.layer?.cornerCurve = .continuous
      card.layer?.borderWidth = 1
      card.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
      addSubview(card)
    }
    session.addSubview(icon)
    session.addSubview(square)
    for part in [square, icon] { (part.onlyInView, part.running) = (true, true) }
    let chart = Self.sample
    groups = [
      AgentLookGroup("Usage chart", "The same thirty days, drawn the way you read them best.", AgentChartStyle.allCases.map(\.rawValue),
                     chosen: AgentChartStyle.allCases.firstIndex(of: hub.agentChart) ?? 0, picture: { i in
        let picture = AgentUsageCanvas()
        picture.paint = { chart.draw(AgentChartStyle.allCases[i], in: $0.insetBy(dx: $0.width * 0.2, dy: $0.height * 0.24), small: true) }
        return picture
      }) { [weak self] in hub.agentChart = AgentChartStyle.allCases[$0]; self?.changed(dimming: self?.session) },
      AgentLookGroup("Loading square", "Moves while an agent works, in your background’s colours.", AgentEffect.allCases.map(\.rawValue),
                     chosen: AgentEffect.allCases.firstIndex(of: hub.agentEffect) ?? 0, tile: 90, picture: { i in
        AgentPictureFrame(AgentMotionView(.square(AgentEffect.allCases[i]), inks: hub.agentSquareInks), NSSize(width: 48, height: 48))
      }) { [weak self] in hub.agentEffect = AgentEffect.allCases[$0]; self?.changed(dimming: self?.usage) },
      AgentLookGroup("Working icon", "Beside the status and in the wing of the closed notch.", AgentThinking.allCases.map(\.rawValue),
                     chosen: AgentThinking.allCases.firstIndex(of: hub.agentThinking) ?? 0, picture: { i in
        AgentPictureFrame(AgentMotionView(.icon(AgentThinking.allCases[i])), NSSize(width: 21, height: 21))
      }) { [weak self] in hub.agentThinking = AgentThinking.allCases[$0]; self?.changed(dimming: self?.usage) },
    ]
    groups.forEach(addSubview)
    NotificationCenter.default.addObserver(self, selector: #selector(chosen), name: UserDefaults.didChangeNotification, object: nil)
    update()
    arrange()
  }
  required init?(coder: NSCoder) { nil }

  /// The Panel Background can change while this page is open.
  @objc nonisolated private func chosen() { Task { @MainActor [weak self] in self?.colour() } }
  private func colour() {
    // Any setting that is saved comes by here, and each copied clip saves one.
    let inks = hub.agentSquareInks
    guard inks != square.inks else { return }
    square.inks = inks
    for tile in groups[1].tiles { (tile.picture as? AgentPictureFrame)?.part.inks = inks }
  }

  private func changed(dimming other: NSView?) {
    update()
    guard let other, !AgentMotionView.reduceMotion() else { return }
    // The render server dims the card that doesn't change, holds it and brings it back. It ends as it was.
    let dim = CAKeyframeAnimation(keyPath: "opacity")
    dim.values = [1, 0.4, 0.4, 1]
    dim.keyTimes = [0, 0.12, 0.75, 1]
    dim.duration = 1.4
    other.layer?.add(dim, forKey: "dim")
  }

  private func update() {
    square.kind = .square(hub.agentEffect)
    colour()
    icon.kind = .icon(hub.agentThinking)
    let chart = Self.sample, style = hub.agentChart
    usage.describe("Preview of the usage chart, sample numbers", style.rawValue)
    usage.paint = { rect in
      let used = NotchInk.text("Usage", 12.5, 600, .white, x: 12, mid: 20.5, width: 80)
      NotchInk.text("Last 30 days", 10.5, 500, .study(0xADADB4), x: 12 + used + 6, mid: 21, width: 120)
      NotchInk.text(AgentUsageChart.amount(chart.total()), 12.5, 650, .white, x: rect.width - 92, mid: 20.5, width: 80, align: .right)
      chart.draw(style, in: NSRect(x: 12, y: 42, width: rect.width - 24, height: rect.height - 54))
    }
    session.describe("Preview of a working session, sample numbers", hub.agentEffect.rawValue + ", " + hub.agentThinking.rawValue)
    session.paint = { rect in
      NotchInk.text("Tidy the settings page", 13, 600, .white, x: 12, mid: 19.5, width: rect.width - 130)
      NotchInk.text("Claude · storefront · Opus 5.5", 10.5, 450, .study(0xADADB4), x: 12, mid: 36, width: rect.width - 110)
      NotchInk.text("tokens", 10.5, 500, .study(0xADADB4), x: rect.width - 72, mid: 22, width: 60, align: .right)
      NotchInk.text("152K", 17.5, 700, .white, x: rect.width - 130, mid: 20, width: 80, align: .right)
      NotchInk.text("Edit SettingsPage.swift", 12.5, 600, .white, x: 90, mid: 62, width: rect.width - 102)
      NotchInk.text("Working...", 11, 550, AgentSessionLook.violet, x: 111, mid: 82.5, width: 100)
      NotchInk.text("16 tok/s", 10.5, 550, AgentSessionLook.violet, x: rect.width - 92, mid: 82.5, width: 80, align: .right)
    }
  }

  private func arrange() {
    let w = bounds.width, wide = w >= 600, gap: CGFloat = 32
    let left = wide ? floor((w - gap) * 0.515) : w, right = wide ? w - gap - left : w
    var y: CGFloat = 4
    usage.frame = NSRect(x: 0, y: y, width: left, height: 123)
    y += 132
    session.frame = NSRect(x: 0, y: y, width: left, height: 130)
    icon.frame = NSRect(x: 90, y: 74, width: 16, height: 16)
    square.frame = NSRect(x: 12, y: 53, width: 64, height: 64)
    y = wide ? 4 : y + 130 + 22
    for view in groups {
      view.frame = NSRect(x: wide ? left + gap : 0, y: y, width: right, height: view.height)
      y = view.frame.maxY + 26
    }
    setFrameSize(NSSize(width: w, height: (groups.last?.frame.maxY ?? 0) + 6))
  }
}

/// Holds a moving part in the middle of a tile's picture.
final class AgentPictureFrame: NSView {
  let part: AgentMotionView
  private let size: NSSize
  init(_ part: AgentMotionView, _ size: NSSize) {
    (self.part, self.size) = (part, size)
    super.init(frame: .zero)
    addSubview(part)
    part.onlyInView = true
    part.running = true
  }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override func layout() {
    super.layout()
    part.frame = NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(), width: size.width, height: size.height)
  }
}

/// One choice, three to a row. One Tab stop, on the chosen tile; the arrows move the choice.
@MainActor
final class AgentLookGroup: NSView {
  private(set) var tiles: [AgentLookTile] = []
  private let heading: NSTextField, note: NSTextField
  private let pick: (Int) -> Void
  private let tileHeight: CGFloat
  override var isFlipped: Bool { true }

  var height: CGFloat { 44 + CGFloat((tiles.count + 2) / 3) * (tileHeight + 8) - 8 }

  init(_ title: String, _ words: String, _ names: [String], chosen: Int, tile height: CGFloat = 70, picture: (Int) -> NSView, pick: @escaping (Int) -> Void) {
    heading = NSTextField(labelWithString: title)
    note = NSTextField(labelWithString: words)
    self.pick = pick
    tileHeight = height
    super.init(frame: .zero)
    setAccessibilityElement(true)
    setAccessibilityRole(.radioGroup)
    setAccessibilityLabel(title)
    setAccessibilityHelp(words)
    heading.font = .systemFont(ofSize: 13, weight: .semibold)
    heading.textColor = LibraryPalette.primaryText
    note.font = .systemFont(ofSize: 11.5)
    note.textColor = LibraryPalette.subtleText
    note.lineBreakMode = .byTruncatingTail
    note.toolTip = words
    addSubview(heading)
    addSubview(note)
    for (i, name) in names.enumerated() {
      let tile = AgentLookTile(name, picture: picture(i))
      tile.run = { [weak self] in self?.choose(i) }
      tile.step = { [weak self] step, rows in
        guard let self else { return }
        // Up and down go to the next row when there is one.
        let d = rows && tiles.count > 3 ? 3 * step : step
        guard tiles.indices.contains(i + d) else { return }
        window?.makeFirstResponder(tiles[i + d])
        choose(i + d)
      }
      tile.chosen = i == chosen
      tiles.append(tile)
      addSubview(tile)
    }
  }
  required init?(coder: NSCoder) { nil }

  private func choose(_ i: Int) {
    guard !tiles[i].chosen else { return }
    for (j, tile) in tiles.enumerated() { tile.chosen = j == i }
    pick(i)
  }

  override func layout() {
    super.layout()
    heading.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 17)
    note.frame = NSRect(x: 0, y: 18, width: bounds.width, height: 16)
    let width = floor((bounds.width - 16) / 3)
    for (i, tile) in tiles.enumerated() {
      tile.frame = NSRect(x: CGFloat(i % 3) * (width + 8), y: 44 + CGFloat(i / 3) * (tileHeight + 8), width: width, height: tileHeight)
    }
  }
}

@MainActor
final class AgentLookTile: NSButton {
  let picture: NSView
  private let ground = NSView(), badge = AgentUsageCanvas()
  var run: (() -> Void)?
  var step: ((Int, _ rows: Bool) -> Void)?
  var chosen = false { didSet { badge.isHidden = !chosen; needsDisplay = true } }
  private var hot = false
  override var isFlipped: Bool { true }

  init(_ name: String, picture: NSView) {
    self.picture = picture
    super.init(frame: .zero)
    title = name
    isBordered = false
    setButtonType(.momentaryChange)
    target = self
    action = #selector(fire)
    wantsLayer = true
    layer?.masksToBounds = false
    setAccessibilityLabel(name)
    ground.wantsLayer = true
    ground.layer?.backgroundColor = NSColor.black.cgColor
    ground.layer?.cornerRadius = 7
    ground.layer?.cornerCurve = .continuous
    ground.addSubview(picture)
    addSubview(ground)
    badge.isHidden = true
    badge.paint = { rect in
      UsageInk.box(rect, LibraryPalette.settingsCard, rect.width / 2)
      let disc = rect.insetBy(dx: 1, dy: 1)
      UsageInk.box(disc, LibraryPalette.accent, disc.width / 2)
      StudyIcon.check.draw(in: disc.insetBy(dx: 2.5, dy: 2.5), color: LibraryPalette.settingsCard)
    }
    badge.setAccessibilityElement(false)
    addSubview(badge)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }

  @objc private func fire() { run?() }
  /// The moving picture on top never takes the click.
  override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
  override func mouseEntered(with event: NSEvent) { hot = true; needsDisplay = true }
  override func mouseExited(with event: NSEvent) { hot = false; needsDisplay = true }
  override var acceptsFirstResponder: Bool { !isBeingClicked }
  override var canBecomeKeyView: Bool { chosen && !isHiddenOrHasHiddenAncestor }
  override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
  override func accessibilityChildren() -> [Any]? { nil }
  override func accessibilityValue() -> Any? { chosen ? 1 : 0 }
  override func isAccessibilitySelected() -> Bool { chosen }
  override func accessibilityPerformPress() -> Bool { run?(); return true }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 11, yRadius: 11).fill() }
  override var focusRingMaskBounds: NSRect { bounds }
  override func keyDown(with event: NSEvent) {
    guard event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else { super.keyDown(with: event); return }
    let back = userInterfaceLayoutDirection == .rightToLeft ? 1 : -1
    switch event.keyCode {
    case 123: step?(back, false)
    case 124: step?(-back, false)
    case 126: step?(-1, true)
    case 125: step?(1, true)
    case 49, 36, 76: run?()
    default: super.keyDown(with: event)
    }
  }

  override func layout() {
    super.layout()
    ground.frame = NSRect(x: 6.5, y: 6.5, width: bounds.width - 13, height: bounds.height - 34)
    picture.frame = ground.bounds
    badge.frame = NSRect(x: bounds.width - 11, y: -4, width: 15, height: 15)
  }
  override func draw(_ dirtyRect: NSRect) {
    let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: chosen ? 1 : 0.5, dy: chosen ? 1 : 0.5), xRadius: 11, yRadius: 11)
    (chosen ? LibraryPalette.accentFill : hot ? LibraryPalette.hoverFill : NSColor.clear).setFill()
    shape.fill()
    shape.lineWidth = chosen ? 2 : 1
    (chosen ? LibraryPalette.accent : LibraryPalette.border).setStroke()
    shape.stroke()
    let ink = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: 12, weight: .medium),
               .foregroundColor: chosen ? LibraryPalette.primaryText : LibraryPalette.subtleText]
    let size = (title as NSString).size(withAttributes: ink)
    (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: bounds.height - 14 - size.height / 2), withAttributes: ink)
  }
}
