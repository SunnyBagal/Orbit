import AppKit

/// Progress is a reported prefix. A missing count leaves all steps unmarked.
final class AgentDashboardPlan: NSScrollView {
  private let column = AgentUsageCanvas()
  private var rows: [AgentUsageCanvas] = []
  private var watch: UUID?
  private var steps: [String] = []
  private(set) var completed: Int?
  private var working = false

  init() {
    super.init(frame: .zero)
    drawsBackground = false
    hasVerticalScroller = true
    scrollerStyle = .overlay
    autohidesScrollers = true
    documentView = column
  }
  required init?(coder: NSCoder) { nil }

  func update(id: UUID, steps: [String], completed: Int?, working: Bool) {
    let changed = watch != id || steps != self.steps
    guard changed || self.completed != completed || self.working != working else { return }
    self.working = working
    let previous = changed ? nil : self.completed
    watch = id
    self.steps = steps
    self.completed = completed
    if changed {
      rows.forEach { $0.removeFromSuperview() }
      rows = steps.map { _ in
        let row = AgentUsageCanvas()
        row.wantsLayer = true
        column.addSubview(row)
        return row
      }
      needsLayout = true
      layoutSubtreeIfNeeded()
      column.scroll(.zero)
    }
    for (i, row) in rows.enumerated() {
      let done = i < (completed ?? 0), current = working && completed == i, step = steps[i]
      row.describe(step, done ? "Complete" : current ? "Current" : "Unchecked")
      row.paint = { rect in
        let mark = NSRect(x: 0, y: 6, width: 12, height: 12)
        if done || current {
          UsageInk.box(mark, NotchInk.mint, 6)
          (done ? StudyIcon.check : .right).draw(in: mark.insetBy(dx: 1.5, dy: 1.5), color: .black)
        } else {
          NotchInk.quiet.setStroke()
          NSBezierPath(ovalIn: mark.insetBy(dx: 1, dy: 1)).stroke()
        }
        NotchInk.text(step, 12, current ? 600 : 450, done ? .study(0x85858D) : current ? .white : NotchInk.quiet,
                      x: 20, mid: 12, width: rect.width - 28)
      }
      if let previous, previous != completed, i >= previous, done || current, !isHiddenOrHasHiddenAncestor, !OrbitMotion.reduceMotion {
        row.enterNotch()
      }
    }
    if !rows.isEmpty, changed || previous != completed {
      rows[min(completed ?? 0, rows.count - 1)].scrollToVisible(NSRect(x: 0, y: 0, width: 1, height: 24))
    }
  }

  override func layout() {
    super.layout()
    column.setFrameSize(NSSize(width: contentSize.width, height: max(contentSize.height, CGFloat(rows.count) * 24)))
    for (i, row) in rows.enumerated() {
      row.frame = NSRect(x: 0, y: CGFloat(i) * 24, width: column.frame.width, height: 24)
    }
  }
}

/// Decorative dots indicate activity, never a sampled usage series.
final class AgentActivityDots: NSView {
  private let spinner: Bool
  private let dots: NotchDrawing
  private var active = false

  init(spinner: Bool) {
    self.spinner = spinner
    dots = NotchDrawing { rect in
      if spinner {
        Self.ring(center: NSPoint(x: rect.midX, y: rect.midY), radius: 6, tint: NotchInk.mint)
      } else {
        for i in 0...Int(rect.width / 6) {
          for j in 0..<3 {
            let opacity = CGFloat(2 + (i * 7 + j * 5 + i * j) % 10) / 15
            UsageInk.box(NSRect(x: CGFloat(i * 6), y: CGFloat(j * 5), width: 2, height: 2),
                         NotchInk.mint.withAlphaComponent(opacity), 0.5)
          }
        }
      }
    }
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    addSubview(dots)
    setAccessibilityElement(false)
  }
  required init?(coder: NSCoder) { nil }

  static func ring(center: NSPoint, radius: CGFloat, tint: NSColor) {
    for i in 0..<12 {
      let angle = CGFloat(i) * .pi / 6
      let r: CGFloat = radius / 6
      UsageInk.box(NSRect(x: center.x + cos(angle) * radius - r, y: center.y + sin(angle) * radius - r,
                          width: 2 * r, height: 2 * r), tint.withAlphaComponent(CGFloat(i + 3) / 14), r)
    }
  }

  override func layout() {
    super.layout()
    dots.frame = NSRect(x: 0, y: 0, width: bounds.width + (spinner ? 0 : 60), height: bounds.height)
    if spinner, let layer = dots.layer {
      layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
      layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }
  }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); update(active) }

  func update(_ running: Bool) {
    active = running
    isHidden = !running
    guard let layer = dots.layer else { return }
    guard window != nil, running, !OrbitMotion.reduceMotion else {
      layer.removeAnimation(forKey: "activity")
      return
    }
    guard layer.animation(forKey: "activity") == nil else { return }
    let animation = CABasicAnimation(keyPath: spinner ? "transform.rotation.z" : "transform.translation.x")
    animation.fromValue = 0
    animation.toValue = spinner ? Double.pi * 2 : -60
    animation.duration = spinner ? 1.4 : 2.8
    animation.repeatCount = .infinity
    layer.add(animation, forKey: "activity")
  }
}
