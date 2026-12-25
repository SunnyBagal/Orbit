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
      case .ascii: ascii(context, side, phase)
      case .letters: letters(context, side, phase)
      default: AgentOrbs(context, side, scale)?.draw(effect, phase)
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

  /// One place in a grid, which stops as far from the edge as the dots do: its column and row, its middle in points, and its middle from -1 to 1.
  private struct Cell { let i: Int, j: Int, x: CGFloat, y: CGFloat, u: CGFloat, v: CGFloat, size: CGFloat }
  private static func grid(_ side: CGFloat, _ count: Int, _ each: (Cell) -> Void) {
    let edge = side * 0.06, size = (side - 2 * edge) / CGFloat(count)
    for j in 0..<count {
      for i in 0..<count {
        let a = CGFloat(i) + 0.5, b = CGFloat(j) + 0.5
        each(Cell(i: i, j: j, x: edge + a * size, y: edge + b * size, u: a / CGFloat(count) * 2 - 1, v: b / CGFloat(count) * 2 - 1, size: size))
      }
    }
  }

  /// Signs of one width, each in the middle of its place.
  private struct Signs {
    private let font: CTFont, glyphs: [Character: CGGlyph], drop: CGFloat, half: CGFloat
    init(_ size: CGFloat, _ signs: String) {
      font = NSFont.code(size, .bold)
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

  // MARK: The squares made of signs

  private static let ramp = Array(" .:-=+*#%@")
  private static func ascii(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    let count = 15, signs = Signs(side / CGFloat(count), String(ramp))
    grid(side, count) { c in
      let b = clamp(0.86 * (0.55 + 0.55 * sin(2 * atan2(c.v, c.u) + hypot(c.u, c.v) * 5 - p * turn * 2)))
      ink(context, 0.18 + 0.7 * b)
      signs.draw(ramp[max(1, min(9, Int(b * 10)))], c, context)
    }
  }

  private static let word = Array("SOLTRO"), letterSigns = Array("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789")
  private static func letters(_ context: CGContext, _ side: CGFloat, _ p: CGFloat) {
    let signs = Signs(side * 0.074, String(letterSigns) + String(word)), said = p > 0.42 && p < 0.9
    // An even number of places, so that the word stands in the middle.
    grid(side, 12) { c in
      let on = c.j == 5 && word.indices.contains(c.i - 3) && p > 0.42 + 0.05 * CGFloat(c.i - 3) && p < 0.9
      let step = Int(p * 36 + hash(c.i, c.j) * 3) % 36, wave = 0.5 + 0.5 * sin(turn * (p * 2 - CGFloat(c.i + c.j) / 14))
      ink(context, on ? 0.95 : (0.1 + 0.55 * wave * wave) * (said ? 0.5 : 1))
      signs.draw(on ? word[c.i - 3] : letterSigns[Int(hash(c.i + step * 13, c.j + step * 5) * CGFloat(letterSigns.count))], c, context)
    }
  }
}
