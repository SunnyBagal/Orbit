import AppKit

/// The four pages of the Agents section, on the notch's black. One Tab stop; the arrows move the choice.
final class AgentTabs: NSView {
  final class Tab: NSButton {
    var chosen = false { didSet { needsDisplay = true } }
    /// Something waits behind this tab.
    var asks = false { didSet { if asks != oldValue { needsDisplay = true } } }
    var run: (() -> Void)?
    var step: ((Int) -> Void)?
    private var hot = false
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { !isBeingClicked }
    override var canBecomeKeyView: Bool { chosen && !isHiddenOrHasHiddenAncestor }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func isAccessibilitySelected() -> Bool { chosen }
    override func accessibilityValue() -> Any? { chosen ? 1 : 0 }
    override func accessibilityHelp() -> String? { asks ? "Needs attention" : nil }
    override func accessibilityPerformPress() -> Bool { run?(); return true }
    @objc func fire() { run?() }
    override func mouseEntered(with event: NSEvent) { hot = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hot = false; needsDisplay = true }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() }
    override var focusRingMaskBounds: NSRect { bounds }
    override func keyDown(with event: NSEvent) {
      guard event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else { super.keyDown(with: event); return }
      switch event.keyCode {
      case 123: step?(-1)
      case 124: step?(1)
      case 49: run?()
      default: super.keyDown(with: event)
      }
    }
    override func draw(_ dirtyRect: NSRect) {
      if chosen { UsageInk.box(bounds, .study(0x5C5C62), bounds.height / 2) }
      NotchInk.text(title, 12.25, 550, chosen || hot ? .white : .study(0xB4B4BB), x: 0, mid: bounds.midY, width: bounds.width, align: .center)
      if asks { UsageInk.box(NSRect(x: bounds.maxX - 9, y: 3, width: 6, height: 6), NotchInk.orange, 3) }
    }
  }

  private(set) var tabs: [Tab] = []
  var picked: ((Int) -> Void)?
  var selected = 0 { didSet { for (i, tab) in tabs.enumerated() { tab.chosen = i == selected } } }
  override var isFlipped: Bool { true }

  init(_ titles: [String]) {
    super.init(frame: .zero)
    wantsLayer = true
    setAccessibilityElement(true)
    setAccessibilityRole(.radioGroup)
    setAccessibilityLabel("Agents pages")
    for (i, title) in titles.enumerated() {
      let tab = Tab()
      tab.title = title
      tab.isBordered = false
      tab.setButtonType(.momentaryChange)
      tab.target = tab
      tab.action = #selector(Tab.fire)
      tab.setAccessibilityLabel(title)
      tab.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: tab, userInfo: nil))
      tab.run = { [weak self] in self?.picked?(i) }
      tab.step = { [weak self] d in
        guard let self, tabs.indices.contains(i + d) else { return }
        window?.makeFirstResponder(tabs[i + d])
        picked?(i + d)
      }
      tabs.append(tab)
      addSubview(tab)
    }
    selected = 0
    tabs.first?.chosen = true
  }
  required init?(coder: NSCoder) { nil }

  static let height: CGFloat = 31
  var naturalWidth: CGFloat { tabs.reduce(7) { $0 + width(of: $1) } }
  private func width(of tab: Tab) -> CGFloat { Study.width(tab.title, .study(12.25, 550)) + 25 }
  override func layout() {
    super.layout()
    var x: CGFloat = 3.5
    for tab in tabs {
      tab.frame = NSRect(x: x, y: 3.5, width: width(of: tab), height: bounds.height - 7)
      x = tab.frame.maxX
    }
  }
  override func draw(_ dirtyRect: NSRect) {
    UsageInk.box(bounds, .study(0x2B2B2E), bounds.height / 2)
    let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
    NSColor.white.withAlphaComponent(0.09).setStroke()
    rim.stroke()
  }
}
