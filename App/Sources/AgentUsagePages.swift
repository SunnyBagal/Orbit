import AppKit

/// A quota is one provider snapshot, never a sum across watches. Don't carry an
/// expired percentage into the next window or borrow dates from another watch.
struct AgentQuota {
  let updated: Date?
  let period: String?
  let remaining: Int?
  let seconds: TimeInterval?
  let elapsed: Double?

  init(_ details: AgentDetails?, updated: Date?, now: Date) {
    self.updated = details == nil ? nil : updated
    let stamp = now.timeIntervalSince1970
    let end = details?.resets.map { Double($0) }
    let start = details?.periodStarted.map { Double($0) }
    let current = (end.map { $0 > stamp } ?? true) && (start.map { $0 <= stamp } ?? true)
    remaining = current ? details?.remaining : nil
    period = current ? details?.period : nil
    seconds = current ? end.map { $0 - stamp } : nil
    if let start, let end, start < stamp, stamp < end, remaining != nil {
      elapsed = (stamp - start) / (end - start)
    } else { elapsed = nil }
  }
}

@MainActor
enum UsageInk {
  static func tint(_ name: String, _ palette: StudyPalette) -> NSColor {
    switch name.lowercased() {
    case "claude": palette.isLight ? .study(0xB4431D) : NotchInk.orange
    case "codex": .study(palette.isLight ? 0x245DC6 : 0x87B9FF)
    case "gemini": .study(palette.isLight ? 0x7648C4 : 0xCA9CFF)
    case "other": palette.dim
    default: palette.isLight ? .study(0x007753) : NotchInk.mint
    }
  }

  static func box(_ rect: NSRect, _ color: NSColor, _ radius: CGFloat = 0) {
    guard !rect.isEmpty else { return }
    color.setFill()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
  }

  static func meter(_ rect: NSRect, fraction: Double, tint: NSColor, track: NSColor) {
    let count = max(1, Int(rect.width / (rect.height > 5 ? 5 : 4)))
    let step = rect.width / CGFloat(count)
    for i in 0..<count {
      let bar = NSRect(x: rect.minX + CGFloat(i) * step, y: rect.minY, width: step - 1.5, height: rect.height)
      box(bar, track, 1)
      let fill = min(1, max(0, CGFloat(fraction) * CGFloat(count) - CGFloat(i)))
      box(NSRect(x: bar.minX, y: bar.minY, width: bar.width * fill, height: bar.height), tint, 1)
    }
  }
}

class AgentUsageCanvas: NSView {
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

/// Fixed controls and a separately scrolling provider column. A very short or
/// narrow screen can pan the whole body without scaling down hit targets.
class AgentUsageBody: NSScrollView {
  let palette: StudyPalette
  let hub: OrbitWorkspace
  let canvas = AgentUsageCanvas(), detail = AgentUsageCanvas()
  private let list = NSScrollView(), column = AgentUsageCanvas()
  private let empty = AgentUsageCanvas()
  private(set) var rows: [AgentProviderRow] = []
  private(set) var quotas: [String: AgentQuota] = [:]
  private(set) var now = Date()
  var footer: CGFloat { 0 }

  init(palette: StudyPalette, hub: OrbitWorkspace) {
    self.palette = palette
    self.hub = hub
    super.init(frame: .zero)
    for scroll in [self, list] {
      scroll.drawsBackground = false
      scroll.hasVerticalScroller = true
      scroll.autohidesScrollers = true
      scroll.scrollerStyle = .overlay
    }
    hasHorizontalScroller = true
    documentView = canvas
    list.documentView = column
    canvas.addSubview(list)
    canvas.addSubview(detail)
    column.addSubview(empty)
    empty.describe("Providers", "Unavailable")
    empty.paint = { rect in
      NotchInk.text("No agents watched", 12, 500, palette.dim, x: 0, mid: rect.midY, width: rect.width, align: .center)
    }
  }
  required init?(coder: NSCoder) { nil }

  func update(now: Date) {
    self.now = now
    let groups = Dictionary(grouping: hub.data.sessions.compactMap { session in
      session.agent.map { (name: $0, id: session.id) }
    }, by: \.name)
    quotas = groups.mapValues { watches in
      // A second watch reporting only tokens mustn't hide a quota from the first.
      let reports = watches.filter { hub.agents.details[$0.id]?.remaining != nil }
      let latest = (reports.isEmpty ? watches : reports).max {
        (hub.agents.updated[$0.id] ?? .distantPast) < (hub.agents.updated[$1.id] ?? .distantPast)
      }
      let id = latest?.id
      return AgentQuota(id.flatMap { hub.agents.details[$0] }, updated: id.flatMap { hub.agents.updated[$0] }, now: now)
    }
    // A newly started session may be inserted at index zero on every update.
    // Preserve the existing provider order and append only genuinely new names.
    let names = Set(rows.map(\.name))
    if names != Set(groups.keys) {
      rows.removeAll { row in
        guard groups[row.name] == nil else { return false }
        row.removeFromSuperview()
        return true
      }
      for name in groups.keys.sorted() where !names.contains(name) {
        let row = AgentProviderRow(name)
        column.addSubview(row)
        rows.append(row)
      }
      needsLayout = true
    }
    empty.isHidden = !rows.isEmpty
    render()
  }

  func render() {}
  func arrange(_ left: NSRect, _ right: NSRect) {}

  override func layout() {
    super.layout()
    let w = max(470, contentSize.width), h = max(196, contentSize.height)
    canvas.setFrameSize(NSSize(width: w, height: h))
    let left = NSRect(x: 0, y: 0, width: floor(w * 0.326), height: h)
    let x = left.maxX + (w < 560 ? 8 : 12)
    detail.frame = NSRect(x: x, y: 0, width: w - x, height: h)
    list.frame = NSRect(x: 0, y: 0, width: left.width, height: h - footer)
    let stride = min(58, max(46, (list.frame.height + 6) / 5))
    column.setFrameSize(NSSize(width: list.contentSize.width, height: max(list.frame.height, CGFloat(rows.count) * stride - 6)))
    empty.frame = NSRect(x: 0, y: 0, width: column.bounds.width, height: 44)
    for (i, row) in rows.enumerated() {
      row.frame = NSRect(x: 0, y: CGFloat(i) * stride, width: column.bounds.width, height: stride - 6)
    }
    arrange(left, detail.frame)
  }
}
