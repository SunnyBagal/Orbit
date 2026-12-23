import AppKit
import QuartzCore

/// The moving parts of the Agents pages. The render server plays them from a few prepared pictures,
/// so Orbit itself has no timer and draws no frame. They move only while they can be seen and an
/// agent works, and never with Reduce Motion or while the screens sleep: then they are a still picture.
final class AgentMotionView: NSView {
  enum Kind: Equatable { case icon(AgentThinking), strip(AgentEffect) }

  /// Only probes replace these.
  static var reduceMotion: () -> Bool = { OrbitMotion.reduceMotion }
  static var isSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }
  static private(set) var asleep = false

  var kind: Kind { didSet { if kind != oldValue { rebuild() } } }
  /// An agent works. The view is hidden otherwise.
  var running = false { didSet { isHidden = !running; refresh() } }
  private let tint: NSColor
  /// The animation is made when it first plays: its pictures cost too much for a page that is just opening.
  private var movers: [(layer: CALayer, animation: () -> CAAnimation)] = []
  private var built = NSSize.zero
  private(set) var isMoving = false

  init(_ kind: Kind, tint: NSColor = NotchInk.mint) {
    self.kind = kind
    self.tint = tint
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    isHidden = true
    setAccessibilityElement(false)
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(slept), name: NSWorkspace.screensDidSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(woke), name: NSWorkspace.screensDidWakeNotification, object: nil)
    center.addObserver(self, selector: #selector(refresh), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  @objc private func slept() { Self.asleep = true; refresh() }
  @objc private func woke() { Self.asleep = false; refresh() }
  override func viewWillMove(toWindow next: NSWindow?) {
    super.viewWillMove(toWindow: next)
    let name = NSWindow.didChangeOcclusionStateNotification
    if let window { NotificationCenter.default.removeObserver(self, name: name, object: window) }
    if let next { NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: next) }
  }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
  override func viewDidHide() { super.viewDidHide(); refresh() }
  override func viewDidUnhide() { super.viewDidUnhide(); refresh() }
  override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); rebuild() }
  override func layout() { super.layout(); if bounds.size != built { rebuild() } }

  @objc private func refresh() {
    let moves = running && window.map(Self.isSeen) == true && !isHiddenOrHasHiddenAncestor && !Self.reduceMotion() && !Self.asleep
    guard moves != isMoving else { return }
    isMoving = moves
    for mover in movers {
      if moves { mover.layer.add(mover.animation(), forKey: "activity") } else { mover.layer.removeAnimation(forKey: "activity") }
    }
  }

  private func rebuild() {
    isMoving = false
    movers = []
    layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
    built = bounds.size
    guard bounds.width > 0, bounds.height > 0, let layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    switch kind {
    case .icon(let icon): build(icon, in: layer)
    case .strip(let effect): build(effect, in: layer)
    }
    CATransaction.commit()
    refresh()
  }

  // MARK: Icons

  private func build(_ icon: AgentThinking, in layer: CALayer) {
    let scale = window?.backingScaleFactor ?? 2, side = min(bounds.width, bounds.height)
    // A globe looks the same again once each dot has taken the next one's place.
    let picture = CALayer(), count = icon == .globe ? 14 : 36, loop = icon == .globe ? 1 / CGFloat(Self.globeDots) : 1
    picture.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    picture.contentsScale = scale
    let tint = self.tint
    picture.contents = Self.picture(icon, side: side, phase: 0, tint: tint, scale: scale)
    layer.addSublayer(picture)
    movers = [(picture, {
      let play = CAKeyframeAnimation(keyPath: "contents")
      play.values = (0..<count).compactMap { Self.picture(icon, side: side, phase: loop * CGFloat($0) / CGFloat(count), tint: tint, scale: scale) }
      play.calculationMode = .discrete
      play.duration = Self.turn(icon) * Double(loop)
      play.repeatCount = .infinity
      return play
    })]
  }

  /// Seconds for one turn.
  static func turn(_ icon: AgentThinking) -> Double {
    switch icon {
    case .orbits: 1.85
    case .globe: 4.2
    case .ring: 1.43
    }
  }
  private static let globeDots = 7

  private static func picture(_ icon: AgentThinking, side: CGFloat, phase: CGFloat, tint: NSColor, scale: CGFloat) -> CGImage? {
    let pixels = Int((side * scale).rounded())
    guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // Top-left origin, like every page.
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    draw(icon, in: CGRect(x: 0, y: 0, width: side, height: side), phase: phase, tint: tint, context: context)
    return context.makeImage()
  }

  /// One frame. `phase` runs from 0 to 1 and joins up.
  static func draw(_ icon: AgentThinking, in rect: CGRect, phase: CGFloat, tint: NSColor, context: CGContext) {
    let r = rect.width / 2, turn = 2 * CGFloat.pi
    func dot(_ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ alpha: CGFloat) {
      context.setFillColor(tint.withAlphaComponent(alpha).cgColor)
      context.fillEllipse(in: CGRect(x: rect.midX + x - size, y: rect.midY + y - size, width: 2 * size, height: 2 * size))
    }
    switch icon {
    case .ring:
      for i in 0..<12 {
        // Each dot brightens until the light reaches it, then goes dim at once.
        let light = 1 - (CGFloat(i) / 12 - phase + 2).truncatingRemainder(dividingBy: 1)
        let angle = turn * CGFloat(i) / 12 - .pi / 2
        dot(cos(angle) * r * 0.82, sin(angle) * r * 0.82, r * (0.09 + 0.08 * light), 0.25 + 0.75 * light)
      }
    case .globe:
      for (row, latitude) in [-0.95, -0.32, 0.32, 0.95].enumerated() {
        for i in 0..<globeDots {
          let angle = turn * ((CGFloat(i) + CGFloat(row % 2) / 2) / CGFloat(globeDots) + phase), depth = (cos(angle) + 1) / 2
          dot(sin(angle) * cos(latitude) * r * 0.86, sin(latitude) * r * 0.86, r * (0.07 + 0.09 * depth), 0.12 + 0.88 * depth * depth)
        }
      }
    case .orbits:
      // Three comets, each on an ellipse of its own, a third of a turn apart with its tilt.
      for i in 0..<3 {
        let tilt = turn * CGFloat(i) / 6
        for step in stride(from: 13, through: 0, by: -1) {
          let fade = 1 - CGFloat(step) / 14
          let angle = turn * (phase + CGFloat(i) / 6) - CGFloat(step) * 0.11
          let x = cos(angle) * r * 0.8, y = sin(angle) * r * 0.62
          dot(x * cos(tilt) - y * sin(tilt), x * sin(tilt) + y * cos(tilt), r * (0.03 + 0.12 * fade), 0.15 + 0.85 * fade)
        }
      }
    }
  }

  // MARK: The strip

  static let columnStep: CGFloat = 6.2, rowStep: CGFloat = 5.7, dotSide: CGFloat = 2.7

  /// A grid of dots that stays where it is, with light moving through it.
  private func build(_ effect: AgentEffect, in layer: CALayer) {
    let columns = max(1, Int((bounds.width - Self.dotSide) / Self.columnStep) + 1), path = CGMutablePath()
    let top = (bounds.height - 2 * Self.rowStep - Self.dotSide) / 2
    for row in 0..<3 {
      for column in 0..<columns {
        path.addRoundedRect(in: CGRect(x: CGFloat(column) * Self.columnStep, y: top + CGFloat(row) * Self.rowStep,
                                       width: Self.dotSide, height: Self.dotSide), cornerWidth: 0.5, cornerHeight: 0.5)
      }
    }
    let unlit = CAShapeLayer(), light = CALayer(), grid = CAShapeLayer()
    unlit.path = path
    unlit.fillColor = tint.withAlphaComponent(0.13).cgColor
    grid.path = path
    light.frame = bounds
    light.mask = grid
    layer.addSublayer(unlit)
    layer.addSublayer(light)
    guard effect != .dots else { return twinkle(columns, top, in: light) }
    for row in 0..<3 {
      let period = Self.period(effect), wide = columns + period
      guard let picture = Self.light(effect, row: row, columns: wide, tint: tint) else { continue }
      let lane = CALayer(), width = CGFloat(wide) * Self.columnStep, distance = CGFloat(period) * Self.columnStep
      // A pixel is centred on its dot, so a dot fades from one value to the next as the light passes.
      lane.frame = CGRect(x: Self.dotSide / 2 - Self.columnStep / 2 - distance, y: top + CGFloat(row) * Self.rowStep,
                          width: width, height: Self.dotSide)
      lane.contents = picture
      lane.magnificationFilter = .linear
      light.addSublayer(lane)
      let slide = CABasicAnimation(keyPath: "transform.translation.x")
      slide.fromValue = 0
      slide.toValue = distance
      slide.duration = Double(period) / Self.speed(effect, row: row)
      slide.repeatCount = .infinity
      slide.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 20)
      movers.append((lane, { slide }))
    }
  }

  /// Dots that brighten and fade where they are, each in its own time.
  private func twinkle(_ columns: Int, _ top: CGFloat, in light: CALayer) {
    let picture = CALayer(), count = Int(Self.twinkleLoop * 15)
    // A pixel for each dot, and the grid cuts the dot out of it.
    picture.frame = CGRect(x: (Self.dotSide - Self.columnStep) / 2, y: top + (Self.dotSide - Self.rowStep) / 2,
                           width: CGFloat(columns) * Self.columnStep, height: 3 * Self.rowStep)
    picture.magnificationFilter = .nearest
    picture.contents = Self.twinkles(columns, phase: 0, tint: tint)
    light.addSublayer(picture)
    let tint = self.tint
    movers.append((picture, {
      let play = CAKeyframeAnimation(keyPath: "contents")
      play.values = (0..<count).compactMap { Self.twinkles(columns, phase: CGFloat($0) / CGFloat(count), tint: tint) }
      play.calculationMode = .discrete
      play.duration = Self.twinkleLoop
      play.repeatCount = .infinity
      play.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 15)
      return play
    }))
  }
  static let twinkleLoop = 8.8

  /// How bright one dot is, 0 to 1. It is lit a little over half of the time, about every 2.2 seconds.
  static func twinkle(row: Int, column: Int, phase: CGFloat) -> CGFloat {
    // Fixed and patternless, never a sampled series.
    let n = (UInt32(truncatingIfNeeded: column * 3 + row + 1) &* 2_654_435_761) ^ (UInt32(truncatingIfNeeded: column / 4 + 7) &* 40_503_001)
    let pulses: CGFloat = [4, 4, 4, 3, 5, 4, 4, 4][Int(n >> 5) % 8], start = CGFloat(n >> 16) / 65_536, peak = 0.8 + CGFloat(n >> 9 & 15) / 75
    return max(0, sin(2 * .pi * (phase * pulses + start)) + 0.1) / 1.1 * peak
  }

  private static func twinkles(_ columns: Int, phase: CGFloat, tint: NSColor) -> CGImage? {
    guard let context = CGContext(data: nil, width: columns, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    for row in 0..<3 {
      for column in 0..<columns {
        context.setFillColor(tint.withAlphaComponent(twinkle(row: row, column: column, phase: phase)).cgColor)
        context.fill(CGRect(x: column, y: 2 - row, width: 1, height: 1))
      }
    }
    return context.makeImage()
  }

  private static func period(_ effect: AgentEffect) -> Int { effect == .wave ? 31 : 67 }
  /// Columns each second, to the right.
  static func speed(_ effect: AgentEffect, row: Int) -> Double {
    switch effect {
    case .dots: 0
    case .wave: 10.4
    case .lanes: [7.5, 11.2, 4.6][row]
    }
  }

  /// How bright a dot is, 0 to 1.
  static func brightness(_ effect: AgentEffect, row: Int, column: Int) -> CGFloat {
    let c = column % period(effect)
    switch effect {
    case .dots: return twinkle(row: row, column: column, phase: 0)
    case .wave:
      let height = 1.55 + 1.75 * sin(2 * .pi * CGFloat(c) / CGFloat(period(effect)))
      return min(1, max(0, height - CGFloat(2 - row) + 0.55))
    case .lanes:
      // Dim in front, brightest at its end.
      let place = (c + [0, 40, 20][row]) % period(effect), length = [48, 40, 29][row]
      return place >= length ? 0 : 1 - 0.5 * CGFloat(place) / CGFloat(length - 1)
    }
  }

  private static func light(_ effect: AgentEffect, row: Int, columns: Int, tint: NSColor) -> CGImage? {
    guard let context = CGContext(data: nil, width: columns, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    for column in 0..<columns {
      context.setFillColor(tint.withAlphaComponent(brightness(effect, row: row, column: column)).cgColor)
      context.fill(CGRect(x: column, y: 0, width: 1, height: 1))
    }
    return context.makeImage()
  }
}
