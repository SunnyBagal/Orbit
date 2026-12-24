import AppKit

/// The logo's ten colours as small icons. One stop for the keyboard, like a segmented control: arrows
/// choose. VoiceOver finds a radio button for each. The chosen one has a ring, a check mark and its name.
final class LogoColourPicker: NSView {
  static let title = "Icon colour"
  private static let tile: CGFloat = 36, step: CGFloat = 48, top: CGFloat = 34

  private let tiles = LogoColour.allCases.map { Tile($0) }
  private let titleLabel = NSTextField(labelWithString: LogoColourPicker.title)
  private let nameLabel = NSTextField(labelWithString: "")
  private let columns: Int

  init(width: CGFloat) {
    let count = LogoColour.allCases.count
    columns = width >= CGFloat(count - 1) * Self.step + Self.tile + 8 ? count : count / 2
    let rows = (count + columns - 1) / columns
    super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.top + CGFloat(rows) * Self.step))
    titleLabel.font = .systemFont(ofSize: 13)
    titleLabel.textColor = LibraryPalette.primaryText
    nameLabel.font = .systemFont(ofSize: 13)
    nameLabel.textColor = LibraryPalette.subtleText
    nameLabel.alignment = .right
    for label in [titleLabel, nameLabel] {
      label.setAccessibilityElement(false) // The group and its value say the same.
      addSubview(label)
    }
    for tile in tiles {
      tile.onChoose = { LogoColour.current = $0 }
      addSubview(tile)
    }
    setAccessibilityElement(true)
    setAccessibilityRole(.radioGroup)
    setAccessibilityLabel(Self.title)
    NotificationCenter.default.addObserver(self, selector: #selector(update), name: LogoColour.didChange, object: nil)
    update()
  }
  required init?(coder: NSCoder) { nil }

  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override var canBecomeKeyView: Bool { true }
  override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
  override func drawFocusRingMask() {
    let r = LibraryTokens.radii.control + 2
    NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
  }

  override func layout() {
    super.layout()
    let rtl = userInterfaceLayoutDirection == .rightToLeft, half = floor(bounds.width / 2)
    titleLabel.frame = NSRect(x: rtl ? half : 0, y: 0, width: half, height: 18)
    nameLabel.frame = NSRect(x: rtl ? 0 : half, y: 0, width: half, height: 18)
    titleLabel.alignment = rtl ? .right : .left
    nameLabel.alignment = rtl ? .left : .right
    for (index, tile) in tiles.enumerated() {
      let x = 4 + CGFloat(index % columns) * Self.step
      tile.frame = NSRect(x: rtl ? bounds.width - x - Self.tile : x, y: Self.top + CGFloat(index / columns) * Self.step,
                          width: Self.tile, height: Self.tile)
    }
  }

  override func keyDown(with event: NSEvent) {
    let forward = userInterfaceLayoutDirection == .rightToLeft ? -1 : 1
    let row = columns == tiles.count ? 1 : columns
    switch event.keyCode {
    case 123: move(by: -forward) // Left
    case 124: move(by: forward) // Right
    case 126: move(by: -row) // Up
    case 125: move(by: row) // Down
    case 49, 36, 76: break // Space, Return: the choice is already made
    default: super.keyDown(with: event)
    }
  }

  private func move(by step: Int) {
    let all = LogoColour.allCases
    guard let index = all.firstIndex(of: .current), all.indices.contains(index + step) else { return }
    LogoColour.current = all[index + step]
  }

  @objc private func update() {
    let current = LogoColour.current
    nameLabel.stringValue = current.title
    for tile in tiles { tile.isChosen = tile.colour == current }
    setAccessibilityValue(current.title)
    NSAccessibility.post(element: self, notification: .valueChanged)
  }

  private final class Tile: NSView {
    let colour: LogoColour
    var onChoose: ((LogoColour) -> Void)?
    var isChosen = false { didSet { if isChosen != oldValue { applyChoice() } } }
    private let ring = CALayer()
    private let check = NSImageView()

    init(_ colour: LogoColour) {
      self.colour = colour
      super.init(frame: .zero)
      wantsLayer = true
      layer?.masksToBounds = false
      toolTip = colour.title
      setAccessibilityElement(true)
      setAccessibilityRole(.radioButton)
      setAccessibilityLabel(colour.title)
      ring.borderWidth = 2
      ring.cornerCurve = .continuous
      ring.cornerRadius = 13
      layer?.addSublayer(ring)
      check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
      check.wantsLayer = true
      check.layer?.cornerRadius = 8
      check.setAccessibilityElement(false)
      addSubview(check)
      applyChoice()
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
      guard let context = NSGraphicsContext.current?.cgContext else { return }
      OrbitLogo.drawIcon(colour, body: bounds, in: context)
    }
    override func layout() {
      super.layout()
      ring.frame = bounds.insetBy(dx: -4, dy: -4)
      check.frame = NSRect(x: bounds.maxX - 9, y: bounds.maxY - 9, width: 16, height: 16)
    }
    private func applyChoice() {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      ring.isHidden = !isChosen
      ring.borderColor = LibraryPalette.accent.cgColor
      check.isHidden = !isChosen
      check.contentTintColor = LibraryPalette.accent
      check.layer?.backgroundColor = LibraryPalette.settingsCard.cgColor
      CATransaction.commit()
      setAccessibilityValue(isChosen ? 1 : 0)
    }

    override func mouseDown(with event: NSEvent) {
      OrbitMotion.animateScale(layer, to: 0.96, duration: OrbitMotion.durationPress)
    }
    override func mouseUp(with event: NSEvent) {
      OrbitMotion.animateScale(layer, to: 1, duration: OrbitMotion.durationQuick, timing: OrbitMotion.easeSmoothOut)
      if bounds.contains(convert(event.locationInWindow, from: nil)) { onChoose?(colour) }
    }
    override func accessibilityPerformPress() -> Bool { onChoose?(colour); return true }
  }
}
