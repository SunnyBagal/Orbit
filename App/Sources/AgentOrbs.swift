import AppKit
import os

/// The loading squares made of dots: small round dots of one size, each on or off, and an 8 by 8 order that decides
/// which go on first, so that light is only how many are on.
///
/// Moon, Ripple and Drape follow Fabric Kit's engines of the same names (MIT, see THIRD_PARTY_NOTICES.md), in their thinking
/// state. There time runs on for ever. Here a loop has to end where it began, so a ball is made of equal wedges and turns by
/// exactly one of them, and every wave comes round a whole number of times. The other squares are drawn the same way.
struct AgentOrbs {
  /// Seconds for one loop.
  static func loop(_ effect: AgentEffect) -> Double {
    switch effect {
    case .moon: 8.36
    case .ripple: 7.53
    case .drape: 4.49
    case .dither: 7
    case .halftone, .letters, .orbits, .build: 6
    case .blocks, .rain: 5
    case .ascii: 3
    }
  }

  private static let turn = 2 * Float.pi, on: Float = 0.86, off: Float = 0.13
  private static let bayer: [Float] = (0..<64).map { place in
    let (x, y) = (place % 8, place / 8)
    var v = 0
    for s in [1, 2, 4] { v = v * 4 + [0, 2, 3, 1][(y / s & 1) << 1 | (x / s & 1)] }
    return (Float(v) + 0.5) / 64
  }
  private static func order(_ i: Int, _ j: Int) -> Float { bayer[(j & 7) * 8 + (i & 7)] }
  private static func clamp(_ x: Float) -> Float { max(0, min(1, x)) }
  private static func part(_ x: Float) -> Float { x - x.rounded(.down) }

  private let pixels: UnsafeMutablePointer<UInt8>, width: Int, row: Int
  private let side: Float, scale: Float
  /// Between two dots on the surface, and half a dot.
  private let gap: Float, dot: Float

  /// Draws straight into the bytes of a picture that holds only ink.
  init?(_ context: CGContext, _ side: CGFloat, _ scale: CGFloat) {
    guard let data = context.data else { return nil }
    pixels = data.assumingMemoryBound(to: UInt8.self)
    (width, row) = (context.width, context.bytesPerRow)
    (self.side, self.scale) = (Float(side), Float(scale))
    (gap, dot) = Self.sizes(self.side, self.scale)
  }
  private static func sizes(_ side: Float, _ scale: Float) -> (gap: Float, dot: Float) {
    let gap = gap(side, dots: side * side * (side <= 64 ? 0.6 : 0.42))
    return (gap, max(0.45 / scale, gap * 0.28))
  }

  /// How far a drawing ever reaches from the middle, to each side and up or down. The rest of its square stays empty.
  static func reach(_ effect: AgentEffect, _ side: CGFloat, _ scale: CGFloat) -> CGSize {
    let (gap, dot) = sizes(Float(side), Float(scale)), soft = CGFloat(dot) + 1 / scale
    let (x, y): (CGFloat, CGFloat) = switch effect {
    case .halftone: (0.4385, 0.2385) // the ring, seen from the side
    case .moon, .build, .dither, .rain, .blocks: (0.43, 0.43)
    case .ripple: (0.478, 0.478)
    case .drape: (0.41, 0.43)
    case .orbits: (0.445 + CGFloat(gap) / side, 0.445 + CGFloat(gap) / side)
    case .ascii, .letters: (0.44, 0.44)
    }
    return CGSize(width: x * side + soft, height: y * side + soft)
  }
  private static func gap(_ side: Float, dots: Float) -> Float { side * 0.43 * (4 * .pi / dots).squareRoot() }

  /// One dot, soft at its edge. The brighter of two that touch stays.
  private func put(_ x: Float, _ y: Float, _ lit: Bool, _ size: Float) { put(x, y, lit: lit ? 1 : 0, size) }
  private func put(_ x: Float, _ y: Float, lit: Float, _ size: Float) {
    let cx = x * scale - 0.5, cy = y * scale - 0.5, r = size * scale, full = (Self.off + (Self.on - Self.off) * lit) * 255
    let x0 = max(0, Int(cx - r - 0.5)), x1 = min(width - 1, Int(cx + r + 1.5)), y0 = max(0, Int(cy - r - 0.5)), y1 = min(width - 1, Int(cy + r + 1.5))
    guard x0 <= x1, y0 <= y1 else { return }
    for j in y0...y1 {
      for i in x0...x1 {
        let (dx, dy) = (Float(i) - cx, Float(j) - cy), cover = min(1, r + 0.5 - (dx * dx + dy * dy).squareRoot())
        guard cover > 0 else { continue }
        let at = j * row + i
        pixels[at] = max(pixels[at], UInt8(cover * full))
      }
    }
  }

  func draw(_ effect: AgentEffect, _ phase: CGFloat) {
    let p = Float(phase)
    switch effect {
    case .moon: moon(p)
    case .ripple: ripple(p)
    case .drape: drape(p)
    case .halftone: planet(p)
    case .dither: dither(p)
    case .blocks: liquid(p)
    case .rain: rain(p)
    case .build: build(p)
    case .orbits: orbits(p)
    case .ascii, .letters: break // signs, drawn by AgentArt
    }
  }

  // MARK: A ball

  private struct Point { let x, y, z, order, foot: Float }
  private static let made = OSAllocatedUnfairLock(initialState: (count: 0, wedges: 0, points: [Point]()))

  /// Points spread evenly over a ball that looks the same after each `wedges`th of a turn.
  private static func sphere(_ count: Int, wedges: Int) -> [Point] {
    if let points = made.withLock({ $0.count == count && $0.wedges == wedges ? $0.points : nil }) { return points }
    let each = max(1, count / wedges), wedge = turn / Float(wedges), rows = Float(count).squareRoot().rounded()
    // Each wedge holds the order a whole number of times, so it goes on into the next one.
    let columns = max(1, (2 * rows / Float(8 * wedges)).rounded()) * 8
    var points: [Point] = []
    points.reserveCapacity(each * wedges)
    for i in 0..<each {
      let y = 1 - 2 * (Float(i) + 0.5) / Float(each), r = (1 - y * y).squareRoot(), a = part(Float(i) * 0.381966) * wedge
      let threshold = 0.03 + 0.94 * order(Int(a / wedge * columns), Int((asin(y) / .pi + 0.5) * rows))
      for k in 0..<wedges {
        let a = a + Float(k) * wedge
        points.append(Point(x: r * cos(a), y: y, z: r * sin(a), order: threshold, foot: (1 - y) / 2))
      }
    }
    made.withLock { [points] in $0 = (count, wedges, points) }
    return points
  }

  /// Every dot on the near side of a ball that turns by one wedge in a loop. `each` gets its place on the face, how far it
  /// comes forward and the dot itself, and draws it.
  private func ball(_ radius: Float, wedges: Int, _ p: Float, _ each: (Float, Float, Float, Point) -> Void) {
    let points = Self.sphere(Int(4 * .pi * (radius / gap) * (radius / gap)), wedges: wedges)
    let spin = 0.4 + p * Self.turn / Float(wedges), (cs, sn) = (cos(spin), sin(spin)), (tc, ts) = (cos(Float(0.4)), sin(Float(0.4)))
    for d in points {
      let x = d.x * cs + d.z * sn, back = d.z * cs - d.x * sn, z = d.y * ts + back * tc
      if z >= 0.02 { each(x, d.y * tc - back * ts, z, d) }
    }
  }
  /// Light from above and the left, mostly from the front.
  private static func light(_ x: Float, _ y: Float, _ z: Float) -> Float { max(0, -0.4 * x - 0.45 * y + 0.8 * z) }

  // MARK: After Fabric Kit

  /// A shadow a little larger than the moon crosses it, clears and comes round again.
  private func moon(_ p: Float) {
    let c = side / 2, r = side * 0.43, shadow = p * 4.6 - 2.3
    ball(r, wedges: 3, p) { x, y, z, d in
      let clear = ((x - shadow) * (x - shadow) + y * y).squareRoot() - 1.12
      let lit = min(0.99, Self.clamp((clear + 0.1) / 0.22) * (0.5 + 0.5 * pow(z, 0.8)) * 1.25)
      put(c + x * r, c + y * r, lit > d.order, dot)
    }
  }

  /// Two creases chase each other across the cloth of a ball. Dots bunch into them, and one side of each catches the light.
  private func ripple(_ p: Float) {
    let c = side / 2, r = side * 0.43, (ax, ay) = (cos(Float(0.55)), sin(Float(0.55)))
    func across(_ s: Float) -> Float { s.truncatingRemainder(dividingBy: 3.2) - 1.6 } // off the face at both ends
    let creases = [(across(0.6 + p * 6.4), Float(1), Float(0.2)), (across(2.2 + p * 6.4), 0.85, 0.17)]
    ball(r, wedges: 3, p) { x, y, z, d in
      var (lift, slope, pull) = (Float(0), Float(0), Float(0))
      let along = y * ax - x * ay, over = x * ax + y * ay
      for (place, depth, wide) in creases {
        let e = (over - place - 0.08 * sin(along * 3.2 + p * Self.turn)) / wide, bump = depth * exp(-e * e)
        lift += 0.07 * bump
        slope -= 1.8 * e * bump
        pull -= 0.35 * e * bump * wide
      }
      let x = x + ax * pull, y = y + ay * pull, nx = x - ax * slope * 1.3, ny = y - ay * slope * 1.3
      let lit = Self.light(nx, ny, z) / max(0.001, (nx * nx + ny * ny + z * z).squareRoot()) * (0.45 + 0.55 * pow(z, 0.7))
      put(c + x * r * (1 + lift), c + y * r * (1 + lift), min(0.98, lit * 1.02 + lift * 1.2) > d.order, dot)
    }
  }

  /// A round cloth over an unseen ball. It lifts, settles and turns, and gathers into folds toward its hem.
  private func drape(_ p: Float) {
    let count = min(84, Int((side * 0.45).rounded()) * 2), r = side * 0.38, size = max(0.45 / scale, r * 4.4 / Float(count) * 0.3)
    let breath = 0.5 - 0.5 * cos(p * Self.turn), w = 0.97 - 0.36 * breath * breath
    // The sheet, its folds and its hem look the same after a quarter turn, so that is how far it turns.
    let spin = 0.5 + p * .pi / 2, (cs, sn) = (cos(spin), sin(spin)), (tc, ts) = (cos(Float(0.42)), sin(Float(0.42)))
    for j in 0..<count / 2 {
      for i in 0..<count / 2 {
        let u = (Float(i) + 0.5) / Float(count) * 2, v = (Float(j) + 0.5) / Float(count) * 2, rho = (u * u + v * v).squareRoot()
        guard rho <= 1 else { continue }
        let corner = atan2(v, u), order = Self.order(i, j)
        for quarter in 0..<4 {
          let phi = corner + Float(quarter) * .pi / 2, (c, s) = (cos(phi), sin(phi)), down = rho * 2.2 * (1 + 0.035 * sin(phi * 4 + 1.3))
          var gather = Self.clamp((down - 1.15) / 1.05)
          gather = gather * gather * (3 - 2 * gather)
          let fold = phi * 8 + 0.6 + gather * 0.8, out = 1 + gather * (0.05 + 0.07 * sin(fold)), slope = gather * 0.196 * cos(fold), (st, ct) = (sin(down), cos(down))
          // From a flat disc just above the ball to the ball itself.
          var x = rho * c * 1.15 * (1 - w) + st * c * out * w, y = -1.18 * (1 - w) - ct * out * w, z = rho * s * 1.15 * (1 - w) + st * s * out * w
          var (nx, ny, nz) = ((st * c - s * slope) * w, -1 + (1 - ct) * w, (st * s + c * slope) * w)
          let long = max(0.001, (nx * nx + ny * ny + nz * nz).squareRoot())
          (nx, ny, nz) = (nx / long, ny / long, nz / long)
          let wave = 0.0125 * sin(rho * 9 - p * Self.turn * 2.25 + phi)
          (x, y, z) = (x + nx * wave, y + ny * wave, z + nz * wave)
          let mx = nx * cs + nz * sn, turned = nz * cs - nx * sn, my = ny * tc + turned * ts, front = turned * tc - ny * ts
          guard front >= -0.02 else { continue }
          var lit = max(0, -0.496 * mx - 0.744 * my + 0.447 * front) * (0.55 + 0.45 * front) + 0.375 * wave + 0.2 * front * front
          lit = min(0.98, lit * 1.25)
          put(side / 2 + (x * cs + z * sn) * r, side * 0.48 + (y * tc + (z * cs - x * sn) * ts) * r, lit > order, size)
        }
      }
    }
  }

  // MARK: In the same manner

  /// A planet with a ring that light runs round.
  private func planet(_ p: Float) {
    let c = side / 2, r = side * 0.235, flat: Float = 0.32, (tc, ts) = (cos(Float(-0.42)), sin(Float(-0.42))), (inner, outer) = (side * 0.33, side * 0.475)
    /// A place on the page, seen along the ring: to its right, and toward the eye.
    func ring(_ x: Float, _ y: Float) -> (u: Float, w: Float) { (x * tc + y * ts, (y * tc - x * ts) / flat) }
    ball(r, wedges: 4, p) { x, y, z, d in
      let (u, w) = ring(x * r, y * r), far = (u * u + w * w).squareRoot()
      if w > 0, far > inner - gap, far < outer + gap { return } // the ring passes in front
      put(c + x * r, c + y * r, min(0.98, Self.light(x, y, z) * (0.4 + 0.65 * z)) > d.order, dot)
    }
    let circles = max(2, Int((outer - inner) / gap))
    for k in 0...circles {
      let q = inner + (outer - inner) * Float(k) / Float(circles), eights = max(1, Int(Self.turn * q * 0.72 / gap / 8))
      // It turns by whole groups of eight dots, so that the order fits again.
      let count = eights * 8, move = Float(max(1, (eights + 3) / 6)) / Float(eights)
      for i in 0..<count {
        let a = (Float(i) / Float(count) + p * move) * Self.turn, u = cos(a) * q, w = sin(a) * q
        let x = u * tc - w * flat * ts, y = u * ts + w * flat * tc
        if w < 0, x * x + y * y < (r + gap) * (r + gap) { continue } // behind the planet
        let g = 1 - Self.part(p - a / Self.turn)
        put(c + x, c + y, 0.22 + 0.76 * g * g > Self.order(i, k), dot)
      }
    }
  }

  /// The places of a fixed grid inside the ball: column, row, and x, y and z from -1 to 1.
  private func disc(_ each: (Int, Int, Float, Float, Float) -> Void) {
    let r = side * 0.43, half = Int(r / gap)
    for j in -half...half {
      for i in -half...half {
        let x = Float(i) * gap / r, y = Float(j) * gap / r, d = x * x + y * y
        if d < 0.98 { each(i + 64, j + 64, x, y, (1 - d).squareRoot()) }
      }
    }
  }
  private func put(_ x: Float, _ y: Float, on lit: Bool) { put(x, y, lit: lit ? 1 : 0) }
  private func put(_ x: Float, _ y: Float, lit: Float) { put(side / 2 + x * side * 0.43, side / 2 + y * side * 0.43, lit: lit, dot) }

  /// The places of the same grid, out to the corners.
  private func field(_ each: (Int, Int, Float, Float) -> Void) {
    let r = side * 0.43, half = Int(r / gap)
    for j in -half...half { for i in -half...half { each(i + 64, j + 64, Float(i) * gap / r, Float(j) * gap / r) } }
  }

  /// The light walks round a square.
  private func dither(_ p: Float) {
    let a = p * Self.turn, (lx, ly) = (sin(a), -cos(a))
    field { i, j, x, y in put(x, y, on: min(0.98, 0.4 + 0.55 * (x * lx + y * ly)) > Self.order(i, j)) }
  }

  /// A ball half full. Its surface rolls.
  private func liquid(_ p: Float) {
    let a = p * Self.turn
    disc { i, j, x, y, z in
      let top = 0.02 + 0.15 * sin(x * 2.6 + a) + 0.07 * sin(x * 5.2 - a * 2)
      // Dots come up instead of switching on, or a small one would stand still between two of them.
      let full = Self.clamp((y - top) * 3.4) * (0.5 + 0.5 * z)
      put(x, y, lit: Self.clamp((full - Self.order(i, j)) * 7 + 0.5) * Self.clamp(full * 12))
    }
  }

  /// Drops run down a square of dots, each with a tail.
  private func rain(_ p: Float) {
    field { i, j, x, y in
      let turns = i.isMultiple(of: 3) ? Float(2) : 1, start = Float(AgentNoise.hash(Int32(i), 1))
      let behind = Self.part(p * turns + start - (y + 1) / 2 * 0.8), tail = Self.clamp(1 - behind / 0.42)
      put(x, y, on: tail * tail > Self.order(i, j) * 0.9)
    }
  }

  /// Dot by dot a ball fills from its foot, and empties the same way.
  private func build(_ p: Float) {
    let c = side / 2, r = side * 0.43, front = p * 2.5
    ball(r, wedges: 3, p) { x, y, z, d in
      let there = Self.clamp((front - d.foot) / 0.16) * Self.clamp(1 - (front - 1.25 - d.foot) / 0.16)
      put(c + x * r, c + y * r, there * min(0.98, (0.12 + Self.light(x, y, z)) * (0.5 + 0.5 * z)) > d.order, dot)
    }
  }

  /// Three lights on their paths round a small ball.
  private func orbits(_ p: Float) {
    let c = side / 2, r = side * 0.12
    ball(r, wedges: 4, p) { x, y, z, d in put(c + x * r, c + y * r, Self.light(x, y, z) * 1.15 > d.order, dot) }
    for (path, turns, start) in [(0.215, 3, 0), (0.33, 2, 0.35), (0.445, 1, 0.7)] as [(Float, Float, Float)] {
      let circles = side < 72 ? 2 : 3 // so that the paths stay apart
      for k in 0..<circles {
        let q = side * path + (Float(k) - Float(circles - 1) / 2) * gap, count = max(8, Int(Self.turn * side * path / gap / 8) * 8)
        for i in 0..<count {
          // Every second circle is moved by half a dot.
          let at = (Float(i) + (k == 1 ? 0.5 : 0)) / Float(count), behind = Self.part(p * turns + start - at), g = Self.clamp(1 - behind / 0.7)
          put(c + cos(at * Self.turn) * q, c + sin(at * Self.turn) * q, g * g > Self.order(i, k * 3), dot)
        }
      }
    }
  }
}
