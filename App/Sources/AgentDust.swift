import AppKit
import IOSurface
import QuartzCore

/// The colours of the week's charts, from nothing to the busiest hour.
enum AgentHeat {
  /// Increase Contrast. Probes set it themselves.
  nonisolated(unsafe) static var strong: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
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

// MARK: - Memory

/// A large piece of memory straight from the system, empty at first. When nobody holds it any more it is gone at once.
/// malloc keeps what it gets back in large pieces, and Orbit would stay as big as its largest moment.
final class LentMemory {
  let start: UnsafeMutableRawPointer
  private let size: Int
  init?(_ size: Int) {
    guard size > 0, let start = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), start != MAP_FAILED else { return nil }
    (self.start, self.size) = (start, size)
  }
  deinit { munmap(start, size) }
}

// MARK: - Silk

/// The woven light behind the cards. It flows as long as the page is looked at: a small picture, one pixel for each cell of the weave,
/// painted anew thirty times a second. Unseen or at rest it is a still picture and nothing runs.
final class AgentSilkView: NSView {
  private let cloth = CALayer(), weave = CALayer()
  private var canvas: CGContext?
  private(set) var isMoving = false
  /// Where in its flow the silk is, in seconds.
  private var time: Double = 0
  var shape = AgentWeekShape.grid { didSet { if shape != oldValue, isWanted { paint() } } }
  /// A chart page shows. Behind Sessions there is no picture, and nobody would see one.
  private var isWanted = false
  nonisolated static let cell: CGFloat = 3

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
  override func layout() {
    super.layout()
    guard weave.frame != bounds else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    weave.frame = bounds
    CATransaction.commit()
    if isWanted { paint() }
  }

  /// Dark threads between the cells.
  private static let threads: CGColor = NSColor(patternImage: NSImage(size: NSSize(width: cell, height: cell), flipped: true) { _ in
    NSColor(white: 0.03, alpha: 0.42).setFill()
    NSRect(x: 0, y: 0, width: 0.5, height: cell).fill()
    NSRect(x: 0.5, y: 0, width: cell - 0.5, height: 0.5).fill()
    return true
  }).cgColor

  func run(_ moves: Bool) { isMoving = moves }
  /// Lets it flow on by so many seconds.
  func flow(_ seconds: Double) { time += seconds; paint() }
  /// Its picture is made again when the page comes back.
  func letGo() { isWanted = false; canvas = nil; cloth.contents = nil }
  /// Without a size yet, the next layout makes it.
  func comeBack() { isWanted = true; if canvas == nil { paint() } }

  private func paint() {
    let w = Int(ceil(bounds.width / Self.cell)), h = Int(ceil(bounds.height / Self.cell))
    guard w > 0, h > 0 else { return }
    if canvas?.width != w || canvas?.height != h { canvas = Self.canvas(w, h) }
    guard let canvas else { return }
    Self.paint(shape, canvas, time: Float(time))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    cloth.frame = CGRect(x: 0, y: 0, width: CGFloat(w) * Self.cell, height: CGFloat(h) * Self.cell)
    cloth.contents = canvas.makeImage()
    CATransaction.commit()
  }

  nonisolated static func canvas(_ w: Int, _ h: Int) -> CGContext? {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
  }
  private nonisolated static let bayer: [Float] = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5].map { ($0 + 0.5) / 16 }
  /// The scale of the charts, a little muted, so that the cards stay in front.
  private nonisolated static let scale: [UInt32] = (0..<256).map { i in
    let c = AgentHeat.rgb(0.05 + 0.93 * CGFloat(i) / 255), soft: CGFloat = 0.86
    return 0xFF00_0000 | UInt32(c.r * soft) << 16 | UInt32(c.g * soft) << 8 | UInt32(c.b * soft)
  }

  nonisolated static func paint(_ shape: AgentWeekShape, _ canvas: CGContext, time: Float) {
    let w = canvas.width, h = canvas.height
    guard let pixels = canvas.data?.bindMemory(to: UInt32.self, capacity: w * h) else { return }
    let width = Float(w) * Float(cell), height = Float(h) * Float(cell), go = time * 0.075, sway = sin(time * 0.32), swell = cos(time * 0.23)
    bayer.withUnsafeBufferPointer { bayer in scale.withUnsafeBufferPointer { scale in
      for j in 0..<h {
        let y = Float(j) * Float(cell), low = y / height
        for i in 0..<w {
          let x = Float(i) * Float(cell)
          var u: Float, v: Float
          switch shape {
          case .ridge: // long waves
            u = x / 190
            v = (y + (19 + 4 * swell) * sin(x / 88 + sway * 0.7 + time * 0.11) + 8 * sin(x / 37 - time * 0.17 + 1)) / 21
          case .grid: // blades leaning to the right
            let bend = y + 9 * sin(x / 120 + sway * 0.8)
            u = (x * 0.6 - bend * 0.8) / 150
            v = (x * 0.8 + bend * 0.6) / 19
          case .wheel: // rings about a point above the middle
            let dx = x - width * 0.46, dy = (y + height * 0.12) * 1.5, r = (dx * dx + dy * dy).squareRoot()
            u = atan2(dy, dx) * 2.3
            v = r / 25 + 0.7 * sin(u * 1.6 + sway * 0.7)
          }
          // Folds, strands and single fibres, each drifting along the cloth at its own pace.
          let fold = AgentNoise.value(u * 0.8 + go + 40, v * 0.36 + go * 0.4 + 9), strand = AgentNoise.value(u * 1.4 + go * 1.5 + 7, v + 31)
          let fibre = AgentNoise.value(u * 3.1 + go * 2.2 + 11, v * 2.9 + 57)
          let silk = fold * 0.5 + strand * 0.32 + fibre * 0.18 - 0.5
          let rise = low * 1.5 - 0.45 + silk * 1.35
          let cover = min(1, max(0, rise * 3))
          guard cover > bayer[(j & 3) * 4 + (i & 3)] else { pixels[j * w + i] = 0; continue }
          let grain = (AgentNoise.hash(Int32(i), Int32(j)) - 0.5) * 0.07
          let heat = 0.12 + low * low * 0.42 + silk * 1.25 + grain
          pixels[j * w + i] = scale[Int(min(1, max(0, heat)) * 255)]
        }
      }
    } }
  }
}

/// Specks and soft lights that hang in the air. The render server moves them, so they cost Orbit nothing.
final class AgentMotesView: NSView {
  private let air = CAEmitterLayer()
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = true
    setAccessibilityElement(false)
    func cell(_ side: CGFloat, soft: Bool, _ rate: Float, _ alpha: CGFloat) -> CAEmitterCell {
      let c = CAEmitterCell()
      c.contents = Self.speck(side, soft: soft)
      c.contentsScale = 2
      c.birthRate = rate
      c.lifetime = 7
      c.lifetimeRange = 3
      c.velocity = soft ? 3 : 7
      c.velocityRange = 6
      c.emissionRange = 2 * .pi
      c.yAcceleration = -0.8
      c.scaleRange = 0.45
      c.color = CGColor(srgbRed: 0.93, green: 0.72, blue: 0.86, alpha: 0)
      c.alphaSpeed = 0.12 * Float(alpha)
      c.alphaRange = Float(alpha) * 0.5
      return c
    }
    air.emitterCells = [cell(1.5, soft: false, 14, 0.9), cell(20, soft: true, 0.7, 0.14)]
    air.emitterShape = .rectangle
    air.emitterMode = .surface
  }
  required init?(coder: NSCoder) { nil }
  private static func speck(_ side: CGFloat, soft: Bool) -> CGImage? {
    let n = Int(side * 2), c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    let r = CGFloat(n) / 2, white = CGColor(gray: 1, alpha: 1)
    if soft, let light = CGGradient(colorsSpace: nil, colors: [white, CGColor(gray: 1, alpha: 0)] as CFArray, locations: [0.3, 1]) {
      c?.drawRadialGradient(light, startCenter: CGPoint(x: r, y: r), startRadius: 0, endCenter: CGPoint(x: r, y: r), endRadius: r, options: [])
    } else { c?.setFillColor(white); c?.fillEllipse(in: CGRect(x: 0, y: 0, width: n, height: n)) }
    return c?.makeImage()
  }
  override func layout() {
    super.layout()
    air.frame = bounds
    air.emitterPosition = CGPoint(x: bounds.midX, y: bounds.midY)
    air.emitterSize = bounds.size
  }
  func run(_ moves: Bool) {
    if moves, air.superlayer == nil { layer?.addSublayer(air) } else if !moves { air.removeFromSuperlayer() }
  }
}

// MARK: - Dust

/// The dust a chart is made of. Grains rise out of the silk as one stream that runs ahead of the chart's edge, bends over it and settles:
/// first as a pale weave, which then takes its colours and closes. When the page goes, the chart loosens and is carried off.
/// Where a grain is follows from the time alone, so any moment can be drawn.
struct AgentDust {
  struct Grain {
    var home: SIMD2<Float>, scatter: SIMD2<Float>
    var last: SIMD2<Float> // where it was drawn before, for the streak
    var due: Float // when it settles, or lets go
    var seed: Float
    var paint: UInt32 // its pixel of the chart
    var color: SIMD3<Float> { SIMD3(Float(paint >> 16 & 255), Float(paint >> 8 & 255), Float(paint & 255)) * (255 / Float(paint >> 24)) }
  }
  /// The grains, in memory that is gone with the dust.
  struct Grains: RandomAccessCollection {
    private var memory: LentMemory?, marks: LentMemory?
    private(set) var count = 0
    var startIndex: Int { 0 }
    var endIndex: Int { count }
    init() {}
    /// `fill` gets room for `most` grains and says how many it made.
    init(most: Int, _ fill: (UnsafeMutablePointer<Grain>) -> Int) {
      guard let memory = LentMemory(most * MemoryLayout<Grain>.stride) else { return }
      count = fill(memory.start.bindMemory(to: Grain.self, capacity: most))
      self.memory = memory
    }
    subscript(i: Int) -> Grain {
      guard let memory, i >= 0, i < count else { preconditionFailure("no such grain") }
      return memory.start.assumingMemoryBound(to: Grain.self)[i]
    }
    /// The grains and the room for their marks, to work on. Dust that was copied gets its own first.
    fileprivate mutating func change(_ body: (UnsafeMutablePointer<Grain>, UnsafeMutablePointer<Mark>) -> Void) {
      guard count > 0 else { return }
      if !isKnownUniquelyReferenced(&memory) {
        let old = self
        self = Grains(most: old.count) { new in
          for i in 0..<old.count { (new + i).initialize(to: old[i]) }
          return old.count
        }
      }
      if marks == nil { marks = LentMemory(count * MemoryLayout<Mark>.stride) }
      if let memory, let marks { body(memory.start.assumingMemoryBound(to: Grain.self), marks.start.bindMemory(to: Mark.self, capacity: count)) }
    }
  }
  static let start: Float = 0.9, sweep: Float = 3, spread: Float = 0.35
  /// After the edge has passed a place: when the chart itself comes through there, and when no grain is left.
  static let through: Float = 0.55, over: Float = 1.15
  static let settled = Double(start + sweep + over), end = settled + 1.3
  /// How long the dust of the chart before can be seen.
  static let gone = 2.6
  /// Points between two grains.
  static let step: CGFloat = 1.5

  let leaves: Bool
  private(set) var grains = Grains()
  private let plot: NSRect, hub: SIMD2<Float>?, floor: Float
  private var drawn: Float = -1

  /// `picture` draws the chart in points. `order` is how far along the sweep a point lies, 0 to 1. Round a `hub` the stream turns.
  /// `floor` is how low the stream begins.
  init(size: NSSize, plot: NSRect, hub: CGPoint?, floor: CGFloat, leaves: Bool = false, order: (CGPoint) -> CGFloat, picture: (CGContext) -> Void) {
    (self.leaves, self.plot, self.floor) = (leaves, plot, Float(floor))
    self.hub = hub.map { SIMD2(Float($0.x), Float($0.y)) }
    let w = Int(size.width / Self.step), h = Int(size.height / Self.step)
    guard w > 0, h > 0, let context = AgentSilkView.canvas(w, h), let pixels = context.data?.bindMemory(to: UInt32.self, capacity: w * h) else { return }
    context.translateBy(x: 0, y: CGFloat(h))
    context.scaleBy(x: 1 / Self.step, y: -1 / Self.step)
    picture(context)
    // Counted first, so that they need their room only once.
    var most = 0
    for n in 0..<w * h where pixels[n] >> 24 > 90 { most += 1 }
    grains = Grains(most: most) { room in
      var count = 0
      for j in 0..<h { for i in 0..<w {
        let color = pixels[j * w + i], cover = color >> 24
        guard cover > 90 else { continue }
        let n = Int32(j * w + i), a = AgentNoise.hash(n, 1), b = AgentNoise.hash(n, 2), c = AgentNoise.hash(n, 3), d = AgentNoise.hash(n, 4)
        let home = SIMD2(Float(i), Float(j)) * Float(Self.step), place = min(1, max(0, Float(order(CGPoint(x: CGFloat(home.x), y: CGFloat(home.y))))))
        // Most stay near the middle of the stream, a few stray far.
        let angle = b * 2 * .pi, far = (c + a) * 0.5 * c * (d > 0.93 ? 3.4 : 1.25)
        let low = Float((CGFloat(home.y) - plot.minY) / max(1, plot.height))
        let due = leaves ? 0.05 + place * 0.75 + (1 - low) * 0.3 + d * 0.4 : Self.start + place * Self.sweep + d * Self.spread
        (room + count).initialize(to: Grain(home: home, scatter: SIMD2(cos(angle), sin(angle)) * far, last: home, due: due, seed: a, paint: color))
        count += 1
      } }
      return count
    }
  }

  /// How much of the sweep stands as the finished chart at `time`.
  static func front(_ time: Double) -> CGFloat { min(1, max(0, CGFloat((Float(time) - start - 0.8) / sweep))) }
  /// How solid the chart is at a place of the sweep.
  static func solid(_ place: CGFloat, _ time: Double) -> CGFloat {
    CGFloat(smooth((Float(time) - start - Float(place) * sweep - through) / (over - through - 0.12)))
  }

  @inline(__always) private static func smooth(_ x: Float) -> Float { let t = min(1, max(0, x)); return t * t * (3 - 2 * t) }
  /// The air: neighbours are carried the same way.
  @inline(__always) private static func wind(_ p: SIMD2<Float>, _ time: Float) -> SIMD2<Float> {
    let a = p.y * 0.024 + time * 0.9 + 1.4 * sin(p.x * 0.011 - time * 0.5), b = p.x * 0.019 - time * 0.7 + 1.2 * sin(p.y * 0.017 + time * 0.6)
    return SIMD2(sin(a) + 0.45 * sin(p.y * 0.061 - time * 1.3), sin(b) + 0.45 * sin(p.x * 0.053 + time * 1.1))
  }

  private func place(_ g: Grain, _ time: Float) -> SIMD2<Float> {
    let size = SIMD2(Float(plot.width), Float(plot.height)), middle = Float(plot.midY)
    if leaves {
      let age = time - g.due
      guard age > 0 else { return g.home }
      let loose = Self.smooth(age / 0.5), away = Self.smooth(age / 1.5)
      var p = g.home + g.scatter * (5 * loose + 34 * away)
      p.y += (middle - p.y) * 0.45 * away
      p += SIMD2(46 * age * age, -74 * age * age) * (0.8 + 0.3 * g.seed)
      return p + Self.wind(p, time) * (3 * loose + 24 * away)
    }
    let ahead = g.due - time
    guard ahead > 0 else { return g.home }
    // Slow at the end: a grain glides into its place.
    let near = ahead * ahead / (ahead + 0.55), stream = Self.smooth(ahead / 1.05), below = Self.smooth((ahead - 0.75) / 1.15)
    var p = g.home
    if let hub {
      let from = g.home - hub, r = (from.x * from.x + from.y * from.y).squareRoot(), out = r + (size.x * 0.36 - r) * 0.7 * stream
      let turn = atan2(from.y, from.x) + near * 1.15 // on round the clock
      p = hub + SIMD2(cos(turn), sin(turn)) * out
      p.x += 60 * below
    } else {
      p.x += near * size.x * 0.25
      p.y += (middle - p.y) * 0.5 * stream
      p.x += sin(ahead * 2.7) * 26 * stream
    }
    p.y += (floor - p.y) * below
    p += Self.wind(p, time) * (5 * min(1, near * 4) + 25 * stream)
    return p + g.scatter * (9 * min(1, near * 3) + 40 * stream)
  }

  /// The same dust, let go in the middle of its flight.
  func loosened(_ time: Double) -> AgentDust {
    var out = AgentDust(like: self, leaves: true)
    out.grains = Grains(most: grains.count { Float(time) - $0.due > -1.9 }) { room in
      var count = 0
      for var g in grains {
        let since = Float(time) - g.due
        guard since > -1.9 else { continue }
        if since < 0 { g.paint = Self.palePaint }
        (g.home, g.due) = (place(g, Float(time)), since < 0 ? 0 : 0.05 + g.seed * 0.5)
        g.last = g.home
        (room + count).initialize(to: g)
        count += 1
      }
      return count
    }
    return out
  }

  /// Where the grains are.
  func places(_ time: Double) -> [SIMD2<Float>] { grains.map { place($0, Float(time)) } }

  private static let violet = SIMD3<Float>(132, 116, 226), pink = SIMD3<Float>(214, 142, 204), peach = SIMD3<Float>(232, 170, 158), pale = SIMD3<Float>(164, 148, 234)
  private static let palePaint: UInt32 = 0xFFA4_94EA // the same pale

  /// What one grain leaves on a picture: a cell of the weave, or a streak.
  fileprivate struct Mark { var at = SIMD2<Float>(), way = SIMD2<Float>(), color = SIMD3<Float>(), alpha: Float = 0, gap: Float = -1 }

  /// Over what the picture holds. `origin` is where the chart begins, in points from the picture's top left.
  /// The work is shared among the cores, so that a frame is ready long before it is due.
  /// `row` is how many pixels lie between two lines.
  mutating func draw(_ time: Double, into pixels: UnsafeMutablePointer<UInt32>, _ w: Int, _ h: Int, row: Int, scale: CGFloat, origin: CGPoint) {
    let time = Float(time), scale = Float(scale), origin = SIMD2(Float(origin.x), Float(origin.y)), passed = time - drawn, count = grains.count
    guard count > 0 else { return }
    // A streak is as long as the way of a hundredth of a second.
    let blur: Float = drawn >= 0 && passed > 0.001 && passed < 0.1 ? 0.013 / passed : 0
    drawn = time
    let side = Int((Float(Self.step) * scale).rounded()), mover = AgentDust(like: self), part = 1024, bands = 12
    grains.change { grains, marks in
      nonisolated(unsafe) let grains = grains, marks = marks, pixels = pixels
      DispatchQueue.concurrentPerform(iterations: (count + part - 1) / part) { k in
        for i in (k * part)..<min(count, (k + 1) * part) { (marks + i).initialize(to: mover.mark(&grains[i], time, origin, scale, blur)) }
      }
      DispatchQueue.concurrentPerform(iterations: bands) { k in
        let top = h * k / bands, bottom = h * (k + 1) / bands
        for i in 0..<count where marks[i].alpha > 0.01 {
          let m = marks[i]
          if m.gap >= 0 { Self.cell(m, side, pixels, w, row, top, bottom) } else { Self.streak(m, 0.47 * scale, pixels, w, row, top, bottom) }
        }
      }
    }
  }

  private func mark(_ g: inout Grain, _ time: Float, _ origin: SIMD2<Float>, _ scale: Float, _ blur: Float) -> Mark {
    let since = time - g.due
    if leaves ? since > 1.65 : since < -2.35 || since > Self.over { return Mark() }
    if leaves ? since <= 0 : since >= 0 {
      g.last = g.home
      var mark = Mark(at: (g.home + origin) * scale, color: g.color, alpha: 1, gap: 1 - 0.7 * Self.smooth(time / 0.35))
      if !leaves {
        let pale = Self.pale * (0.82 + 0.26 * g.seed)
        mark.color = pale + (g.color - pale) * Self.smooth((since - 0.12 - 0.2 * g.seed) / 0.5)
        mark.gap = 0.3 + 0.7 * Self.smooth((since - 0.5) / 0.4)
        mark.alpha = 1 - Self.smooth((since - Self.over + 0.32) / 0.3)
      }
      return mark
    }
    let p = place(g, time)
    var way = (p - g.last) * scale * blur
    g.last = p
    let long = (way.x * way.x + way.y * way.y).squareRoot()
    if long > 4.5 { way *= 4.5 / long }
    // The colour of the stream changes along it. Near its place a grain grows pale; one that lets go keeps its own a while.
    let along = sin((leaves ? since * 2.2 : -since * 2.5) + g.home.y * 0.03 + g.scatter.x * 0.8), far = min(1, abs(since) / 0.55)
    let tone = along > 0 ? Self.pink + (Self.peach - Self.pink) * along : Self.pink + (Self.violet - Self.pink) * -along
    let near = leaves ? g.color : Self.pale + (g.color - Self.pale) * 0.35
    let seen = leaves ? 1 - Self.smooth((since - 0.75 - 0.35 * g.seed) / 0.55) : Self.smooth((since + 2.3 - 0.35 * g.seed) / 0.5)
    return Mark(at: (p + origin) * scale, way: way, color: near + (tone - near) * far, alpha: seen * (0.6 + 0.4 * (g.seed * 7).truncatingRemainder(dividingBy: 1)))
  }
  private init(like other: AgentDust, leaves: Bool? = nil) { (self.leaves, plot, hub, floor) = (leaves ?? other.leaves, other.plot, other.hub, other.floor) }

  @inline(__always) private static func blend(_ c: SIMD3<Float>, _ a: Float, _ pixel: inout UInt32) {
    let old = pixel, rest = 1 - a
    if old == 0 {
      pixel = UInt32(255 * a) << 24 | UInt32(c.x * a) << 16 | UInt32(c.y * a) << 8 | UInt32(c.z * a)
    } else {
      let r = c.x * a + Float(old >> 16 & 255) * rest, g = c.y * a + Float(old >> 8 & 255) * rest, b = c.z * a + Float(old & 255) * rest
      pixel = UInt32(255 * a + Float(old >> 24) * rest) << 24 | UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
    }
  }
  @inline(__always) private static func cell(_ m: Mark, _ side: Int, _ pixels: UnsafeMutablePointer<UInt32>, _ w: Int, _ row: Int, _ top: Int, _ bottom: Int) {
    let x = Int(m.at.x.rounded()), y = Int(m.at.y.rounded())
    guard x >= 0, x + side <= w, y < bottom, y + side > top else { return }
    for v in max(y, top)..<min(y + side, bottom) { for u in 0..<side {
      blend(m.color, m.alpha * (u == side - 1 || v == y + side - 1 ? m.gap : 1), &pixels[v * row + x + u])
    } }
  }
  /// A short line with soft edges, ending where the grain is. It lies between the pixels as well as on them, so a slow grain glides.
  @inline(__always) private static func streak(_ m: Mark, _ radius: Float, _ pixels: UnsafeMutablePointer<UInt32>, _ w: Int, _ row: Int, _ top: Int, _ bottom: Int) {
    let from = m.at - m.way, long = max(0.0001, m.way.x * m.way.x + m.way.y * m.way.y)
    let high = max(top, Int(min(from.y, m.at.y) - radius)), low = min(bottom - 1, Int(max(from.y, m.at.y) + radius) + 1)
    let left = max(0, Int(min(from.x, m.at.x) - radius)), right = min(w - 1, Int(max(from.x, m.at.x) + radius) + 1)
    guard high <= low, left <= right else { return }
    for y in high...low { for x in left...right {
      let d = SIMD2(Float(x) + 0.5, Float(y) + 0.5) - from, t = min(1, max(0, (d.x * m.way.x + d.y * m.way.y) / long)), e = d - m.way * t
      let cover = min(1, radius + 0.5 - (e.x * e.x + e.y * e.y).squareRoot())
      if cover > 0 { blend(m.color, m.alpha * cover, &pixels[y * row + x]) }
    } }
  }
}

/// Shows the dust over the whole page. Its pictures are there only while something flies. The layer shows them as they are:
/// of a CGImage the system would make a copy each time, as big as the page.
final class AgentDustView: NSView {
  private var sheets: [IOSurface] = [], shown: IOSurface?
  /// Without it the dust would have stronger colours than its chart on a screen that shows more than sRGB.
  private static let colors = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList()
  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; setAccessibilityElement(false) }
  required init?(coder: NSCoder) { nil }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// `draw` gets the cleared picture, its size, the pixels from line to line and its scale.
  func show(_ draw: (UnsafeMutablePointer<UInt32>, Int, Int, Int, CGFloat) -> Void) {
    let scale = window?.backingScaleFactor ?? 2, w = Int(bounds.width * scale), h = Int(bounds.height * scale)
    guard w > 0, h > 0, let sheet = free(w, h) else { return }
    sheet.lock(options: [], seed: nil)
    memset(sheet.baseAddress, 0, sheet.bytesPerRow * h)
    draw(sheet.baseAddress.assumingMemoryBound(to: UInt32.self), w, h, sheet.bytesPerRow / 4, scale)
    sheet.unlock(options: [], seed: nil)
    put(sheet)
  }
  func clear() {
    guard shown != nil || !sheets.isEmpty else { return }
    sheets = []
    put(nil)
  }
  /// One that isn't on the screen any more. Two or three take turns.
  private func free(_ w: Int, _ h: Int) -> IOSurface? {
    sheets.removeAll { $0.width != w || $0.height != h }
    if let sheet = sheets.first(where: { $0 !== shown && !$0.isInUse }) { return sheet }
    guard let sheet = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
    if let colors = Self.colors { IOSurfaceSetValue(sheet, kIOSurfaceColorSpace, colors) }
    if sheets.count > 2 { sheets.removeAll { $0 !== shown } }
    sheets.append(sheet)
    return sheet
  }
  private func put(_ sheet: IOSurface?) {
    shown = sheet
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contents = sheet
    CATransaction.commit()
  }
}
