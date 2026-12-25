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
          UsageInk.box(mark, AgentSessionLook.violet, 6)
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
