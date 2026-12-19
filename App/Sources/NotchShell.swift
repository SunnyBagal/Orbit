import AppKit
import QuartzCore

/// The shape the panels live in, black unless another background is picked: it hangs from the top edge of the screen like the notch
/// itself, flares outward where it meets that edge, and rounds off at the bottom.
///
/// Both curves are one cubic, fitted to the owner's reference recording (traced points are
/// within 0.6 pt, 0.8 pt beside the bezel): the bottom corner spans 48.6 pt and the flare 37.8 pt, with the control points
/// two thirds of the way to the corner, slightly softer than a 41 pt and a 31 pt circle.
struct NotchOutline: Equatable {
  static let cornerExtent: CGFloat = 48.6
  static let flareExtent: CGFloat = 37.8
  private static let handle: CGFloat = 2.0 / 3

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
    return NotchOutline(body: body, corner: hasNotch ? 10 : 0, flare: 0)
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

/// The shape's springs, timed from the same recording: opening peaks about 0.37 s in, 1.5 % past
/// its size; closing takes about 0.35 s and never bounces.
struct NotchMotion {
  let stiffness: CGFloat
  let damping: CGFloat

  static let open = NotchMotion(stiffness: 200, damping: 22.7)
  static let close = NotchMotion(stiffness: 290, damping: 34)
  /// How long content fades, and how long it waits for the shape to make room.
  static let contentFadeIn: CFTimeInterval = 0.22
  static let contentDelay: CFTimeInterval = 0.07
  static let contentFadeOut: CFTimeInterval = 0.10

  func apply(to spring: CASpringAnimation) {
    spring.mass = 1
    spring.stiffness = stiffness
    spring.damping = damping
    spring.duration = min(spring.settlingDuration, 0.8)
  }

  /// Sets `layer.path`, springing from what is on screen now (or from `start`).
  @MainActor
  func move(_ layer: CAShapeLayer, to path: CGPath, from start: CGPath? = nil) {
    let spring = CASpringAnimation(keyPath: "path")
    spring.fromValue = start ?? layer.presentation()?.path ?? layer.path
    spring.toValue = path
    apply(to: spring)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.path = path
    CATransaction.commit()
    layer.add(spring, forKey: "notch-path")
  }
}

/// The window that draws the shape behind the two panels: the strip over the menu bar, the flares
/// and the bottom corners. The panels stay separate 440 pt windows on top of it. It never takes
/// focus, lets clicks through wherever it is clear (`ignoresMouseEvents` must stay unset for that:
/// assigning even `false` makes a window take clicks on its transparent parts), owns no bitmap (one shape layer), and is on screen only while Orbit is open or closing.
@MainActor
final class NotchShell {
  /// Room for the spring to overshoot.
  private static let overshoot: CGFloat = 24

  private let shape = CAShapeLayer()
  private let strip = HoverTrackingView()
  private var window: OrbitPanel?
  private var geometry: NotchGeometry?
  private var hasNotch = true
  var fill = NSColor.black {
    didSet { shape.fillColor = fill.cgColor }
  }
  /// Counts opens and closes, so a finished close never hides a newer open.
  private var generation = 0

  /// The pointer crossed the edge of the strip above the panels (screen coordinates).
  var onBoundary: ((NSPoint) -> Void)?
  var isVisible: Bool { window?.isVisible ?? false }
  /// The shape as last set, in screen coordinates (probes).
  var outlinePath: CGPath? { shape.path }
  var shellWindow: NSWindow? { window }

  static func frame(for geometry: NotchGeometry) -> NSRect {
    let body = geometry.shellRect
    let side = NotchOutline.flareExtent + overshoot
    // Whole points: AppKit rounds a window's frame, which would shift the shape off the panels.
    return NSRect(x: body.minX - side, y: body.minY - overshoot,
                  width: body.width + 2 * side, height: body.height + overshoot).integral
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
    let target = local(.open(geometry))
    if animated {
      NotchMotion.open.move(shape, to: target, from: resumes ? nil : local(.closed(geometry, hasNotch: hasNotch)))
    } else {
      shape.removeAllAnimations()
      shape.path = target
    }
    window.orderFrontRegardless()
  }

  /// Shrinks the shape back into the notch, then takes the window off screen.
  func close(animated: Bool) {
    generation += 1
    guard let window, window.isVisible, let geometry else { return }
    guard animated else {
      shape.removeAllAnimations()
      window.orderOut(nil)
      return
    }
    let closing = generation
    CATransaction.begin()
    CATransaction.setCompletionBlock { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.generation == closing else { return }
        self.window?.orderOut(nil)
      }
    }
    NotchMotion.close.move(shape, to: local(.closed(geometry, hasNotch: hasNotch)))
    CATransaction.commit()
  }

  private func local(_ outline: NotchOutline) -> CGPath {
    guard let window else { return outline.path }
    return outline.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY).path
  }
}

extension OrbitPanel {
  /// Reveals this panel with the shape: its mask grows on the shape's spring while its content
  /// fades in and settles. The window itself is full size from the first frame.
  func reveal(in geometry: NotchGeometry, hasNotch: Bool, animated: Bool) {
    guard let content = contentView, let layer = content.layer else { return }
    let mask = layer.mask as? CAShapeLayer ?? CAShapeLayer()
    mask.actions = ["path": NSNull()]
    let resumes = layer.mask === mask && mask.animation(forKey: "notch-path") != nil
    layer.mask = mask
    let open = NotchOutline.open(geometry).offsetBy(dx: -frame.minX, dy: -frame.minY).path
    guard animated else {
      mask.removeAllAnimations()
      mask.path = open
      return
    }
    let closed = NotchOutline.closed(geometry, hasNotch: hasNotch).offsetBy(dx: -frame.minX, dy: -frame.minY).path
    NotchMotion.open.move(mask, to: open, from: resumes ? nil : closed)
    for view in content.subviews {
      guard !(view is HoverTrackingView), let layer = view.layer else { continue }
      let fade = CABasicAnimation(keyPath: "opacity")
      fade.fromValue = 0
      fade.toValue = layer.opacity
      fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + NotchMotion.contentDelay
      fade.duration = NotchMotion.contentFadeIn
      fade.fillMode = .backwards
      fade.timingFunction = OrbitMotion.easeOut
      layer.add(fade, forKey: "notch-content-fade")
      let rise = CASpringAnimation(keyPath: "transform.translation.y")
      rise.fromValue = content.isFlipped ? -14 : 14
      rise.toValue = 0
      NotchMotion.open.apply(to: rise)
      layer.add(rise, forKey: "notch-content-rise")
    }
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
