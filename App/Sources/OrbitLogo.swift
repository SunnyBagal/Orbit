import AppKit

/// Orbit's logo: a planet and its ring. The only drawing of it in the app; colours come from `LogoColour`.
/// Units are the drawing's own, y grows downward, the planet's centre is at 0, 0.
struct OrbitLogo: @unchecked Sendable { // CGPath is immutable
  let planet: CGPath
  let ring: CGPath

  var bounds: CGRect { planet.boundingBoxOfPath.union(ring.boundingBoxOfPath) }

  private init(planet: String, ring: String) {
    self.planet = SVGOutline.parse(planet)
    self.ring = SVGOutline.parse(ring)
  }

  /// From 40 pt wide.
  static let full = OrbitLogo(
    planet: """
    M46.23 -16.28 C40 -10.79 33.3 -5.86 26.36 -1.31 C19.7 3.07 12.81 7.12 5.77 10.86 C-1.27 14.6 -8.47 18.05 -15.82 \
    21.12 C-23.48 24.33 -31.31 27.13 -39.34 29.22 C-43.63 23.42 -46.64 16.73 -48.05 9.65 C-49.36 3.1 -49.32 -3.72 \
    -47.93 -10.25 C-46.63 -16.33 -44.17 -22.14 -40.7 -27.29 C-37.33 -32.3 -33.04 -36.68 -28.1 -40.15 C-23.58 -43.32 \
    -18.51 -45.72 -13.19 -47.2 C-8.48 -48.52 -3.57 -49.11 1.32 -48.98 C5.94 -48.86 10.53 -48.09 14.93 -46.68 C25.07 \
    -43.44 34 -36.85 40.12 -28.14 C42.69 -24.49 44.74 -20.49 46.23 -16.28Z M45.03 19.36 C43.19 23.59 40.79 27.55 \
    37.86 31.11 C30.09 40.55 18.87 46.87 6.75 48.54 C1.48 49.27 -3.89 49.12 -9.12 48.15 C10.32 41.55 28.68 31.78 \
    45.03 19.36Z
    """,
    ring: """
    M36.55 -39.75 C35.41 -40.79 34.23 -41.79 33.01 -42.74 C38.6 -44.06 44.29 -45.09 50.04 -45.39 C53.64 -45.57 \
    57.31 -45.48 60.85 -44.73 C62.99 -44.28 65.1 -43.57 67 -42.47 C68.06 -41.86 69.05 -41.13 69.92 -40.27 C70.59 \
    -39.62 71.19 -38.9 71.72 -38.13 C74.61 -33.84 74.66 -28.41 73.43 -23.54 C72.22 -18.75 69.87 -14.3 67.15 -10.2 \
    C62.86 -3.75 57.52 1.98 51.81 7.19 C45.08 13.34 37.74 18.82 30.07 23.74 C20.88 29.63 11.18 34.73 1.11 38.95 \
    C-11.13 44.08 -24.09 48.11 -37.34 49.51 C-42.39 50.04 -47.52 50.18 -52.56 49.55 C-55.65 49.17 -58.72 48.49 \
    -61.61 47.32 C-63.85 46.41 -65.99 45.2 -67.8 43.59 C-69.01 42.51 -70.07 41.25 -70.88 39.84 C-71.36 39.02 -71.74 \
    38.15 -72.04 37.25 C-73.99 31.25 -71.4 24.97 -68.23 19.9 C-67.63 18.93 -66.98 17.99 -66.32 17.06 C-65.36 15.73 \
    -64.34 14.44 -63.29 13.19 C-62.15 11.83 -60.96 10.5 -59.74 9.21 C-57.86 7.22 -55.9 5.32 -53.89 3.46 C-53.79 \
    5.01 -53.63 6.55 -53.4 8.09 C-55.98 10.83 -58.42 13.7 -60.53 16.82 C-61.91 18.85 -63.16 20.98 -64.12 23.24 \
    C-64.76 24.75 -65.29 26.33 -65.55 27.96 C-65.71 28.99 -65.77 30.04 -65.64 31.08 C-65.55 31.71 -65.39 32.33 \
    -65.12 32.91 C-63.86 35.61 -60.39 36.24 -57.73 36.48 C-57.25 36.53 -56.77 36.56 -56.29 36.58 C-55.47 36.61 \
    -54.65 36.61 -53.84 36.58 C-52.92 36.56 -51.99 36.5 -51.07 36.41 C-50.05 36.32 -49.03 36.2 -48.01 36.06 C-46.5 \
    35.85 -45 35.58 -43.5 35.29 C-41.85 34.96 -40.2 34.58 -38.56 34.17 C-36.31 33.6 -34.08 32.97 -31.86 32.29 \
    C-16.87 27.7 -2.46 21.11 11.26 13.58 C18.36 9.69 25.3 5.49 32 0.94 C37.49 -2.79 42.83 -6.75 47.86 -11.08 C49.51 \
    -12.5 51.13 -13.96 52.71 -15.48 C53.83 -16.57 54.94 -17.68 56 -18.83 C56.95 -19.85 57.87 -20.9 58.75 -21.98 \
    C59.33 -22.7 59.9 -23.43 60.43 -24.18 C60.91 -24.84 61.37 -25.52 61.8 -26.21 C62.05 -26.62 62.3 -27.04 62.53 \
    -27.46 C63.81 -29.8 65.23 -33.03 63.7 -35.59 C63.37 -36.13 62.94 -36.61 62.47 -37.03 C61.69 -37.73 60.78 -38.27 \
    59.84 -38.71 C58.34 -39.4 56.73 -39.85 55.12 -40.16 C52.71 -40.63 50.24 -40.79 47.79 -40.78 C44.02 -40.77 40.27 \
    -40.35 36.55 -39.75Z
    """)

  /// For the menu bar and the smallest icons: thicker ring, wider gap.
  static let small = OrbitLogo(
    planet: """
    M50.19 -25.09 C16.75 -8.37 -16.69 8.35 -50.14 25.07 C-50.49 24.65 -50.69 24.07 -50.92 23.57 C-51.33 22.69 \
    -51.72 21.8 -52.08 20.9 C-53.6 17.1 -54.71 13.13 -55.37 9.08 C-56.74 0.69 -56.18 -8.01 -53.74 -16.16 C-50.74 \
    -26.15 -44.91 -35.2 -37.09 -42.09 C-32.3 -46.32 -26.79 -49.72 -20.86 -52.09 C-15.86 -54.1 -10.57 -55.37 -5.21 \
    -55.86 C0.39 -56.38 6.07 -56.06 11.58 -54.9 C23.02 -52.5 33.55 -46.45 41.43 -37.83 C44.92 -34.01 47.86 -29.72 \
    50.19 -25.09Z M54.97 11.28 C53.84 16.75 51.91 22.04 49.22 26.94 C41.62 40.8 28.2 51.04 12.8 54.63 C6.79 56.04 \
    0.55 56.43 -5.59 55.83 C-11.95 55.2 -18.17 53.46 -23.96 50.74 C-9.79 46.62 3.94 40.85 17.13 34.26 C30.32 27.66 \
    43.16 20.14 54.97 11.28Z
    """,
    ring: """
    M57.77 -29.58 C57.13 -29.7 56.48 -29.79 55.84 -29.85 C53.17 -34.8 49.87 -39.37 46.02 -43.46 C50.23 -44.22 54.55 \
    -44.72 58.83 -44.46 C61.19 -44.32 63.56 -43.93 65.77 -43.09 C67.46 -42.46 69.05 -41.56 70.42 -40.38 C71.62 \
    -39.34 72.63 -38.09 73.38 -36.69 C73.77 -35.97 74.08 -35.23 74.32 -34.46 C76.26 -28.36 73.53 -22.04 70.09 \
    -17.06 C69.45 -16.12 68.76 -15.21 68.06 -14.32 C67.05 -13.06 65.99 -11.84 64.89 -10.66 C63.4 -9.05 61.84 -7.51 \
    60.23 -6.02 C55 -1.16 49.31 3.19 43.44 7.25 C36.18 12.28 28.59 16.85 20.83 21.06 C11.19 26.28 1.25 30.95 -8.94 \
    34.97 C-17.09 38.19 -25.43 41.01 -33.95 43.08 C-39.95 44.54 -46.1 45.67 -52.29 45.85 C-56.23 45.97 -60.29 45.71 \
    -64.05 44.45 C-68.01 43.12 -71.59 40.55 -73.38 36.69 C-73.72 35.95 -73.99 35.2 -74.19 34.42 C-74.47 33.29 -74.6 \
    32.13 -74.59 30.98 C-74.57 29.55 -74.34 28.13 -73.94 26.76 C-73.18 24.15 -71.84 21.75 -70.28 19.53 C-68.02 \
    16.31 -65.27 13.42 -62.39 10.75 C-61.43 16.29 -59.75 21.67 -57.38 26.76 C-57.73 27.31 -58.04 27.88 -58.32 28.46 \
    C-54.79 28.85 -51.12 28.3 -47.65 27.68 C-41.33 26.56 -35.13 24.76 -29.05 22.73 C-18.14 19.07 -7.53 14.53 2.79 \
    9.45 C13.24 4.3 23.43 -1.44 33.12 -7.91 C38.99 -11.84 44.72 -16.03 49.95 -20.79 C51.59 -22.28 53.18 -23.84 \
    54.66 -25.5 C55.8 -26.77 56.9 -28.11 57.77 -29.58Z M59.43 -29.09 C59.37 -29.11 59.32 -29.18 59.26 -29.16 C59.22 \
    -29.14 59.32 -29.09 59.35 -29.05 C59.5 -28.91 59.65 -28.81 59.83 -28.72 C60.02 -28.68 59.91 -28.8 59.82 -28.87 \
    C59.68 -28.97 59.59 -29.01 59.43 -29.09Z M-58.86 30.05 C-58.86 30.01 -58.84 29.89 -58.88 29.92 C-58.93 29.95 \
    -58.92 30.03 -58.93 30.09 C-58.97 30.29 -58.99 30.46 -58.98 30.66 C-58.94 30.74 -58.9 30.73 -58.87 30.63 \
    C-58.81 30.44 -58.84 30.24 -58.86 30.05Z
    """)

  /// Fits the logo to `width` with `point` of the drawing at `at`. For contexts whose y grows downward.
  /// `gap` keeps the planet at least that far from the ring; without it the drawing's own gap stays.
  func draw(_ inks: LogoColour.Inks, width: CGFloat, point: CGPoint, at: CGPoint, gap: CGFloat = 0, in context: CGContext) {
    let zoom = width / bounds.width
    context.saveGState()
    defer { context.restoreGState() }
    context.translateBy(x: at.x, y: at.y)
    context.scaleBy(x: zoom, y: zoom)
    context.translateBy(x: -point.x, y: -point.y)
    if gap > 0 { context.beginTransparencyLayer(auxiliaryInfo: nil) }
    defer { if gap > 0 { context.endTransparencyLayer() } }
    fillPlanet(inks, in: context)
    if gap > 0 {
      context.setBlendMode(.clear)
      context.setLineWidth(2 * gap / zoom)
      context.addPath(ring)
      context.strokePath()
      context.setBlendMode(.normal)
    }
    context.addPath(ring)
    context.setFillColor(inks.ring.cgColor)
    context.fillPath(using: .evenOdd)
  }

  private func fillPlanet(_ inks: LogoColour.Inks, in context: CGContext) {
    context.saveGState()
    defer { context.restoreGState() }
    context.addPath(planet)
    context.clip(using: .evenOdd)
    let box = planet.boundingBoxOfPath
    guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                    colors: [inks.top.cgColor, inks.bottom.cgColor] as CFArray, locations: nil) else { return }
    context.drawLinearGradient(
      gradient,
      start: CGPoint(x: box.midX - box.width * 0.22, y: box.minY + box.height * 0.06),
      end: CGPoint(x: box.midX + box.width * 0.22, y: box.minY + box.height * 0.94),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
  }

  /// The app icon with its body filling `body`. Not for less than 33 pixels, see `icon`.
  static func drawIcon(_ colour: LogoColour, body: CGRect, in context: CGContext) {
    fill(body, colour, context)
    // The middle of the eye, not of the box: the ring pulls up and to the right.
    full.draw(colour.onDark, width: body.width * 0.74, point: CGPoint(x: 0.206, y: -0.051),
              at: CGPoint(x: body.midX, y: body.midY), in: context)
  }

  /// The app icon as macOS wants it, with clear space around the body, `points` wide at `scale`.
  /// 16 and 32 pt at 1x and 16 pt at 2x have their own drawing, set on whole pixels.
  static func icon(_ colour: LogoColour, points: Int, scale: Int) -> CGImage? {
    let pixels = points * scale, side = CGFloat(points)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
    let canvas = CGRect(x: 0, y: 0, width: side, height: side)
    if pixels > 32 {
      drawIcon(colour, body: canvas.insetBy(dx: side * 100 / 1024, dy: side * 100 / 1024), in: context)
    } else {
      let margin: CGFloat = points == 16 ? 1 : 3, box = small.bounds
      fill(canvas.insetBy(dx: margin, dy: margin), colour, context)
      small.draw(colour.onDark, width: points == 16 ? 12 : 20, point: CGPoint(x: box.midX, y: box.midY),
                 at: CGPoint(x: side / 2, y: side / 2 - (scale == 1 ? 0.5 : 0)), in: context)
    }
    return context.makeImage()
  }

  private static func fill(_ body: CGRect, _ colour: LogoColour, _ context: CGContext) {
    context.addPath(outline(body))
    context.setFillColor(colour.ground.cgColor)
    context.fillPath()
  }

  /// The body of a Mac icon: a superellipse.
  private static func outline(_ body: CGRect) -> CGPath {
    let path = CGMutablePath()
    path.addLines(between: (0..<120).map {
      let angle = CGFloat($0) * .pi / 60, x = cos(angle), y = sin(angle)
      return CGPoint(x: body.midX + body.width / 2 * copysign(pow(abs(x), 0.4), x),
                     y: body.midY + body.height / 2 * copysign(pow(abs(y), 0.4), y))
    })
    path.closeSubpath()
    return path
  }
}

/// The colours the logo comes in. The raw values are saved: don't rename them.
enum LogoColour: String, CaseIterable, Sendable {
  case dusk, ember, nightTide, moss, iris
  case inkAndPaper, sorbet, lipstick, taxi, lagoon

  struct Hex: ExpressibleByIntegerLiteral, Sendable {
    let value: UInt32
    init(integerLiteral value: UInt32) { self.value = value }
    var cgColor: CGColor {
      CGColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
              blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }
  }

  /// The planet runs from `top` to `bottom`.
  struct Inks: Sendable { let top, bottom, ring: Hex }

  var title: String {
    switch self {
    case .dusk: "Dusk"
    case .ember: "Ember"
    case .nightTide: "Night tide"
    case .moss: "Moss"
    case .iris: "Iris"
    case .inkAndPaper: "Ink and paper"
    case .sorbet: "Sorbet"
    case .lipstick: "Lipstick"
    case .taxi: "Taxi"
    case .lagoon: "Lagoon"
    }
  }

  /// The icon's body.
  var ground: Hex {
    switch self {
    case .dusk: 0x33102F
    case .ember: 0x12131B
    case .nightTide: 0x0A1C4A
    case .moss: 0x0F2C1F
    case .iris: 0x1D1140
    case .inkAndPaper: 0x1C1B19
    case .sorbet: 0x43285F
    case .lipstick: 0x4A0413
    case .taxi: 0x141414
    case .lagoon: 0x062F33
    }
  }

  /// On `ground`, and in a dark menu bar.
  var onDark: Inks {
    switch self {
    case .dusk: Inks(top: 0xFFC15E, bottom: 0xFF4F6D, ring: 0xFFE3C2)
    case .ember: Inks(top: 0xFF8A3D, bottom: 0xFF4A12, ring: 0xFFFFFF)
    case .nightTide: Inks(top: 0x4F8DFF, bottom: 0x4F8DFF, ring: 0xDCEFFF)
    case .moss: Inks(top: 0xA6E06A, bottom: 0xA6E06A, ring: 0xF3F4D9)
    case .iris: Inks(top: 0xB79AFF, bottom: 0x8157FF, ring: 0xF4E9FF)
    case .inkAndPaper: Inks(top: 0xF3EEE3, bottom: 0xF3EEE3, ring: 0xF3EEE3)
    case .sorbet: Inks(top: 0xFFC2D4, bottom: 0xFFC2D4, ring: 0xCFE8FF)
    case .lipstick: Inks(top: 0xFF9FD0, bottom: 0xFF9FD0, ring: 0xFFD9EC)
    case .taxi: Inks(top: 0xFFD21A, bottom: 0xFFD21A, ring: 0xFFD21A)
    case .lagoon: Inks(top: 0x35D9BD, bottom: 0x35D9BD, ring: 0xFFB199)
    }
  }

  /// In a light menu bar.
  var onLight: Inks {
    switch self {
    case .dusk: Inks(top: 0xDD4F14, bottom: 0xC9185B, ring: 0x4A1140)
    case .ember: Inks(top: 0x14151D, bottom: 0x14151D, ring: 0xE8420A)
    case .nightTide: Inks(top: 0x0E2A78, bottom: 0x0E2A78, ring: 0x1D6CF5)
    case .moss: Inks(top: 0x17563A, bottom: 0x17563A, ring: 0x3F8F1F)
    case .iris: Inks(top: 0x3A1A9E, bottom: 0x3A1A9E, ring: 0x8A4DFF)
    case .inkAndPaper: Inks(top: 0x1C1B19, bottom: 0x1C1B19, ring: 0x1C1B19)
    case .sorbet: Inks(top: 0x7A4FC0, bottom: 0x7A4FC0, ring: 0xD6427F)
    case .lipstick: Inks(top: 0xC20F2C, bottom: 0xC20F2C, ring: 0xC20F2C)
    case .taxi: Inks(top: 0x141414, bottom: 0x141414, ring: 0x141414)
    case .lagoon: Inks(top: 0x07555A, bottom: 0x07555A, ring: 0xE0492A)
    }
  }
}
