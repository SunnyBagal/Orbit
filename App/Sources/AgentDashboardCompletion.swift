import AppKit

/// No title, command or summary, even in the accessibility announcement.
struct AgentDashboardCompletion {
  let provider: String
  let success: Bool
  let date: Date
  var heading: String { success ? "Session completed" : "Session failed" }
  var spoken: String { provider + ", " + heading }

  init?(_ s: WatchSession) {
    guard let provider = s.agent, let date = s.finished, s.state == .success || s.state == .failure else { return nil }
    self.provider = provider
    self.date = date
    success = s.state == .success
  }

  @MainActor func panel(in g: NotchGeometry, animated: Bool) -> OrbitPanel {
    let w = min(400, g.screenFrame.width - 38)
    let frame = NSRect(x: g.screenFrame.midX - w / 2 - 19, y: g.notchRect.minY - 64,
                       width: w + 38, height: g.notchRect.height + 64)
    let panel = OrbitPanel.trackingWindow(frame: frame)
    panel.ignoresMouseEvents = true
    let base = NSView(frame: NSRect(origin: .zero, size: frame.size))
    base.wantsLayer = true
    panel.contentView = base
    let shape = CAShapeLayer()
    shape.frame = base.bounds
    shape.fillColor = NSColor.black.cgColor
    base.layer?.backgroundColor = NSColor.black.cgColor
    base.layer?.mask = shape
    let body = NSRect(x: 19, y: 0, width: w, height: frame.height)
    let target = NotchOutline(body: body, corner: 27, flare: 13).path
    if animated { NotchMotion.move(shape, to: target, from: Self.rest(frame: frame, notch: g.notchRect)) }
    else { shape.path = target }
    let content = NotchDrawing { rect in
      let tint = success ? NotchInk.mint : NotchInk.red
      let glyph: StudyIcon = success ? .check : .close
      AgentMark.draw(provider, in: NSRect(x: 0, y: 7, width: 34, height: 34))
      UsageInk.box(NSRect(x: 23, y: 29, width: 16, height: 16), .black, 8)
      UsageInk.box(NSRect(x: 25, y: 31, width: 12, height: 12), tint, 6)
      glyph.draw(in: NSRect(x: 26, y: 32, width: 10, height: 10), color: .black)
      NotchInk.text(heading, 14, 600, .white, x: 48, mid: 15, width: rect.width - 90)
      NotchInk.text(provider, 12, 450, NotchInk.quiet, x: 48, mid: 34, width: rect.width - 90)
      let circle = NSRect(x: rect.width - 31, y: 9, width: 29, height: 29)
      let rim = NSBezierPath(ovalIn: circle)
      rim.lineWidth = 2
      tint.setStroke()
      rim.stroke()
      glyph.draw(in: circle.insetBy(dx: 5, dy: 5), color: tint)
    }
    content.frame = NSRect(x: 37, y: 10, width: w - 36, height: 48)
    content.setAccessibilityElement(true)
    content.setAccessibilityRole(.staticText)
    content.setAccessibilityLabel(spoken)
    base.addSubview(content)
    if animated { content.enterNotch() }
    return panel
  }

  @MainActor private static func rest(frame: NSRect, notch: NSRect) -> CGPath {
    let local = notch.insetBy(dx: -WorkspaceNotch.chipWing, dy: 0).offsetBy(dx: -frame.minX, dy: -frame.minY)
    return NotchOutline(body: local, corner: 12, flare: 0).path
  }

  @MainActor static func retract(_ panel: OrbitPanel, in g: NotchGeometry) {
    guard let base = panel.contentView, let content = base.subviews.first,
          let shape = base.layer?.mask as? CAShapeLayer else { return }
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 1
    fade.toValue = 0
    fade.duration = NotchMotion.contentFadeOut
    content.alphaValue = 0
    content.layer?.add(fade, forKey: "fade")
    NotchMotion.move(shape, to: rest(frame: panel.frame, notch: g.notchRect), timing: NotchMotion.closeTiming)
  }
}
