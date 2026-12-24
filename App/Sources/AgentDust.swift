import AppKit
import QuartzCore

/// The colours of the week's charts, from nothing to the busiest hour.
enum AgentHeat {
  static let ground = NSColor.study(0x0F0D17), rim = NSColor.white.withAlphaComponent(0.09)
  static let stops: [(at: CGFloat, r: CGFloat, g: CGFloat, b: CGFloat)] = [
    (0, 0x25, 0x1F, 0x33), (0.18, 0x3A, 0x2F, 0x63), (0.42, 0x69, 0x4F, 0xC2), (0.6, 0xA8, 0x88, 0xFA),
    (0.74, 0xF5, 0x7F, 0xC6), (0.88, 0xFD, 0xA8, 0x8C), (1, 0xFD, 0xE2, 0x82)]

  static func rgb(_ heat: CGFloat) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
    let t = min(1, max(0, heat))
    var i = 0
    while i < stops.count - 2, t > stops[i + 1].at { i += 1 }
    let a = stops[i], b = stops[i + 1], k = (t - a.at) / (b.at - a.at)
    return (a.r + (b.r - a.r) * k, a.g + (b.g - a.g) * k, a.b + (b.b - a.b) * k)
  }
  static func color(_ heat: CGFloat, alpha: CGFloat = 1) -> CGColor {
    let c = rgb(heat)
    return CGColor(srgbRed: c.r / 255, green: c.g / 255, blue: c.b / 255, alpha: alpha)
  }
  /// For words: the dark end of the scale can't be read on the card.
  static func ink(_ heat: CGFloat) -> NSColor { NSColor(cgColor: color(max(0.58, heat))) ?? .white }
}

/// Smooth noise that is the same every time.
enum AgentNoise {
  @inline(__always) static func hash(_ x: Int32, _ y: Int32) -> Float {
    var h = UInt32(bitPattern: x) &* 374_761_393 &+ UInt32(bitPattern: y) &* 668_265_263
    h = (h ^ (h >> 13)) &* 1_274_126_177
    return Float((h ^ (h >> 16)) & 0xFFFF) / 65_535
  }
  @inline(__always) static func value(_ x: Float, _ y: Float) -> Float {
    let fx = x.rounded(.down), fy = y.rounded(.down), ix = Int32(fx), iy = Int32(fy)
    var u = x - fx, v = y - fy
    u = u * u * (3 - 2 * u)
    v = v * v * (3 - 2 * v)
    let a = hash(ix, iy), b = hash(ix &+ 1, iy), c = hash(ix, iy &+ 1), d = hash(ix &+ 1, iy &+ 1)
    return a + (b - a) * u + (c - a + (a - b - c + d) * u) * v
  }
}

// MARK: - Silk

/// The woven light behind the cards. The render server plays a few small pictures, so Orbit draws nothing while it moves.
final class AgentSilkView: NSView {
  private let cloth = CALayer(), weave = CALayer()
  private var preparing: Task<Void, Never>?, round = 0
  private var built: (size: NSSize, shape: AgentWeekShape)?
  private(set) var isMoving = false
  var shape = AgentWeekShape.grid { didSet { if shape != oldValue { rebuild() } } }
  nonisolated static let cell: CGFloat = 3, loop = 12.0, count = 36

  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    cloth.magnificationFilter = .nearest
    weave.backgroundColor = Self.threads
    layer?.addSublayer(cloth)
    layer?.addSublayer(weave)
    setAccessibilityElement(false)
  }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func layout() { super.layout(); if built?.size != bounds.size { rebuild() } }

  /// Dark threads between the cells.
  private static let threads: CGColor = NSColor(patternImage: NSImage(size: NSSize(width: cell, height: cell), flipped: true) { _ in
    NSColor(white: 0.03, alpha: 0.42).setFill()
    NSRect(x: 0, y: 0, width: 0.5, height: cell).fill()
    NSRect(x: 0.5, y: 0, width: cell - 0.5, height: 0.5).fill()
    return true
  }).cgColor

  /// While the page can be seen and may move.
  func run(_ moves: Bool) {
    guard moves != isMoving else { return }
    isMoving = moves
    if moves { play() } else { stop() }
  }
  private func stop() {
    round += 1
    preparing?.cancel()
    preparing = nil
    cloth.removeAnimation(forKey: "silk")
  }
  private var cells: (w: Int, h: Int) { (Int(ceil(bounds.width / Self.cell)), Int(ceil(bounds.height / Self.cell))) }

  private func rebuild() {
    guard bounds.width > 0, bounds.height > 0 else { return }
    stop()
    built = (bounds.size, shape)
    let (w, h) = cells
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cloth.frame = CGRect(x: 0, y: 0, width: CGFloat(w) * Self.cell, height: CGFloat(h) * Self.cell)
    weave.frame = bounds
    cloth.contents = Self.picture(shape, w, h, phase: 0)
    CATransaction.commit()
    if isMoving { play() }
  }

  private func play() {
    let (w, h) = cells, shape = shape
    guard w > 0, h > 0 else { return }
    round += 1
    preparing = Task.detached(priority: .utility) { [weak self, round] in
      var pictures: [CGImage] = []
      for i in 0..<Self.count {
        guard !Task.isCancelled, let one = Self.picture(shape, w, h, phase: Float(i) / Float(Self.count)) else { return }
        pictures.append(one)
      }
      let made = Pictures(all: pictures)
      await self?.show(made, round)
    }
  }
  private struct Pictures: @unchecked Sendable { let all: [CGImage] }
  private func show(_ made: Pictures, _ which: Int) {
    guard which == round, isMoving else { return }
    preparing = nil
    let play = CAKeyframeAnimation(keyPath: "contents")
    play.values = made.all + made.all.prefix(1)
    play.duration = Self.loop
    play.repeatCount = .infinity
    play.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 24)
    cloth.add(play, forKey: "silk")
  }

  private nonisolated static let bayer: [Float] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5].map { ($0 + 0.5) / 16 }

  /// One picture, a pixel for each cell. `phase` goes round once in a loop, so the last picture meets the first.
  nonisolated static func picture(_ shape: AgentWeekShape, _ w: Int, _ h: Int, phase: Float) -> CGImage? {
    guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
          let pixels = context.data?.bindMemory(to: UInt32.self, capacity: w * h) else { return nil }
    let scale = [UInt32](unsafeUninitializedCapacity: 256) { table, n in
      for i in 0..<256 {
        let c = AgentHeat.rgb(0.1 + 0.9 * CGFloat(i) / 255)
        table[i] = 0xFF00_0000 | UInt32(c.r * 0.92) << 16 | UInt32(c.g * 0.88) << 8 | UInt32(c.b * 0.92)
      }
      n = 256
    }
    let turn = phase * 2 * .pi, go = (x: cos(turn) * 0.45, y: sin(turn) * 0.45)
    let width = Float(w) * Float(cell), height = Float(h) * Float(cell)
    for j in 0..<h {
      let y = Float(j) * Float(cell), low = y / height
      for i in 0..<w {
        let x = Float(i) * Float(cell)
        var u: Float, v: Float
        switch shape {
        case .ridge: // long waves
          u = x / 210
          v = (y + 20 * sin(x / 92 + go.x * 1.6) + 9 * sin(x / 41 - go.y * 2 + 1)) / 17
        case .grid: // blades leaning to the right
          let bend = y + 10 * sin(x / 130 + go.y)
          u = (x * 0.62 - bend * 0.78) / 150
          v = (x * 0.78 + bend * 0.62) / 15
        case .wheel: // rings about a point above the middle
          let dx = x - width * 0.46, dy = (y + height * 0.12) * 1.5, r = (dx * dx + dy * dy).squareRoot()
          u = atan2(dy, dx) * 2.1
          v = r / 21 + 0.8 * sin(u * 1.7 + go.x)
        }
        let long = AgentNoise.value(u + go.x + 40, v * 0.42 + go.y + 9), fine = AgentNoise.value(u * 1.9 - go.y + 7, v + go.x * 0.6 + 31)
        let broad = AgentNoise.value(x / 170 + go.y + 3, y / 90 + go.x + 5)
        let fold = long * 0.62 + fine * 0.38
        let grain = AgentNoise.hash(Int32(i), Int32(j)) * 0.07
        // Rises out of the dark, hottest at the bottom.
        let rise = low * 1.5 - 0.42 + (broad - 0.5) * 0.55 + (fold - 0.5) * 0.9
        let cover = min(1, max(0, rise * 3.2))
        guard cover > bayer[(j & 3) * 4 + (i & 3)] else { pixels[j * w + i] = 0; continue }
        let heat = 0.04 + low * low * 0.5 + (fold - 0.5) * 1.05 + (broad - 0.45) * 0.35 + grain
        pixels[j * w + i] = scale[Int(min(1, max(0, heat)) * 255)]
      }
    }
    return context.makeImage()
  }
}

// MARK: - Dust

/// The dust a chart is made of. Each grain knows where it belongs. A cloud goes ahead of the chart's edge,
/// and grains leave it to settle one after another. Everything follows from the time, so any moment can be drawn.
struct AgentDust {
  struct Grain {
    var home: SIMD2<Float>, from: SIMD2<Float>, off: SIMD2<Float>
    var due: Float // when it has settled
    var gone: Float // when the chart itself is drawn there
    var seed: Float
    var color: UInt32
  }
  static let start: Float = 0.45, sweep: Float = 2.1, spread: Float = 0.5, flight: Float = 0.75
  /// All of them have settled, and all of the card has said what it says.
  static let settled = Double(start + sweep + spread), end = settled + 1.3
  /// Points between two grains.
  static let step: CGFloat = 1.5

  private(set) var grains: [Grain] = []
  private(set) var path: [SIMD2<Float>] = [] // where the cloud goes: the middle of the grains that settle next

  /// `picture` draws the chart in points. `order` is how far along the sweep a point lies, 0 to 1.
  /// The dust comes from `source`, places in the same points, or else up out of the silk.
  init(size: NSSize, order: (CGPoint) -> CGFloat, source: [SIMD2<Float>], room: NSRect, picture: (CGContext) -> Void) {
    let w = Int(size.width / Self.step), h = Int(size.height / Self.step)
    guard w > 0, h > 0, let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
      let pixels = context.data?.bindMemory(to: UInt32.self, capacity: w * h) else { return }
    context.translateBy(x: 0, y: CGFloat(h))
    context.scaleBy(x: 1 / Self.step, y: -1 / Self.step)
    picture(context)
    grains.reserveCapacity(w * h)
    let buckets = 24
    var sums = Array(repeating: SIMD3<Float>(0, 0, 0), count: buckets)
    for j in 0..<h { for i in 0..<w {
      let color = pixels[j * w + i]
      guard color >> 24 > 90 else { continue }
      let n = Int32(j * w + i), a = AgentNoise.hash(n, 1), b = AgentNoise.hash(n, 2), c = AgentNoise.hash(n, 3), d = AgentNoise.hash(n, 4)
      let home = SIMD2(Float(i), Float(j)) * Float(Self.step), place = min(1, max(0, Float(order(CGPoint(x: CGFloat(home.x), y: CGFloat(home.y))))))
      let from: SIMD2<Float>
      if source.isEmpty {
        // Two streams: one near the left, one from the right edge.
        let right = a > 0.62
        from = SIMD2(Float(room.minX) + Float(room.width) * (right ? 0.86 + 0.16 * b : 0.02 + 0.16 * b * b), Float(room.maxY) + 14 - (right ? 190 : 130) * c * c)
      } else {
        from = source[Int(a * Float(source.count - 1))]
      }
      // A round cloud, dense in the middle.
      let angle = b * 2 * .pi, far = (c * c * 0.8 + c * 0.2) * (d > 0.9 ? 2.1 : 1)
      grains.append(Grain(home: home, from: from, off: SIMD2(cos(angle) * 88, sin(angle) * 62) * far,
                          due: Self.start + place * Self.sweep + d * Self.spread * 0.65,
                          gone: Self.start + place * Self.sweep + Self.spread + 0.03, seed: a, color: color | 0xFF00_0000))
      let k = min(buckets - 1, Int(place * Float(buckets)))
      sums[k] += SIMD3(home.x, home.y, 1)
    } }
    var last = SIMD2(Float(size.width / 2), Float(size.height / 2))
    if let first = sums.first(where: { $0.z > 0 }) { last = SIMD2(first.x, first.y) / first.z }
    path = sums.map { if $0.z > 0 { last = SIMD2($0.x, $0.y) / $0.z }; return last }
  }

  /// How much of the sweep has fully settled at `time`.
  static func front(_ time: Double) -> CGFloat { min(1, max(0, CGFloat((Float(time) - start - spread) / sweep))) }

  private func cloud(_ time: Float) -> SIMD2<Float> {
    guard !path.isEmpty else { return .zero }
    let at = min(1, max(0, (time - Self.start + 0.45) / Self.sweep)) * Float(path.count - 1), i = Int(at), k = at - Float(i)
    return path[i] + (path[min(path.count - 1, i + 1)] - path[i]) * k
  }

  @inline(__always) private static func smooth(_ x: Float) -> Float { let t = min(1, max(0, x)); return t * t * (3 - 2 * t) }

  private func place(_ g: Grain, _ time: Float, _ middle: SIMD2<Float>) -> SIMD2<Float> {
    let wind = SIMD2(sin(g.off.y * 0.045 + time * 2.1 + g.seed), cos(g.off.x * 0.038 - time * 1.7 + g.seed * 2))
    let shrink = 1 - 0.35 * Self.smooth((time - Self.start) / Self.sweep)
    let floating = middle + g.off * shrink + wind * 19
    let gather = Self.smooth((time - g.seed * 0.35) / 0.95)
    let arc = SIMD2(0, -46 * sin(gather * .pi) * (0.4 + g.seed))
    let there = g.from + (floating - g.from) * gather + arc + wind * 16 * (1 - gather)
    let leave = min(1, max(0, (time - g.due + Self.flight) / Self.flight)), ease = 1 - (1 - leave) * (1 - leave) * (1 - leave)
    return there + (g.home - there) * ease
  }

  /// Where the grains are, for the chart that comes next.
  func places(_ time: Double, home: Bool = false, moved by: CGPoint = .zero) -> [SIMD2<Float>] {
    let time = Float(time), middle = cloud(time), by = SIMD2(Float(by.x), Float(by.y))
    return stride(from: 0, to: grains.count, by: 3).map { (home ? grains[$0].home : place(grains[$0], time, middle)) + by }
  }

  /// Into a cleared picture. `origin` is where the chart begins, in points from its top left. A grain behind the settled edge is the chart's own.
  func draw(_ time: Double, into pixels: UnsafeMutablePointer<UInt32>, _ w: Int, _ h: Int, scale: CGFloat, origin: CGPoint) {
    let time = Float(time), middle = cloud(time), scale = Float(scale), origin = SIMD2(Float(origin.x), Float(origin.y))
    let appear = min(1, max(0, time / 0.3)), full = Int32((Float(Self.step) * scale - 1).rounded()), small = max(1, Int32(scale.rounded()))
    grains.withUnsafeBufferPointer { all in
      for g in all where time < g.gone {
        let p = (place(g, time, middle) + origin) * scale, home = time >= g.due
        let x = Int32(p.x), y = Int32(p.y), side = home ? (time > g.gone - 0.04 - 0.3 * (g.seed * 13).truncatingRemainder(dividingBy: 1) ? full + 1 : full) : small // the gaps close, here and there, before the chart takes over
        guard x >= 0, y >= 0, Int(x + side) < w, Int(y + side) < h else { continue }
        var color = g.color
        if !home {
          // In the air they are paler and pinker, and some are fainter than others.
          let settle = min(1, max(0, (time - g.due + Self.flight) / Self.flight)), a = appear * (0.62 + 0.38 * (g.seed * 7).truncatingRemainder(dividingBy: 1)) * (0.75 + 0.25 * settle), k = 0.55 * (1 - settle)
          let r = Float(color >> 16 & 255), gr = Float(color >> 8 & 255), b = Float(color & 255), warm = g.seed > 0.55
          color = UInt32(a * 255) << 24 | UInt32((r + ((warm ? 240 : 150) - r) * k) * a) << 16 | UInt32((gr + ((warm ? 150 : 112) - gr) * k) * a) << 8
            | UInt32((b + ((warm ? 190 : 240) - b) * k) * a)
        }
        for v in y..<(y + side) { for u in x..<(x + side) { pixels[Int(v) * w + Int(u)] = color } }
      }
    }
  }
}

/// Shows the dust over the whole page. Its picture is there only while something flies.
final class AgentDustView: NSView {
  private var canvas: CGContext?
  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; setAccessibilityElement(false) }
  required init?(coder: NSCoder) { nil }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  var isEmpty: Bool { canvas == nil }

  func show(_ dust: AgentDust, _ time: Double, origin: CGPoint) {
    let scale = window?.backingScaleFactor ?? 2, w = Int(bounds.width * scale), h = Int(bounds.height * scale)
    guard w > 0, h > 0 else { return }
    if canvas?.width != w || canvas?.height != h {
      canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }
    guard let canvas, let pixels = canvas.data?.bindMemory(to: UInt32.self, capacity: w * h) else { return }
    memset(pixels, 0, w * h * 4)
    dust.draw(time, into: pixels, w, h, scale: scale, origin: origin)
    put(canvas.makeImage())
  }
  func clear() {
    guard canvas != nil else { return }
    canvas = nil
    put(nil)
  }
  private func put(_ picture: CGImage?) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contents = picture
    CATransaction.commit()
  }
}
