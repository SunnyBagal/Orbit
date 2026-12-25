import AppKit

@MainActor
enum UsageInk {
  /// The cards of the Agents pages, a lifted one, and the box inside a card.
  static let card = NSColor.study(0x2B2B2E), lifted = NSColor.study(0x47474C), well = NSColor.study(0x1B1B1D)

  static func box(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat = 0) {
    guard !rect.isEmpty else { return }
    color.setFill()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
  }
}

extension NSView {
  /// Draws it again with all that stands in it, after Increase Contrast changed.
  func redrawAll() {
    needsDisplay = true
    subviews.forEach { $0.redrawAll() }
  }
}

final class AgentUsageCanvas: NSView {
  var paint: ((NSRect) -> Void)?
  override var isFlipped: Bool { true }
  override func draw(_ dirtyRect: NSRect) { paint?(bounds) }

  func describe(_ title: String, _ value: String) {
    setAccessibilityElement(true)
    setAccessibilityRole(.image)
    setAccessibilityLabel(title)
    setAccessibilityValue(value)
    needsDisplay = true
  }
}

final class AgentProviderRow: NSButton {
  let name: String
  var paint: ((NSRect, Bool) -> Void)?
  var pick: (() -> Void)?
  var move: ((Int) -> Void)?
  var summary = "" { didSet { needsDisplay = true } }
  override func accessibilityValue() -> Any? { summary }
  var chosen = false
  /// The time in its corner, which goes on while the words stay.
  var time = "" { didSet { if time != oldValue { needsDisplay = true } } }
  /// The command it runs or waits for, and the program that is.
  var command: String? { didSet { if command != oldValue { program = command.flatMap(AgentProgram.init); needsDisplay = true } } }
  private(set) var program: AgentProgram?
  private var hot = false

  init(_ name: String) {
    self.name = name
    super.init(frame: .zero)
    title = ""
    isBordered = false
    target = self
    action = #selector(choose)
    setAccessibilityLabel(name)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }
  @objc private func choose() { pick?() }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { pick != nil && !isBeingClicked }
  override var canBecomeKeyView: Bool { chosen && !isHiddenOrHasHiddenAncestor }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { pick == nil ? .image : .radioButton }
  override func isAccessibilitySelected() -> Bool { chosen }
  override func accessibilityPerformPress() -> Bool {
    guard let pick else { return false }
    pick()
    return true
  }
  override func mouseEntered(with event: NSEvent) { hot = true; needsDisplay = true }
  override func mouseExited(with event: NSEvent) { hot = false; needsDisplay = true }
  override func keyDown(with event: NSEvent) {
    guard event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else { super.keyDown(with: event); return }
    switch event.keyCode {
    case 125: move?(1)
    case 126: move?(-1)
    case 36, 49, 76: pick?()
    default: super.keyDown(with: event)
    }
  }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 10, yRadius: 10).fill() }
  override var focusRingMaskBounds: NSRect { bounds }
  override func draw(_ dirtyRect: NSRect) { paint?(bounds, pick != nil && (hot || isHighlighted)) }
}
