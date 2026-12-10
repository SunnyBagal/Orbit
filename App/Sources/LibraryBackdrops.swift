import AppKit
import QuartzCore

// MARK: - Palette & Protocol

/// Color and intensity tokens that any Library design variant can feed into a `LibraryBackdrop`.
/// Supports lifted dark bases (not near-black), warm dark bases, and light-leaning paper bases.
struct BackdropPalette: Equatable, Sendable {
  /// Primary canvas fill behind the backdrop.
  var base: NSColor
  /// Primary accent tint (focus wash, orbital highlight, illuminated dots).
  var accent: NSColor
  /// Secondary companion tint for subtle atmospheric counter-balance.
  var secondary: NSColor
  /// Hairline / dot / geometric structure color (modulated at low alpha by each backdrop).
  var line: NSColor
  /// Soft ambient glow / specular sheen color.
  var glow: NSColor
  /// Overall visual presence multiplier (`0.2...2.0`, default `1.0`).
  var intensity: CGFloat
  /// Set `true` for light-leaning canvases so overlays keep crisp restraint without washing out.
  var isLight: Bool

  init(
    base: NSColor,
    accent: NSColor,
    line: NSColor,
    glow: NSColor,
    secondary: NSColor? = nil,
    intensity: CGFloat = 1.0,
    isLight: Bool = false
  ) {
    self.base = base
    self.accent = accent
    self.secondary = secondary ?? accent
    self.line = line
    self.glow = glow
    self.intensity = min(max(intensity, 0.2), 2.0)
    self.isLight = isLight
  }

  /// Soft lifted charcoal-slate dark canvas (noticeably lighter and calmer than near-black).
  static let liftedSlate = BackdropPalette(
    base: NSColor(srgbRed: 27 / 255, green: 31 / 255, blue: 39 / 255, alpha: 1),        // #1B1F27
    accent: NSColor(srgbRed: 123 / 255, green: 174 / 255, blue: 247 / 255, alpha: 1),   // #7BAEF7
    line: NSColor(srgbRed: 220 / 255, green: 230 / 255, blue: 245 / 255, alpha: 1),     // #DCE6F5
    glow: NSColor(srgbRed: 147 / 255, green: 197 / 255, blue: 253 / 255, alpha: 1),     // #93C5FD
    secondary: NSColor(srgbRed: 168 / 255, green: 162 / 255, blue: 228 / 255, alpha: 1), // #A8A2E4
    intensity: 1.0,
    isLight: false
  )

  /// Warm graphite dark studio canvas with champagne-amber key light and slate counter-tone.
  static let warmGraphite = BackdropPalette(
    base: NSColor(srgbRed: 34 / 255, green: 32 / 255, blue: 31 / 255, alpha: 1),        // #22201F
    accent: NSColor(srgbRed: 224 / 255, green: 180 / 255, blue: 130 / 255, alpha: 1),   // #E0B482
    line: NSColor(srgbRed: 237 / 255, green: 229 / 255, blue: 218 / 255, alpha: 1),     // #EDE5DA
    glow: NSColor(srgbRed: 242 / 255, green: 207 / 255, blue: 160 / 255, alpha: 1),     // #F2CFA0
    secondary: NSColor(srgbRed: 138 / 255, green: 164 / 255, blue: 200 / 255, alpha: 1), // #8AA4C8
    intensity: 1.0,
    isLight: false
  )

  /// Light-leaning matte studio paper canvas with cobalt key light and soft terracotta counter-tone.
  static let daylightPaper = BackdropPalette(
    base: NSColor(srgbRed: 243 / 255, green: 245 / 255, blue: 248 / 255, alpha: 1),     // #F3F5F8
    accent: NSColor(srgbRed: 59 / 255, green: 118 / 255, blue: 224 / 255, alpha: 1),    // #3B76E0
    line: NSColor(srgbRed: 30 / 255, green: 41 / 255, blue: 59 / 255, alpha: 1),        // #1E293B
    glow: NSColor(srgbRed: 96 / 255, green: 155 / 255, blue: 246 / 255, alpha: 1),      // #609BF6
    secondary: NSColor(srgbRed: 212 / 255, green: 138 / 255, blue: 126 / 255, alpha: 1), // #D48A7E
    intensity: 1.0,
    isLight: true
  )
}

/// Pluggable GPU-animated backdrop view for Orbit's Library window.
/// All motion runs strictly in Core Animation (no per-frame Swift timers or display links).
@MainActor
protocol LibraryBackdrop: NSView {
  /// Pauses all animations when `false` (window hidden, occluded, minimized, or app inactive)
  /// and resumes when `true` (unless macOS Reduce Motion is enabled).
  func setActive(_ active: Bool)

  /// Live-updatable color palette; mutating retints layers immediately without rebuilding views.
  var palette: BackdropPalette { get set }
}

/// Convenience catalog of available backdrops so design variants can instantiate by style.
enum LibraryBackdropStyle: String, CaseIterable, Sendable {
  case orbit
  case lightField
  case dotMatrix

  @MainActor
  func makeView(frame: NSRect = .zero, palette: BackdropPalette = .liftedSlate) -> any LibraryBackdrop {
    switch self {
    case .orbit: OrbitBackdropView(frame: frame, palette: palette)
    case .lightField: LightFieldBackdropView(frame: frame, palette: palette)
    case .dotMatrix: DotMatrixBackdropView(frame: frame, palette: palette)
    }
  }
}

// MARK: - Shared Core Animation Lifecycle Base

/// Base `NSView` handling Reduce Motion observation, `setActive(_:)` pause/resume,
/// resize geometry invalidation, and zero-leak cleanup for every `LibraryBackdrop`.
@MainActor
class BaseLibraryBackdropView: NSView, LibraryBackdrop {
  var palette: BackdropPalette {
    didSet {
      guard palette != oldValue else { return }
      applyPalette()
    }
  }

  /// True while the backdrop is permitted to animate (window visible and app active).
  private(set) var isActive = true

  /// Injectable Reduce Motion check for deterministic probes; defaults to macOS system setting.
  var reduceMotionProvider: () -> Bool = {
    NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
  }

  var isReducedMotion: Bool { reduceMotionProvider() }

  /// Ambient motion is slow (periods of 7 s and up): 24 fps reads as smooth and keeps the
  /// WindowServer from compositing the backdrop at 120 Hz on ProMotion displays.
  static let ambientFrameRate = CAFrameRateRange(minimum: 8, maximum: 30, preferred: 24)

  private var lastLaidOutSize: CGSize = .zero
  private var hadWindow = false
  /// Size the attached animations were built for; nil when none are attached.
  private var animatedSize: CGSize?

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  init(frame frameRect: NSRect = .zero, palette: BackdropPalette = .liftedSlate) {
    self.palette = palette
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.masksToBounds = true
    installReduceMotionObserver()
  }

  required init?(coder: NSCoder) { nil }

  deinit {
    NSWorkspace.shared.notificationCenter.removeObserver(self)
  }

  func setActive(_ active: Bool) {
    guard isActive != active else {
      syncAnimationState()
      return
    }
    isActive = active
    syncAnimationState()
  }

  /// Re-evaluates Reduce Motion state immediately (called on workspace notification or by probes).
  func refreshReduceMotion() {
    syncAnimationState()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil {
      hadWindow = true
      if bounds.width > 0, bounds.height > 0 {
        layoutSublayers(for: bounds.size)
        lastLaidOutSize = bounds.size
      }
      syncAnimationState()
    } else if hadWindow {
      // Detached after being hosted in a window: stop animations so nothing runs offscreen.
      removeAnimations()
    }
  }

  override func layout() {
    super.layout()
    guard bounds.width > 0, bounds.height > 0 else { return }
    guard bounds.size != lastLaidOutSize else { return }
    lastLaidOutSize = bounds.size
    layoutSublayers(for: bounds.size)
    syncAnimationState()
  }

  override func updateLayer() {
    applyPalette()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyPalette()
  }

  /// Total count of active `CAAnimation`s across this backdrop's layer subtree (for tests/probes).
  func runningAnimationCount() -> Int {
    guard let root = layer else { return 0 }
    return Self.countAnimations(in: root)
  }

  private static func countAnimations(in layer: CALayer) -> Int {
    var total = layer.animationKeys()?.count ?? 0
    for child in layer.sublayers ?? [] {
      total += countAnimations(in: child)
    }
    if let mask = layer.mask {
      total += countAnimations(in: mask)
    }
    return total
  }

  // MARK: Subclass overrides

  func applyPalette() {}
  func layoutSublayers(for size: CGSize) {}
  func installBackdropAnimations(for size: CGSize) {}
  func removeAllBackdropAnimations() {}

  // MARK: Internal state machine

  private func installReduceMotionObserver() {
    NSWorkspace.shared.notificationCenter.addObserver(
      self,
      selector: #selector(handleAccessibilityDisplayOptionsChanged),
      name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      object: nil
    )
  }

  @objc private func handleAccessibilityDisplayOptionsChanged() {
    refreshReduceMotion()
  }

  /// Pausing freezes the layer clock in place (speed 0 + timeOffset) instead of removing the
  /// animations: removal snapped every moon and light pool back to its rest pose each time the
  /// app lost focus while the window stayed on screen, and resuming restarted from phase 0.
  /// Animations are removed only for Reduce Motion and on detach.
  private func syncAnimationState() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard let root = layer else { return }

    if isReducedMotion {
      removeAnimations()
      root.speed = isActive ? 1 : 0
      root.timeOffset = 0
      root.beginTime = 0
      return
    }
    if bounds.width > 0, bounds.height > 0, animatedSize != bounds.size {
      installBackdropAnimations(for: bounds.size)
      animatedSize = bounds.size
    }
    if isActive {
      guard root.speed == 0 else { return }
      let pausedAt = root.timeOffset
      root.speed = 1
      root.timeOffset = 0
      root.beginTime = 0
      root.beginTime = root.convertTime(CACurrentMediaTime(), from: nil) - pausedAt
    } else {
      guard root.speed != 0 else { return }
      let now = root.convertTime(CACurrentMediaTime(), from: nil)
      root.speed = 0
      root.timeOffset = now
    }
  }

  private func removeAnimations() {
    removeAllBackdropAnimations()
    animatedSize = nil
  }
}

// MARK: - 1. OrbitBackdropView (Refined Orbital Orrery)

/// Refined GPU orbital backdrop: lifted atmospheric depth, 4 subtly inclined celestial tracks
/// (including an astrolabe micro-dashed ring), soft edge-feathered track mask so the left reading
/// column stays calm, and meditative GPU-paced `CAKeyframeAnimation` moons.
@MainActor
final class OrbitBackdropView: BaseLibraryBackdropView {
  private struct RingSpec {
    let radiusFactor: CGFloat
    let minRadius: CGFloat
    let aspect: CGFloat
    let tiltDegrees: CGFloat
    let lineWidth: CGFloat
    let dashPattern: [NSNumber]?
    let trackAlphaDark: CGFloat
    let trackAlphaLight: CGFloat
    let moonDiameter: CGFloat?
    let moonAlpha: CGFloat
    let moonGlowRadius: CGFloat
    let period: CFTimeInterval
    let startPhase: CGFloat
    let clockwise: Bool
  }

  private static let rings: [RingSpec] = [
    RingSpec(
      radiusFactor: 0.16, minRadius: 155, aspect: 0.49, tiltDegrees: -15.5,
      lineWidth: 1.0, dashPattern: nil, trackAlphaDark: 0.145, trackAlphaLight: 0.15,
      moonDiameter: 5.0, moonAlpha: 0.94, moonGlowRadius: 8, period: 62, startPhase: 0.12, clockwise: true
    ),
    RingSpec(
      radiusFactor: 0.27, minRadius: 265, aspect: 0.47, tiltDegrees: -18.5,
      lineWidth: 0.9, dashPattern: [2, 6], trackAlphaDark: 0.12, trackAlphaLight: 0.13,
      moonDiameter: 3.8, moonAlpha: 0.80, moonGlowRadius: 6, period: 108, startPhase: 0.63, clockwise: false
    ),
    RingSpec(
      radiusFactor: 0.39, minRadius: 380, aspect: 0.45, tiltDegrees: -13.0,
      lineWidth: 0.85, dashPattern: nil, trackAlphaDark: 0.085, trackAlphaLight: 0.10,
      moonDiameter: 3.0, moonAlpha: 0.66, moonGlowRadius: 4, period: 164, startPhase: 0.36, clockwise: true
    ),
    RingSpec(
      radiusFactor: 0.53, minRadius: 510, aspect: 0.44, tiltDegrees: -16.0,
      lineWidth: 0.75, dashPattern: nil, trackAlphaDark: 0.048, trackAlphaLight: 0.06,
      moonDiameter: nil, moonAlpha: 0, moonGlowRadius: 0, period: 0, startPhase: 0, clockwise: true
    ),
  ]

  private let topWash = CAGradientLayer()
  private let primaryGlow = CAGradientLayer()
  private let secondaryGlow = CAGradientLayer()
  private let coreGlow = CAGradientLayer()
  private let tracksContainer = CALayer()
  private let tracksMask = CAGradientLayer()
  private var trackLayers: [CAShapeLayer] = []
  private var moonLayers: [CALayer?] = []

  override init(frame frameRect: NSRect = .zero, palette: BackdropPalette = .liftedSlate) {
    super.init(frame: frameRect, palette: palette)
    buildLayers()
    applyPalette()
  }

  required init?(coder: NSCoder) { nil }

  private func buildLayers() {
    topWash.type = .axial
    topWash.startPoint = CGPoint(x: 0.5, y: 0.0)
    topWash.endPoint = CGPoint(x: 0.5, y: 1.0)
    layer?.addSublayer(topWash)

    primaryGlow.type = .radial
    primaryGlow.startPoint = CGPoint(x: 0.76, y: 0.30)
    primaryGlow.endPoint = CGPoint(x: 0.18, y: 0.94)
    layer?.addSublayer(primaryGlow)

    secondaryGlow.type = .radial
    secondaryGlow.startPoint = CGPoint(x: 0.16, y: 0.86)
    secondaryGlow.endPoint = CGPoint(x: 0.72, y: 0.24)
    layer?.addSublayer(secondaryGlow)

    coreGlow.type = .radial
    coreGlow.startPoint = CGPoint(x: 0.5, y: 0.5)
    coreGlow.endPoint = CGPoint(x: 1.0, y: 1.0)
    layer?.addSublayer(coreGlow)

    // Soft radial mask around the orbital center so rings stay crisp near the focal area
    // and feather gently away across the left sidebar and bottom edge.
    tracksMask.type = .radial
    tracksMask.startPoint = CGPoint(x: 0.76, y: 0.34)
    tracksMask.endPoint = CGPoint(x: 0.04, y: 1.08)
    tracksMask.colors = [
      NSColor.white.withAlphaComponent(1.0).cgColor,
      NSColor.white.withAlphaComponent(0.86).cgColor,
      NSColor.white.withAlphaComponent(0.32).cgColor,
      NSColor.white.withAlphaComponent(0.08).cgColor,
    ]
    tracksMask.locations = [0.0, 0.48, 0.82, 1.0]
    tracksContainer.mask = tracksMask
    layer?.addSublayer(tracksContainer)

    for spec in Self.rings {
      let track = CAShapeLayer()
      track.fillColor = NSColor.clear.cgColor
      track.lineWidth = spec.lineWidth
      track.lineCap = .round
      track.lineDashPattern = spec.dashPattern
      tracksContainer.addSublayer(track)
      trackLayers.append(track)

      if let diameter = spec.moonDiameter {
        let moon = CALayer()
        moon.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        moon.cornerRadius = diameter / 2
        moon.shadowOffset = .zero
        moon.shadowRadius = spec.moonGlowRadius
        // An explicit path keeps the glow from needing an offscreen alpha pass every frame.
        moon.shadowPath = CGPath(ellipseIn: moon.bounds, transform: nil)
        layer?.addSublayer(moon)
        moonLayers.append(moon)
      } else {
        moonLayers.append(nil)
      }
    }
  }

  override func applyPalette() {
    let k = palette.intensity
    let light = palette.isLight

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    layer?.backgroundColor = palette.base.cgColor

    // Whisper-subtle overhead studio lift; transparent stops match RGB to avoid dark-gray midpoints on light canvases.
    let topTint = light ? NSColor.white : palette.line
    let topPeak: CGFloat = (light ? 0.34 : 0.04) * k
    topWash.colors = [
      topTint.withAlphaComponent(topPeak).cgColor,
      topTint.withAlphaComponent(topPeak * 0.25).cgColor,
      topTint.withAlphaComponent(0).cgColor,
    ]
    topWash.locations = [0.0, 0.45, 1.0]

    let primaryPeak: CGFloat = (light ? 0.12 : 0.115) * k
    primaryGlow.colors = [
      palette.glow.withAlphaComponent(primaryPeak).cgColor,
      palette.accent.withAlphaComponent(primaryPeak * 0.42).cgColor,
      palette.accent.withAlphaComponent(0).cgColor,
    ]
    primaryGlow.locations = [0.0, 0.42, 1.0]

    secondaryGlow.colors = [
      palette.secondary.withAlphaComponent((light ? 0.085 : 0.065) * k).cgColor,
      palette.secondary.withAlphaComponent(0).cgColor,
    ]
    secondaryGlow.locations = [0.0, 1.0]

    coreGlow.colors = [
      palette.glow.withAlphaComponent((light ? 0.16 : 0.16) * k).cgColor,
      palette.accent.withAlphaComponent((light ? 0.05 : 0.045) * k).cgColor,
      palette.accent.withAlphaComponent(0).cgColor,
    ]
    coreGlow.locations = [0.0, 0.46, 1.0]

    for (index, spec) in Self.rings.enumerated() {
      let baseAlpha = light ? spec.trackAlphaLight : spec.trackAlphaDark
      let strokeColor = index == 0 ? palette.accent : palette.line
      trackLayers[index].strokeColor = strokeColor.withAlphaComponent(min(0.45, baseAlpha * k)).cgColor

      if let moon = moonLayers[index] {
        let dotColor = light ? palette.accent : palette.line
        moon.backgroundColor = dotColor.withAlphaComponent(min(1.0, spec.moonAlpha * k)).cgColor
        moon.shadowColor = palette.accent.cgColor
        moon.shadowOpacity = light ? 0.40 : 0.78
      }
    }
  }

  override func layoutSublayers(for size: CGSize) {
    let rect = CGRect(origin: .zero, size: size)
    let center = orbitalCenter(for: size)
    let baseSpan = max(size.width, size.height)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    topWash.frame = rect
    primaryGlow.frame = rect
    secondaryGlow.frame = rect
    tracksContainer.frame = rect
    tracksMask.frame = rect

    let coreSize = min(190, max(130, baseSpan * 0.16))
    coreGlow.frame = CGRect(
      x: center.x - coreSize / 2,
      y: center.y - coreSize / 2,
      width: coreSize,
      height: coreSize
    )

    for (index, spec) in Self.rings.enumerated() {
      let (rx, ry, transform) = ellipseGeometry(for: spec, center: center, baseSpan: baseSpan)
      var t = transform
      let ellipseRect = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
      let track = trackLayers[index]
      track.frame = rect
      track.path = CGPath(ellipseIn: ellipseRect, transform: &t)

      if let moon = moonLayers[index] {
        let angle = spec.startPhase * 2 * .pi
        moon.position = CGPoint(x: rx * cos(angle), y: ry * sin(angle)).applying(transform)
      }
    }
  }

  override func installBackdropAnimations(for size: CGSize) {
    let center = orbitalCenter(for: size)
    let baseSpan = max(size.width, size.height)

    for (index, spec) in Self.rings.enumerated() {
      guard let moon = moonLayers[index], spec.period > 0 else { continue }
      moon.removeAnimation(forKey: "orbit.moon.motion")

      let (rx, ry, transform) = ellipseGeometry(for: spec, center: center, baseSpan: baseSpan)
      let startAngle = spec.startPhase * 2 * .pi
      let dir: CGFloat = spec.clockwise ? 1 : -1
      let steps = 96
      let loop = CGMutablePath()
      for step in 0...steps {
        let theta = startAngle + dir * (CGFloat(step) / CGFloat(steps)) * 2 * .pi
        let pt = CGPoint(x: rx * cos(theta), y: ry * sin(theta)).applying(transform)
        if step == 0 { loop.move(to: pt) } else { loop.addLine(to: pt) }
      }
      loop.closeSubpath()

      let motion = CAKeyframeAnimation(keyPath: "position")
      motion.path = loop
      motion.duration = spec.period
      motion.calculationMode = .paced
      motion.repeatCount = .infinity
      motion.isRemovedOnCompletion = false
      motion.preferredFrameRateRange = BaseLibraryBackdropView.ambientFrameRate
      moon.add(motion, forKey: "orbit.moon.motion")
    }

    // Gentle core breath (pure GPU opacity, 14 s meditative cycle).
    coreGlow.removeAnimation(forKey: "orbit.core.breath")
    let breath = CABasicAnimation(keyPath: "opacity")
    breath.fromValue = 0.82
    breath.toValue = 1.0
    breath.duration = 7.0
    breath.autoreverses = true
    breath.repeatCount = .infinity
    breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    breath.isRemovedOnCompletion = false
    breath.preferredFrameRateRange = BaseLibraryBackdropView.ambientFrameRate
    coreGlow.add(breath, forKey: "orbit.core.breath")
  }

  override func removeAllBackdropAnimations() {
    coreGlow.removeAllAnimations()
    for moon in moonLayers {
      moon?.removeAllAnimations()
    }
  }

  private func orbitalCenter(for size: CGSize) -> CGPoint {
    CGPoint(x: size.width * 0.76, y: size.height * 0.34)
  }

  private func ellipseGeometry(
    for spec: RingSpec,
    center: CGPoint,
    baseSpan: CGFloat
  ) -> (rx: CGFloat, ry: CGFloat, transform: CGAffineTransform) {
    let rx = max(spec.minRadius, baseSpan * spec.radiusFactor)
    let ry = rx * spec.aspect
    let tilt = spec.tiltDegrees * .pi / 180
    let transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: tilt)
    return (rx, ry, transform)
  }
}

// MARK: - 2. LightFieldBackdropView (Slow Studio Light-Field Drift)

/// Atmospheric studio light-field backdrop: three oversized, ultra-soft radial `CAGradientLayer`
/// light pools drifting silently along wide slow curves over a matte studio canvas.
/// Zero `CIFilter` blur passes, zero bitmaps, near-zero GPU & CPU overhead.
@MainActor
final class LightFieldBackdropView: BaseLibraryBackdropView {
  private struct PoolSpec {
    let diameterFactor: CGFloat
    let anchor: CGPoint
    let driftRadius: CGSize
    let driftPeriod: CFTimeInterval
    let breathPeriod: CFTimeInterval
    let phaseShift: CGFloat
  }

  private static let pools: [PoolSpec] = [
    // Primary zenith key light (upper-right)
    PoolSpec(
      diameterFactor: 1.15,
      anchor: CGPoint(x: 0.78, y: 0.24),
      driftRadius: CGSize(width: 0.08, height: 0.06),
      driftPeriod: 48,
      breathPeriod: 17,
      phaseShift: 0.0
    ),
    // Secondary horizon counter-light (lower-left)
    PoolSpec(
      diameterFactor: 1.05,
      anchor: CGPoint(x: 0.20, y: 0.84),
      driftRadius: CGSize(width: 0.07, height: 0.05),
      driftPeriod: 64,
      breathPeriod: 23,
      phaseShift: 0.5
    ),
    // Soft skylight sheen across upper-center
    PoolSpec(
      diameterFactor: 0.90,
      anchor: CGPoint(x: 0.48, y: 0.12),
      driftRadius: CGSize(width: 0.09, height: 0.04),
      driftPeriod: 56,
      breathPeriod: 19,
      phaseShift: 0.25
    ),
  ]

  private let baseWash = CAGradientLayer()
  private var poolLayers: [CAGradientLayer] = []
  private let horizonHairline = CAGradientLayer()

  override init(frame frameRect: NSRect = .zero, palette: BackdropPalette = .liftedSlate) {
    super.init(frame: frameRect, palette: palette)
    buildLayers()
    applyPalette()
  }

  required init?(coder: NSCoder) { nil }

  private func buildLayers() {
    baseWash.type = .axial
    baseWash.startPoint = CGPoint(x: 0.5, y: 0.0)
    baseWash.endPoint = CGPoint(x: 0.5, y: 1.0)
    layer?.addSublayer(baseWash)

    for _ in Self.pools {
      let pool = CAGradientLayer()
      pool.type = .radial
      pool.startPoint = CGPoint(x: 0.5, y: 0.5)
      pool.endPoint = CGPoint(x: 1.0, y: 1.0)
      layer?.addSublayer(pool)
      poolLayers.append(pool)
    }

    // Quiet top studio edge catchlight (1 pt high, fades out toward left/right edges).
    horizonHairline.type = .axial
    horizonHairline.startPoint = CGPoint(x: 0.0, y: 0.5)
    horizonHairline.endPoint = CGPoint(x: 1.0, y: 0.5)
    layer?.addSublayer(horizonHairline)
  }

  override func applyPalette() {
    let k = palette.intensity
    let light = palette.isLight

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    layer?.backgroundColor = palette.base.cgColor

    let topLift = light ? NSColor.white : palette.line
    let bottomAnchor = light ? palette.base : NSColor.black
    baseWash.colors = [
      topLift.withAlphaComponent((light ? 0.42 : 0.055) * k).cgColor,
      topLift.withAlphaComponent(0).cgColor,
      bottomAnchor.withAlphaComponent((light ? 0.0 : 0.14) * k).cgColor,
    ]
    baseWash.locations = [0.0, 0.52, 1.0]

    // Smooth 4-stop Gaussian-like radial falloff (avoids hard edges with zero blur filters).
    let primaryPeak: CGFloat = (light ? 0.16 : 0.18) * k
    poolLayers[0].colors = Self.softRadialStops(color: palette.accent, peakAlpha: primaryPeak)
    poolLayers[0].locations = [0.0, 0.30, 0.64, 1.0]

    let secondaryPeak: CGFloat = (light ? 0.13 : 0.14) * k
    poolLayers[1].colors = Self.softRadialStops(color: palette.secondary, peakAlpha: secondaryPeak)
    poolLayers[1].locations = [0.0, 0.30, 0.64, 1.0]

    let sheenPeak: CGFloat = (light ? 0.11 : 0.105) * k
    poolLayers[2].colors = Self.softRadialStops(color: palette.glow, peakAlpha: sheenPeak)
    poolLayers[2].locations = [0.0, 0.32, 0.66, 1.0]

    let rimAlpha: CGFloat = (light ? 0.65 : 0.12) * k
    let rimColor = light ? NSColor.white : palette.line
    horizonHairline.colors = [
      rimColor.withAlphaComponent(0).cgColor,
      rimColor.withAlphaComponent(rimAlpha).cgColor,
      rimColor.withAlphaComponent(0).cgColor,
    ]
    horizonHairline.locations = [0.0, 0.5, 1.0]
  }

  override func layoutSublayers(for size: CGSize) {
    let rect = CGRect(origin: .zero, size: size)
    let span = max(size.width, size.height)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    baseWash.frame = rect
    horizonHairline.frame = CGRect(x: 0, y: 0, width: size.width, height: 1)

    for (index, spec) in Self.pools.enumerated() {
      let diameter = max(360, span * spec.diameterFactor)
      let pool = poolLayers[index]
      pool.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
      pool.position = CGPoint(x: size.width * spec.anchor.x, y: size.height * spec.anchor.y)
    }
  }

  override func installBackdropAnimations(for size: CGSize) {
    for (index, spec) in Self.pools.enumerated() {
      let pool = poolLayers[index]
      pool.removeAnimation(forKey: "lightfield.drift")
      pool.removeAnimation(forKey: "lightfield.breath")

      let cx = size.width * spec.anchor.x
      let cy = size.height * spec.anchor.y
      let dx = size.width * spec.driftRadius.width
      let dy = size.height * spec.driftRadius.height

      // Smooth closed figure-eight / Lissajous path starting cleanly at the rest anchor.
      let path = CGMutablePath()
      let steps = 72
      for step in 0...steps {
        let t = (CGFloat(step) / CGFloat(steps)) * 2 * .pi
        let x = cx + dx * sin(t)
        let y = cy + dy * sin(2 * t) * 0.65
        let pt = CGPoint(x: x, y: y)
        if step == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
      }
      path.closeSubpath()

      let drift = CAKeyframeAnimation(keyPath: "position")
      drift.path = path
      drift.duration = spec.driftPeriod
      drift.calculationMode = .paced
      drift.repeatCount = .infinity
      drift.isRemovedOnCompletion = false
      drift.preferredFrameRateRange = BaseLibraryBackdropView.ambientFrameRate
      pool.add(drift, forKey: "lightfield.drift")

      let breath = CABasicAnimation(keyPath: "opacity")
      breath.fromValue = 0.78
      breath.toValue = 1.0
      breath.duration = spec.breathPeriod
      breath.autoreverses = true
      breath.repeatCount = .infinity
      breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      breath.isRemovedOnCompletion = false
      breath.preferredFrameRateRange = BaseLibraryBackdropView.ambientFrameRate
      pool.add(breath, forKey: "lightfield.breath")
    }
  }

  override func removeAllBackdropAnimations() {
    for pool in poolLayers {
      pool.removeAllAnimations()
    }
  }

  private static func softRadialStops(color: NSColor, peakAlpha: CGFloat) -> [CGColor] {
    let clamped = min(0.45, peakAlpha)
    return [
      color.withAlphaComponent(clamped).cgColor,
      color.withAlphaComponent(clamped * 0.56).cgColor,
      color.withAlphaComponent(clamped * 0.16).cgColor,
      color.withAlphaComponent(0).cgColor,
    ]
  }
}

// MARK: - 3. DotMatrixBackdropView (Architectural Dot Grid with Breathing Studio Light)

/// Architectural drafting-paper dot lattice rendered purely with `CAReplicatorLayer` (0 B CPU
/// bitmaps), paired with a softly gliding radial spotlight mask that wakes up individual dots in
/// `palette.accent` as it passes silently across the canvas.
@MainActor
final class DotMatrixBackdropView: BaseLibraryBackdropView {
  static let gridSpacing: CGFloat = 24
  static let dotDiameter: CGFloat = 1.6

  private let ambientWash = CAGradientLayer()
  private let spotlightWash = CAGradientLayer()

  // Quiet base lattice
  private let baseGridContainer = CALayer()
  private let baseVignetteMask = CAGradientLayer()
  private let baseDot = CALayer()
  private let baseRowReplicator = CAReplicatorLayer()
  private let baseGridReplicator = CAReplicatorLayer()

  // Accent lattice illuminated strictly inside the moving soft spotlight mask
  private let litGridContainer = CALayer()
  private let litSpotlightMask = CAGradientLayer()
  private let litDot = CALayer()
  private let litRowReplicator = CAReplicatorLayer()
  private let litGridReplicator = CAReplicatorLayer()

  override init(frame frameRect: NSRect = .zero, palette: BackdropPalette = .liftedSlate) {
    super.init(frame: frameRect, palette: palette)
    buildLayers()
    applyPalette()
  }

  required init?(coder: NSCoder) { nil }

  private func buildLayers() {
    ambientWash.type = .axial
    ambientWash.startPoint = CGPoint(x: 0.5, y: 0.0)
    ambientWash.endPoint = CGPoint(x: 0.5, y: 1.0)
    layer?.addSublayer(ambientWash)

    spotlightWash.type = .radial
    spotlightWash.startPoint = CGPoint(x: 0.5, y: 0.5)
    spotlightWash.endPoint = CGPoint(x: 1.0, y: 1.0)
    layer?.addSublayer(spotlightWash)

    configureLattice(
      container: baseGridContainer,
      dot: baseDot,
      rowReplicator: baseRowReplicator,
      gridReplicator: baseGridReplicator,
      diameter: Self.dotDiameter
    )
    baseVignetteMask.type = .radial
    baseVignetteMask.startPoint = CGPoint(x: 0.62, y: 0.40)
    baseVignetteMask.endPoint = CGPoint(x: 0.0, y: 1.08)
    baseVignetteMask.colors = [
      NSColor.white.withAlphaComponent(1.0).cgColor,
      NSColor.white.withAlphaComponent(0.75).cgColor,
      NSColor.white.withAlphaComponent(0.18).cgColor,
    ]
    baseVignetteMask.locations = [0.0, 0.58, 1.0]
    baseGridContainer.mask = baseVignetteMask
    layer?.addSublayer(baseGridContainer)

    configureLattice(
      container: litGridContainer,
      dot: litDot,
      rowReplicator: litRowReplicator,
      gridReplicator: litGridReplicator,
      diameter: Self.dotDiameter + 0.5
    )
    litSpotlightMask.type = .radial
    litSpotlightMask.startPoint = CGPoint(x: 0.5, y: 0.5)
    litSpotlightMask.endPoint = CGPoint(x: 1.0, y: 1.0)
    litSpotlightMask.colors = [
      NSColor.white.withAlphaComponent(1.0).cgColor,
      NSColor.white.withAlphaComponent(0.55).cgColor,
      NSColor.white.withAlphaComponent(0.12).cgColor,
      NSColor.white.withAlphaComponent(0).cgColor,
    ]
    litSpotlightMask.locations = [0.0, 0.34, 0.68, 1.0]
    litGridContainer.mask = litSpotlightMask
    layer?.addSublayer(litGridContainer)
  }

  private func configureLattice(
    container: CALayer,
    dot: CALayer,
    rowReplicator: CAReplicatorLayer,
    gridReplicator: CAReplicatorLayer,
    diameter: CGFloat
  ) {
    let half = Self.gridSpacing / 2
    dot.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
    dot.position = CGPoint(x: half, y: half)
    dot.cornerRadius = diameter / 2

    rowReplicator.instanceTransform = CATransform3DMakeTranslation(Self.gridSpacing, 0, 0)
    rowReplicator.addSublayer(dot)

    gridReplicator.instanceTransform = CATransform3DMakeTranslation(0, Self.gridSpacing, 0)
    gridReplicator.addSublayer(rowReplicator)

    container.addSublayer(gridReplicator)
  }

  override func applyPalette() {
    let k = palette.intensity
    let light = palette.isLight

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    layer?.backgroundColor = palette.base.cgColor

    let lift = light ? NSColor.white : palette.line
    let liftPeak: CGFloat = (light ? 0.34 : 0.04) * k
    ambientWash.colors = [
      lift.withAlphaComponent(liftPeak).cgColor,
      lift.withAlphaComponent(liftPeak * 0.25).cgColor,
      lift.withAlphaComponent(0).cgColor,
    ]
    ambientWash.locations = [0.0, 0.48, 1.0]

    let washPeak: CGFloat = (light ? 0.12 : 0.11) * k
    spotlightWash.colors = [
      palette.glow.withAlphaComponent(washPeak).cgColor,
      palette.accent.withAlphaComponent(washPeak * 0.45).cgColor,
      palette.accent.withAlphaComponent(0).cgColor,
    ]
    spotlightWash.locations = [0.0, 0.42, 1.0]

    baseDot.backgroundColor = palette.line.withAlphaComponent(min(0.35, (light ? 0.16 : 0.145) * k)).cgColor
    litDot.backgroundColor = palette.accent.withAlphaComponent(min(0.85, (light ? 0.56 : 0.62) * k)).cgColor
  }

  override func layoutSublayers(for size: CGSize) {
    let rect = CGRect(origin: .zero, size: size)
    let cols = max(1, Int(ceil(size.width / Self.gridSpacing)))
    let rows = max(1, Int(ceil(size.height / Self.gridSpacing)))
    let spotlightSize = max(380, min(size.width, size.height) * 0.78)
    let restCenter = CGPoint(x: size.width * 0.72, y: size.height * 0.34)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    ambientWash.frame = rect

    baseGridContainer.frame = rect
    baseVignetteMask.frame = rect
    baseGridReplicator.frame = rect
    baseRowReplicator.frame = rect
    baseRowReplicator.instanceCount = cols
    baseGridReplicator.instanceCount = rows

    litGridContainer.frame = rect
    litGridReplicator.frame = rect
    litRowReplicator.frame = rect
    litRowReplicator.instanceCount = cols
    litGridReplicator.instanceCount = rows

    spotlightWash.bounds = CGRect(x: 0, y: 0, width: spotlightSize * 1.15, height: spotlightSize * 1.15)
    spotlightWash.position = restCenter

    litSpotlightMask.bounds = CGRect(x: 0, y: 0, width: spotlightSize, height: spotlightSize)
    litSpotlightMask.position = restCenter
  }

  override func installBackdropAnimations(for size: CGSize) {
    spotlightWash.removeAnimation(forKey: "dotmatrix.spotlight.drift")
    spotlightWash.removeAnimation(forKey: "dotmatrix.spotlight.breath")
    litSpotlightMask.removeAnimation(forKey: "dotmatrix.mask.drift")
    litSpotlightMask.removeAnimation(forKey: "dotmatrix.mask.breath")

    let cx = size.width * 0.72
    let cy = size.height * 0.34
    let rx = size.width * 0.14
    let ry = size.height * 0.11

    let path = CGMutablePath()
    let steps = 72
    for step in 0...steps {
      let t = (CGFloat(step) / CGFloat(steps)) * 2 * .pi
      // Starts smoothly at `(cx, cy)` and sweeps gently across the upper-right / center field.
      let x = cx - rx * (1 - cos(t)) * 0.55
      let y = cy + ry * sin(t)
      let pt = CGPoint(x: x, y: y)
      if step == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
    }
    path.closeSubpath()

    func makeDrift() -> CAKeyframeAnimation {
      let anim = CAKeyframeAnimation(keyPath: "position")
      anim.path = path
      anim.duration = 42
      anim.calculationMode = .paced
      anim.repeatCount = .infinity
      anim.isRemovedOnCompletion = false
      anim.preferredFrameRateRange = BaseLibraryBackdropView.ambientFrameRate
      return anim
    }

    func makeBreath() -> CABasicAnimation {
      let anim = CABasicAnimation(keyPath: "opacity")
      anim.fromValue = 0.72
      anim.toValue = 1.0
      anim.duration = 14
      anim.autoreverses = true
      anim.repeatCount = .infinity
      anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      anim.isRemovedOnCompletion = false
      anim.preferredFrameRateRange = BaseLibraryBackdropView.ambientFrameRate
      return anim
    }

    spotlightWash.add(makeDrift(), forKey: "dotmatrix.spotlight.drift")
    spotlightWash.add(makeBreath(), forKey: "dotmatrix.spotlight.breath")
    litSpotlightMask.add(makeDrift(), forKey: "dotmatrix.mask.drift")
    litSpotlightMask.add(makeBreath(), forKey: "dotmatrix.mask.breath")
  }

  override func removeAllBackdropAnimations() {
    spotlightWash.removeAllAnimations()
    litSpotlightMask.removeAllAnimations()
  }
}
