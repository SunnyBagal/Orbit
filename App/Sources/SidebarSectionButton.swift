import AppKit

/// A source-list disclosure header with native keyboard and accessibility actions.
final class SidebarSectionButton: NSControl {
  let section: String
  private let label = NSTextField(labelWithString: "")
  private let chevron = CAShapeLayer()
  var reduceMotionProvider: () -> Bool = { OrbitMotion.reduceMotion }
  private(set) var expanded = true
  var onSetExpanded: ((Bool) -> Void)?
  var palette: StudyPalette?
  static let animationDuration: TimeInterval = 0.18

  init(section: String) {
    self.section = section
    super.init(frame: .zero)
    wantsLayer = true
    label.stringValue = section
    label.font = .systemFont(ofSize: 12, weight: .medium)
    label.setAccessibilityElement(false)
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 4, y: 2))
    path.addLine(to: CGPoint(x: 8, y: 6))
    path.addLine(to: CGPoint(x: 4, y: 10))
    chevron.path = path
    chevron.bounds = CGRect(x: 0, y: 0, width: 12, height: 12)
    chevron.fillColor = nil
    chevron.lineWidth = 1.5
    chevron.lineCap = .round
    chevron.lineJoin = .round
    addSubview(label)
    layer?.addSublayer(chevron)
  }

  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override var canBecomeKeyView: Bool { true }
  override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
  }

  func setExpanded(_ value: Bool, animated: Bool) {
    let changed = expanded != value
    expanded = value
    Study.set(label, section, 12, 620, palette?.sideDim ?? LibraryPalette.subtleText)
    chevron.strokeColor = (palette?.muted ?? LibraryPalette.mutedText).cgColor
    let angle = value ? CGFloat.pi / 2 : 0
    let from = chevron.presentation()?.value(forKeyPath: "transform.rotation.z")
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    chevron.setValue(angle, forKeyPath: "transform.rotation.z")
    CATransaction.commit()
    if changed && animated && !reduceMotionProvider() {
      let animation = CABasicAnimation(keyPath: "transform.rotation.z")
      animation.fromValue = from ?? (value ? 0 : CGFloat.pi / 2)
      animation.toValue = angle
      animation.duration = Self.animationDuration
      animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
      chevron.add(animation, forKey: "disclosure")
    } else if reduceMotionProvider() {
      chevron.removeAllAnimations()
    }
    if changed { NSAccessibility.post(element: self, notification: .valueChanged) }
  }

  override func layout() {
    super.layout()
    label.frame = NSRect(x: 10, y: 5, width: max(0, bounds.width - 38), height: 18)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    chevron.position = CGPoint(x: bounds.width - 16, y: 14)
    CATransaction.commit()
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    onSetExpanded?(!expanded)
  }
  override func keyDown(with event: NSEvent) {
    guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
      return super.keyDown(with: event)
    }
    let rtl = userInterfaceLayoutDirection == .rightToLeft
    switch event.keyCode {
    case 49, 36, 76: onSetExpanded?(!expanded)
    case 123: // Left collapses in LTR, expands in RTL
      if rtl { if !expanded { onSetExpanded?(true) } } else { if expanded { onSetExpanded?(false) } }
    case 124: // Right expands in LTR, collapses in RTL
      if rtl { if expanded { onSetExpanded?(false) } } else { if !expanded { onSetExpanded?(true) } }
    default: super.keyDown(with: event)
    }
  }

  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .disclosureTriangle }
  override func accessibilityLabel() -> String? { section }
  override func accessibilityValue() -> Any? { NSNumber(value: expanded) }
  override func isAccessibilityExpanded() -> Bool { expanded }
  override func accessibilityPerformPress() -> Bool {
    onSetExpanded?(!expanded)
    return true
  }
}
