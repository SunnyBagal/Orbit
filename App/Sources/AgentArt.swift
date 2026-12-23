import AppKit

/// The drawings of the moving parts, one frame at a time. A picture holds only how much ink each pixel takes, one byte,
/// because everything is in one colour. `phase` runs from 0 to 1 and joins up.
/// Any thread may draw them, so the page never waits for a picture.
enum AgentArt {
  private static let turn = 2 * CGFloat.pi

  static func icon(_ icon: AgentThinking, side: CGFloat, scale: CGFloat, phase: CGFloat) -> CGImage? {
    picture(side, scale) { context in
      switch icon {
      case .orbit: orbit(context, side, phase, moons: 1, flat: 0.5)
      case .twoMoons: orbit(context, side, phase, moons: 2, flat: 0.56)
      case .system: system(context, side, phase)
      }
    }
  }

  static func square(_ effect: AgentEffect, side: CGFloat, scale: CGFloat, phase: CGFloat) -> CGImage? {
    picture(side, scale) { context in
      switch effect {
      case .halftone: halftone(context, side, phase)
      case .ascii: ascii(context, side, phase)
      case .blocks: blocks(context, side, phase)
      case .dither: dither(context, side, phase)
      case .letters: letters(context, side, phase)
      case .rain: rain(context, side, phase)
      case .build: build(context, side, phase)
      case .ripple: ripple(context, side, phase)
      case .orbits: orbits(context, side, phase)
      }
    }
  }

  private static func picture(_ side: CGFloat, _ scale: CGFloat, _ draw: (CGContext) -> Void) -> CGImage? {
    let pixels = Int((side * scale).rounded())
    guard pixels > 0, let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels,
      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return nil }
    // Top-left origin, like every page.
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)
    draw(context)
    return context.makeImage()
  }

  // MARK: Tools

  private static func clamp(_ x: CGFloat) -> CGFloat { max(0, min(1, x)) }
  private static func part(_ x: CGFloat) -> CGFloat { x - x.rounded(.down) }
  private static func ink(_ context: CGContext, _ alpha: CGFloat) { context.setFillColor(gray: 0, alpha: clamp(alpha)) }
  private static func dot(_ context: CGContext, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
    context.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
  }
  /// Fixed and patternless, 0 to 1.
  private static func hash(_ a: Int, _ b: Int = 0) -> CGFloat {
    var h = (UInt32(truncatingIfNeeded: a + 1) &* 374_761_393) ^ (UInt32(truncatingIfNeeded: b + 7) &* 668_265_263)
    h = (h ^ (h >> 13)) &* 1_274_126_177
    return CGFloat(h ^ (h >> 16)) / 4_294_967_296
  }

  /// One place in a grid: its column and row, its middle in points, and its middle from -1 to 1.
  private struct Cell { let i: Int, j: Int, x: CGFloat, y: CGFloat, u: CGFloat, v: CGFloat, size: CGFloat }
  private static func grid(_ side: CGFloat, _ count: Int, _ each: (Cell) -> Void) {
    let size = side / CGFloat(count)
    for j in 0..<count {
      for i in 0..<count {
        let a = CGFloat(i) + 0.5, b = CGFloat(j) + 0.5
        each(Cell(i: i, j: j, x: a * size, y: b * size, u: a / CGFloat(count) * 2 - 1, v: b / CGFloat(count) * 2 - 1, size: size))
      }
    }
  }

  /// The 8 by 8 order in which pixels fill, 0 to 63.
  private static let bayer: [[Int]] = {
    var m = [[0]]
    for _ in 0..<3 {
      let n = m.count, old = m
      m = (0..<2 * n).map { y in (0..<2 * n).map { x in 4 * old[y % n][x % n] + [[0, 2], [3, 1]][y / n][x / n] } }
    }
    return m
  }()

  /// Signs of one width, each in the middle of its place.
  private struct Signs {
    private let font: CTFont, glyphs: [Character: CGGlyph], drop: CGFloat, half: CGFloat
    init(_ size: CGFloat, _ signs: String) {
      font = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
      var all: [Character: CGGlyph] = [:]
      for sign in signs {
        var code = Array(String(sign).utf16), glyph = [CGGlyph](repeating: 0, count: code.count)
        if CTFontGetGlyphsForCharacters(font, &code, &glyph, code.count) { all[sign] = glyph[0] }
      }
      glyphs = all
      drop = CTFontGetCapHeight(font) / 2
      var zero = all["0"] ?? all.values.first ?? 0, advance = CGSize.zero
      CTFontGetAdvancesForGlyphs(font, .horizontal, &zero, &advance, 1)
      half = advance.width / 2
    }
    func draw(_ sign: Character, _ cell: Cell, _ context: CGContext) {
      guard var glyph = glyphs[sign] else { return }
      context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
      // The text matrix turns the glyph upright, and its place counts from there.
      var place = CGPoint(x: cell.x - half, y: -(cell.y + drop))
      CTFontDrawGlyphs(font, &glyph, &place, 1, context)
    }
  }

  // MARK: The icon

  /// Moons that pass in front of a planet and behind it. Everything lies within 0.94 of the half side.
  private static func orbit(_ context: CGContext, _ side: CGFloat, _ phase: CGFloat, moons: Int, flat: CGFloat) {
    let m = side / 2, r = m * 0.94, size: CGFloat = 0.19, path = 0.94 - size, tilt: CGFloat = -0.45, planet: CGFloat = 0.36
    func place(_ a: CGFloat) -> (x: CGFloat, y: CGFloat, z: CGFloat) {
      let x = cos(a) * path, y = sin(a) * path * flat
      return (x * cos(tilt) - y * sin(tilt), x * sin(tilt) + y * cos(tilt), sin(a))
    }
    func put(_ x: CGFloat, _ y: CGFloat, _ s: CGFloat, _ alpha: CGFloat) {
      ink(context, alpha)
      dot(context, m + x * r, m + y * r, s * r)
    }
    func half(front: Bool) {
      for i in 0..<48 {
        let p = place(CGFloat(i) / 48 * turn)
        if (p.z > 0) == front { put(p.x, p.y, 0.045, 0.3) }
      }
      for k in 0..<moons {
        for i in stride(from: 16, through: 0, by: -1) {
          let f = 1 - CGFloat(i) / 17, p = place(phase * turn + CGFloat(k) / CGFloat(moons) * turn - CGFloat(i) * 0.085)
          if (p.z > 0) == front { put(p.x, p.y, size * (0.3 + 0.7 * f) * (0.86 + 0.14 * p.z), (0.08 + 0.92 * f * f) * (p.z > 0 ? 1 : 0.7)) }
        }
      }
    }
    half(front: false)
    // A dark rim keeps a moon that passes behind apart from the planet.
    context.setBlendMode(.destinationOut)
    ink(context, 1)
    dot(context, m, m, (planet + 0.09) * r)
    context.setBlendMode(.normal)
    put(0, 0, planet, 0.95)
    half(front: true)
  }

  /// Seen from above, on two paths. Small enough that the outer moon leaves the last pixel free at 15 points.
  private static func system(_ context: CGContext, _ side: CGFloat, _ phase: CGFloat) {
    let m = side / 2, r = m * 0.9
    func put(_ q: CGFloat, _ a: CGFloat, _ s: CGFloat, _ alpha: CGFloat) {
      ink(context, alpha)
      dot(context, m + cos(a) * q * r, m + sin(a) * q * r, s * r)
    }
    put(0, 0, 0.24, 1)
    for (q, turns, s) in [(0.5, 2, 0.13), (0.79, 1, 0.16)] as [(CGFloat, CGFloat, CGFloat)] {
      for i in stride(from: 18, through: 0, by: -1) {
        let f = 1 - CGFloat(i) / 19
        put(q, phase * turns * turn - CGFloat(i) * 0.07, s * (0.35 + 0.65 * f), 0.06 + 0.94 * f * f)
      }
    }
  }

  // MARK: The squares

  /// How bright a turning planet with a ring is, x and y from -1 to 1.
  private static func planet(_ x: CGFloat, _ y: CGFloat, _ p: CGFloat) -> CGFloat {
    let r = hypot(x, y), size: CGFloat = 0.5, a = p * turn
    var v: CGFloat = 0
    if r < size {
      let z = sqrt(size * size - r * r) / size, light = x / size * cos(a) - y / size * 0.35 + z * (0.55 + 0.45 * sin(a))
      v = clamp(0.3 + 0.7 * clamp(light) + 0.12 * sin(y * 16 + sin(x * 5 + a) * 1.2) * z)
    }
    let c = cos(-0.42 as CGFloat), s = sin(-0.42 as CGFloat), u = x * c - y * s, w = (x * s + y * c) / 0.34, q = hypot(u, w)
    if w > 0, abs(q - 0.9) < 0.3, r < size { v = 0 }
    if abs(q - 0.9) < 0.14, r >= size + 0.05 || w > 0 {
      let g = 1 - part(p - atan2(w, u) / turn)
      v = 0.38 + 0.62 * g * g
    }
    return v
  }

  private static func halftone(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    grid(side, 23) { c in
      let b = planet(c.u, c.v, p)
      ink(context, 0.14 + 0.86 * b)
      dot(context, c.x, c.y, c.size * (0.09 + 0.4 * sqrt(b)))
    }
  }

  private static let ramp = Array(" .:-=+*#%@")
  private static func ascii(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    let signs = Signs(side / 13 * 1.12, String(ramp))
    grid(side, 13) { c in
      let r = hypot(c.u, c.v), b = clamp((0.5 + 0.5 * sin(3 * atan2(c.v, c.u) + r * 7 - p * turn * 2)) * (1.12 - r * 0.8))
      ink(context, 0.25 + 0.75 * b)
      signs.draw(ramp[min(9, Int(b * 10))], c, context)
    }
  }

  private static func blocks(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    grid(side, 12) { c in
      let top = 0.15 + 0.28 * sin(c.u * 3.2 + p * turn) + 0.12 * sin(c.u * 6.1 - p * turn * 2)
      let level = min(4, Int(clamp((c.v + top) * 1.35 + 0.18) * 4.99)), d = c.size / 4, x = c.x - c.size / 2, y = c.y - c.size / 2
      ink(context, [0.1, 0.55, 0.7, 0.85, 1][level])
      switch level {
      case 0: context.fill(CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
      case 4: context.fill(CGRect(x: x, y: y, width: c.size + 0.3, height: c.size + 0.3))
      default:
        for a in 0..<4 {
          for e in 0..<4 where bayer[e][a] % 16 < level * 4 {
            context.fill(CGRect(x: x + CGFloat(a) * d, y: y + CGFloat(e) * d, width: d * 0.92, height: d * 0.92))
          }
        }
      }
    }
  }

  private static func dither(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    let size: CGFloat = 0.82, a = p * turn
    ink(context, 1)
    grid(side, 32) { c in
      let r = hypot(c.u, c.v)
      guard r <= size else { return }
      let z = sqrt(size * size - r * r) / size
      guard clamp(0.06 + 0.98 * clamp(c.u / size * sin(a) + z * cos(a) * 0.95 + 0.08)) > (CGFloat(bayer[c.j % 8][c.i % 8]) + 0.5) / 64 else { return }
      context.fill(CGRect(x: c.x - c.size / 2, y: c.y - c.size / 2, width: c.size * 0.94, height: c.size * 0.94))
    }
  }

  private static let word = Array("ORBIT"), letterSigns = Array("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789")
  private static func letters(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    let signs = Signs(side / 9 * 0.98, String(letterSigns) + String(word)), said = p > 0.42 && p < 0.9
    grid(side, 9) { c in
      let on = c.j == 4 && c.i > 1 && c.i < 7 && p > 0.42 + 0.05 * CGFloat(c.i - 2) && p < 0.9
      let step = Int(p * 36 + hash(c.i, c.j) * 3) % 36, wave = 0.5 + 0.5 * sin(turn * (p * 2 - CGFloat(c.i + c.j) / 12))
      ink(context, on ? 1 : (0.1 + 0.5 * wave * hash(c.i * 7, c.j)) * (said ? 0.55 : 1))
      signs.draw(on ? word[c.i - 2] : letterSigns[Int(hash(c.i + step * 13, c.j + step * 5) * CGFloat(letterSigns.count))], c, context)
    }
  }

  private static let digits = Array("0123456789"), rainCount = 12
  /// How far a number is behind the head of its column. Below 0 the head hasn't come yet.
  private static func behind(_ i: Int, _ j: Int, _ p: CGFloat) -> CGFloat {
    let turns = 1 + (hash(i, 3) * 2).rounded(.down)
    return part(p * turns + hash(i, 1)) * 1.55 - 0.2 - (CGFloat(j) + 0.5) / CGFloat(rainCount)
  }
  private static func rain(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    let signs = Signs(side / CGFloat(rainCount), String(digits) + "·")
    grid(side, rainCount) { c in
      let d = behind(c.i, c.j, p), b = d < 0 ? 0 : clamp(1 - d / 0.6), head = d < 0.09
      guard b > 0 else {
        ink(context, 0.08)
        return signs.draw("·", c, context)
      }
      ink(context, head ? 1 : b * b)
      signs.draw(digits[Int(hash(c.i * 3 + c.j, (head ? Int(p * 24) % 24 : 0) + c.j) * 10)], c, context)
    }
  }
  /// The colours of the rain, a pixel for each number: the first of a column is nearly white.
  static func rainInk(_ tint: CGColor, phase: CGFloat) -> CGImage? {
    guard let context = CGContext(data: nil, width: rainCount, height: rainCount, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.setFillColor(tint)
    context.fill(CGRect(x: 0, y: 0, width: rainCount, height: rainCount))
    context.setFillColor(CGColor(srgbRed: 0xEA / 255, green: 1, blue: 0xF6 / 255, alpha: 1))
    for i in 0..<rainCount {
      for j in 0..<rainCount where (0..<0.09).contains(behind(i, j, phase)) { context.fill(CGRect(x: i, y: rainCount - 1 - j, width: 1, height: 1)) }
    }
    return context.makeImage()
  }

  /// The order in which blocks wind in from the corner, for each place.
  private static let spiral: [Int] = {
    let n = 8
    var order = [Int](repeating: 0, count: n * n), (x0, y0, x1, y1, k) = (0, 0, n - 1, n - 1, 0)
    func next(_ x: Int, _ y: Int) { order[y * n + x] = k; k += 1 }
    while x0 <= x1, y0 <= y1 {
      for x in x0...x1 { next(x, y0) }
      y0 += 1
      if y0 <= y1 { for y in y0...y1 { next(x1, y) } }
      x1 -= 1
      if y0 <= y1, x0 <= x1 { for x in (x0...x1).reversed() { next(x, y1) } }
      y1 -= 1
      if x0 <= x1, y0 <= y1 { for y in (y0...y1).reversed() { next(x0, y) } }
      x0 += 1
    }
    return order
  }()
  private static func build(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    let k = p * 2
    grid(side, 8) { c in
      let at = CGFloat(spiral[c.j * 8 + c.i]) / 64, e = k < 1 ? clamp((k * 1.15 - at) * 7) : clamp(1 - ((k - 1) * 1.15 - at) * 7)
      let s = c.size * (0.18 + 0.7 * e)
      ink(context, 0.14 + 0.86 * e * (0.55 + 0.45 * (1 - at)))
      context.addPath(CGPath(roundedRect: CGRect(x: c.x - s / 2, y: c.y - s / 2, width: s, height: s), cornerWidth: s * 0.18, cornerHeight: s * 0.18, transform: nil))
      context.fillPath()
    }
  }

  private static func ripple(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    grid(side, 17) { c in
      func wave(_ a: CGFloat, _ b: CGFloat) -> CGFloat { sin(hypot(c.u - a, c.v - b) * 9 - p * turn * 2) }
      let b = clamp(0.5 + 0.28 * (wave(-0.5, -0.45) + wave(0.55, 0.5)))
      ink(context, 0.12 + 0.88 * b)
      dot(context, c.x, c.y, c.size * (0.08 + 0.38 * b))
    }
  }

  private static func orbits(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    grid(side, 19) { c in
      let q = hypot(c.u, c.v)
      var b: CGFloat = q < 0.2 ? 1 : 0
      for (r, turns, start) in [(0.42, 3, 0), (0.66, 2, 0.35), (0.9, 1, 0.7)] as [(CGFloat, CGFloat, CGFloat)] where abs(q - r) < 0.075 {
        b = max(b, 0.1 + 0.9 * pow(1 - part(p * turns + start - atan2(c.v, c.u) / turn), 3))
      }
      ink(context, 0.1 + 0.9 * b)
      dot(context, c.x, c.y, c.size * (0.08 + 0.38 * b))
    }
  }
}
