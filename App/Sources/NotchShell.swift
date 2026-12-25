import AppKit
import QuartzCore

/// The shape the panels live in: it hangs from the top edge of the screen like the notch itself,
/// with a small concave curve where it leaves that edge and wide round corners at the bottom.
///
/// Both curves are quarter circles, as in the approved Classic study: 19 pt where the shape meets
/// the menu bar and 38 pt below. The handle is the usual cubic stand-in for a circle.
struct NotchOutline: Equatable {
  static let cornerExtent: CGFloat = 38
  static let flareExtent: CGFloat = 19
  /// The shape at rest, around the hardware notch.
  static let restingCorner: CGFloat = 12
  private static let handle: CGFloat = 0.5523

  /// The straight-sided part, flares excluded. Its top edge is the screen's.
  var body: CGRect
  var corner: CGFloat = cornerExtent
  var flare: CGFloat = flareExtent

  /// Open: the panels plus the menu-bar strip above them.
  static func open(_ geometry: NotchGeometry) -> NotchOutline { NotchOutline(body: geometry.shellRect) }

  /// Closed: the hardware notch, so the shape grows out of it and vanishes into it. A screen
  /// without one has nothing to hide behind, so there the shape flattens into the top edge.
  static func closed(_ geometry: NotchGeometry, hasNotch: Bool) -> NotchOutline {
    var body = geometry.notchRect
    if !hasNotch { body = CGRect(x: body.minX, y: body.maxY, width: body.width, height: 0) }
    return NotchOutline(body: body, corner: hasNotch ? restingCorner : 0, flare: 0)
  }

  func offsetBy(dx: CGFloat, dy: CGFloat) -> NotchOutline {
    NotchOutline(body: body.offsetBy(dx: dx, dy: dy), corner: corner, flare: flare)
  }

  /// Always the same elements in the same order, so any two outlines interpolate.
  var path: CGPath {
    let corner = max(0, min(self.corner, body.width / 2, body.height))
    let flare = max(0, min(self.flare, body.height - corner))
    let c = corner * (1 - Self.handle), f = flare * (1 - Self.handle)
    let path = CGMutablePath()
    path.move(to: CGPoint(x: body.minX - flare, y: body.maxY))
    path.addCurve(to: CGPoint(x: body.minX, y: body.maxY - flare),
                  control1: CGPoint(x: body.minX - f, y: body.maxY),
                  control2: CGPoint(x: body.minX, y: body.maxY - f))
    path.addLine(to: CGPoint(x: body.minX, y: body.minY + corner))
    path.addCurve(to: CGPoint(x: body.minX + corner, y: body.minY),
                  control1: CGPoint(x: body.minX, y: body.minY + c),
                  control2: CGPoint(x: body.minX + c, y: body.minY))
    path.addLine(to: CGPoint(x: body.maxX - corner, y: body.minY))
    path.addCurve(to: CGPoint(x: body.maxX, y: body.minY + corner),
                  control1: CGPoint(x: body.maxX - c, y: body.minY),
                  control2: CGPoint(x: body.maxX, y: body.minY + c))
    path.addLine(to: CGPoint(x: body.maxX, y: body.maxY - flare))
    path.addCurve(to: CGPoint(x: body.maxX + flare, y: body.maxY),
                  control1: CGPoint(x: body.maxX, y: body.maxY - f),
                  control2: CGPoint(x: body.maxX + f, y: body.maxY))
    path.closeSubpath()
    return path
  }
}

/// The study's motion: the shape travels fast, settles softly a hair past its size, and turns
/// round from wherever it is when the destination changes mid-flight.
enum NotchMotion {
  static let duration: CFTimeInterval = 0.265
  static let cornerDuration: CFTimeInterval = 0.2
  nonisolated(unsafe) static let timing = CAMediaTimingFunction(controlPoints: 0.21, 0.93, 0.27, 1.02)
  /// New content is there to read long before the shape has settled.
  static let contentFadeIn: CFTimeInterval = 0.10
  static let contentFadeOut: CFTimeInterval = 0.10
  static let contentRise: CGFloat = 5
  static let contentScale: CGFloat = 0.985

  /// Sets a path, moving from what is on screen now (or from `start`).
  @MainActor
  /// Closing settles without passing its size: past it, the shape would sink inside the notch.
  static let closeTiming = CAMediaTimingFunction(controlPoints: 0.21, 0.93, 0.27, 1)

  static func move(_ layer: CALayer, _ key: String = "path", to path: CGPath, from start: CGPath? = nil, timing: CAMediaTimingFunction = timing,
                   duration: CFTimeInterval = duration) {
    let shown = (layer.presentation() ?? layer).value(forKey: key)
    let move = CABasicAnimation(keyPath: key)
    move.fromValue = start ?? shown
    move.toValue = path
    move.duration = duration
    move.timingFunction = timing
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.setValue(path, forKey: key)
    CATransaction.commit()
    layer.addLeaving(move, forKey: "notch-path")
  }
}

/// The window that draws the shape behind the two panels: the strip over the menu bar, the flares
/// and the bottom corners. The panels stay separate 440 pt windows on top of it. It never takes
/// focus, lets clicks through wherever it is clear (`ignoresMouseEvents` must stay unset for that:
/// assigning even `false` makes a window take clicks on its transparent parts), owns no bitmap (one shape layer), and is on screen only while Orbit is open or closing.
/// The window is as large as the largest destination and never changes size, so moving between
/// destinations is one shape changing, not a window being replaced.
@MainActor
final class NotchShell {
  /// Room for the curves and for the small overshoot.
  private static let margin: CGFloat = 43
  private static let largest = NSSize(width: 1080, height: 760)

  private let shape = CAShapeLayer()
  /// The curve of the shape's running move (probes).
  var probeMoveTiming: CAMediaTimingFunction? { shape.animation(forKey: "notch-path")?.timingFunction }
  private let strip = HoverTrackingView()
  private var window: OrbitPanel?
  /// The soft shadow has a window of its own that takes no clicks: drawn in the shape's window, its
  /// faint pixels would catch clicks meant for what is behind Orbit.
  private var shadowWindow: OrbitPanel?
  private let shadow = CALayer()
  private var geometry: NotchGeometry?
  private var hasNotch = true
  var fill = NSColor.black {
    didSet { shape.fillColor = fill.cgColor }
  }
  /// Counts opens and closes, so a finished close never hides a newer open.
  private var generation = 0

  /// The pointer crossed the edge of the strip above the panels (screen coordinates).
  var onBoundary: ((NSPoint) -> Void)?
  /// The shape has left the screen.
  var onClosed: (() -> Void)?
  var isVisible: Bool { window?.isVisible ?? false }
  /// The shape as last set, in screen coordinates (probes).
  var outlinePath: CGPath? { shape.path }
  var shellWindow: NSWindow? { window }

  static func frame(for geometry: NotchGeometry) -> NSRect {
    let body = geometry.shellRect, width = max(largest.width, body.width) + 2 * margin
    let height = max(min(largest.height, geometry.screenFrame.height - 8), body.height + margin)
    // Whole points: AppKit rounds a window's frame, which would shift the shape off the panels.
    return NSRect(x: body.midX - width / 2, y: body.maxY - height, width: width, height: height).integral
  }

  /// The shape as it is on screen this instant, in screen coordinates. Nil when nothing is shown.
  var presented: CGPath? {
    guard let window, window.isVisible, let path = (shape.presentation() ?? shape).path else { return nil }
    var move = CGAffineTransform(translationX: window.frame.minX, y: window.frame.minY)
    return path.copy(using: &move)
  }

  private func makeShadow(frame: NSRect) -> OrbitPanel {
    let window = OrbitPanel.shellWindow(frame: frame)
    window.ignoresMouseEvents = true
    let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
    content.wantsLayer = true
    content.setAccessibilityElement(false)
    shadow.frame = content.bounds
    shadow.shadowColor = NSColor.study(0x070720).cgColor
    shadow.shadowRadius = 23
    shadow.shadowOffset = CGSize(width: 0, height: -14)
    shadow.shadowOpacity = 0
    content.layer?.addSublayer(shadow)
    window.contentView = content
    return window
  }

  private func setShadow(_ opacity: Float, animated: Bool) {
    let shown = (shadow.presentation() ?? shadow).shadowOpacity
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    shadow.shadowOpacity = opacity
    CATransaction.commit()
    guard animated else { shadow.removeAnimation(forKey: "fade"); return }
    let fade = CABasicAnimation(keyPath: "shadowOpacity")
    fade.fromValue = shown
    fade.toValue = opacity
    fade.duration = NotchMotion.duration
    shadow.add(fade, forKey: "fade")
  }

  private func makeWindow(frame: NSRect) -> OrbitPanel {
    let window = OrbitPanel.shellWindow(frame: frame)
    let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
    content.wantsLayer = true
    content.layerContentsRedrawPolicy = .never
    shape.fillColor = fill.cgColor
    shape.actions = ["path": NSNull(), "fillColor": NSNull()]
    content.layer?.addSublayer(shape)
    strip.onBoundary = { [weak self] point, _ in self?.onBoundary?(point) }
    content.addSubview(strip)
    content.setAccessibilityElement(false)
    window.contentView = content
    return window
  }

  /// Shows the shape and grows it to the panels' size. Call before ordering the panels front.
  func open(in geometry: NotchGeometry, hasNotch: Bool, animated: Bool) {
    generation += 1
    let frame = Self.frame(for: geometry)
    let window = self.window ?? makeWindow(frame: frame)
    self.window = window
    let resumes = window.isVisible && window.frame == frame
    self.geometry = geometry
    self.hasNotch = hasNotch
    window.setFrame(frame, display: false)
    window.alphaValue = 1
    let body = geometry.shellRect
    strip.frame = NSRect(x: body.minX - frame.minX, y: geometry.notchRect.minY - frame.minY,
                         width: body.width, height: geometry.notchRect.height)
    let target = local(.open(geometry)), shadowWindow = self.shadowWindow ?? makeShadow(frame: frame)
    self.shadowWindow = shadowWindow
    shadowWindow.setFrame(frame, display: false)
    shadow.frame = CGRect(origin: .zero, size: frame.size)
    if animated {
      let start = resumes ? nil : local(.closed(geometry, hasNotch: hasNotch))
      NotchMotion.move(shape, to: target, from: start)
      NotchMotion.move(shadow, "shadowPath", to: target, from: start)
    } else {
      shape.removeAllAnimations()
      shadow.removeAllAnimations()
      shape.path = target
      shadow.shadowPath = target
    }
    setShadow(0.24, animated: animated && !resumes)
    window.orderFrontRegardless()
    shadowWindow.order(.below, relativeTo: window.windowNumber)
  }

  /// Shrinks the shape back into the notch, then takes the window off screen.
  func close(animated: Bool) {
    generation += 1
    guard let window, window.isVisible, let geometry else { return }
    guard animated else {
      shape.removeAllAnimations()
      window.orderOut(nil)
      shadowWindow?.orderOut(nil)
      onClosed?()
      return
    }
    let closing = generation
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == closing else { return }
        self.window?.orderOut(nil)
        self.shadowWindow?.orderOut(nil)
        self.onClosed?()
      }
    }
    let rest = local(.closed(geometry, hasNotch: hasNotch))
    NotchMotion.move(shape, to: rest, timing: NotchMotion.closeTiming)
    NotchMotion.move(shadow, "shadowPath", to: rest, timing: NotchMotion.closeTiming)
    setShadow(0, animated: true)
    CATransaction.commit()
  }

  private func local(_ outline: NotchOutline) -> CGPath {
    guard let window else { return outline.path }
    return outline.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY).path
  }
}

extension OrbitPanel {
  /// Reveals this panel with the shape: its mask follows the shape from where it is now while its
  /// content fades into place. The window itself is full size from the first frame.
  func reveal(in geometry: NotchGeometry, hasNotch: Bool, animated: Bool, from shown: CGPath? = nil) {
    guard let content = contentView, let layer = content.layer else { return }
    let mask = layer.mask as? CAShapeLayer ?? CAShapeLayer()
    mask.actions = ["path": NSNull()]
    layer.mask = mask
    let open = NotchOutline.open(geometry).offsetBy(dx: -frame.minX, dy: -frame.minY).path
    guard animated else {
      mask.removeAllAnimations()
      mask.path = open
      return
    }
    var shift = CGAffineTransform(translationX: -frame.minX, y: -frame.minY)
    let start = shown?.copy(using: &shift)
      ?? NotchOutline.closed(geometry, hasNotch: hasNotch).offsetBy(dx: -frame.minX, dy: -frame.minY).path
    NotchMotion.move(mask, to: open, from: start)
    for view in content.subviews where !(view is HoverTrackingView) { view.enterNotch() }
  }

  /// Fades the panel out ahead of the shrinking shape.
  func fadeContentOut() {
    guard let layer = contentView?.layer else { return }
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = layer.presentation()?.opacity ?? 1
    fade.toValue = 0
    fade.duration = NotchMotion.contentFadeOut
    fade.fillMode = .forwards
    fade.isRemovedOnCompletion = false
    fade.timingFunction = OrbitMotion.easeOut
    layer.add(fade, forKey: "notch-fade-out")
  }

  func resetFade() { contentView?.layer?.removeAnimation(forKey: "notch-fade-out") }
}

extension CALayer {
  /// Adds an animation and takes it away at its own end. Core Animation can leave an ended one on its layer until
  /// something else changes. One that has replaced it under the same key stays.
  func addLeaving(_ animation: CAAnimation, forKey key: String) {
    var added: CAAnimation?
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      if let self, let added, self.animation(forKey: key) === added { removeAnimation(forKey: key) }
    }
    add(animation, forKey: key)
    added = self.animation(forKey: key)
    CATransaction.commit()
  }
}

extension NSView {
  /// The entrance: from nearly clear, 5 pt high and a touch small. Never blurred, so the words can be read on the way.
  /// Reduce Motion: it is just there.
  func enterNotch(reduceMotion: Bool = OrbitMotion.reduceMotion) {
    guard !reduceMotion, let layer, bounds.width > 0 else { return }
    let rise = superview?.isFlipped == true ? -NotchMotion.contentRise : NotchMotion.contentRise, scale = NotchMotion.contentScale
    // Scaled about the middle whatever the layer's anchor is.
    let dx = layer.bounds.width * (0.5 - layer.anchorPoint.x), dy = layer.bounds.height * (0.5 - layer.anchorPoint.y)
    var from = CATransform3DMakeTranslation(dx, dy + rise, 0)
    from = CATransform3DScale(from, scale, scale, 1)
    from = CATransform3DTranslate(from, -dx, -dy, 0)
    func animate(_ key: String, _ from: Any, _ to: Any) {
      let a = CABasicAnimation(keyPath: key)
      a.fromValue = from
      a.toValue = to
      a.duration = NotchMotion.contentFadeIn
      a.timingFunction = CAMediaTimingFunction(name: .easeOut)
      layer.addLeaving(a, forKey: "notch-enter-" + key)
    }
    animate("opacity", 0.05, layer.opacity)
    animate("transform", from, CATransform3DIdentity)
  }
}
