import Foundation

/// Static panel backdrops sampled in the normalized coordinate space of the *pair*.
public enum PanelBackgroundStyle: String, CaseIterable, Sendable {
  case redBlue = "red-blue"
  case slate
  case orbit
  case aurora

  public static let defaultsKey = "OrbitPanelBackground"
  public static let defaultStyle: Self = .redBlue
  public var title: String {
    switch self {
    case .redBlue: "Blue / Crimson"
    case .slate: "Quiet Slate"
    case .orbit: "Orbit Graphite"
    case .aurora: "Notch Aurora"
    }
  }

  public struct Stop: Equatable, Sendable {
    public let position: Double
    public let color: SRGBColor
  }
  public struct Glow: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let radiusX: Double
    public let radiusY: Double
    public let color: SRGBColor
  }
  public var stops: [Stop] {
    switch self {
    case .redBlue:
      [.init(position: 0, color: .init(r: 30 / 255, g: 60 / 255, b: 1)),
       .init(position: 0.48, color: .init(r: 106 / 255, g: 43 / 255, b: 217 / 255)),
       .init(position: 1, color: .init(r: 224 / 255, g: 25 / 255, b: 58 / 255))]
    case .slate:
      [.init(position: 0, color: .init(r: 0.18, g: 0.22, b: 0.28)),
       .init(position: 1, color: .init(r: 0.10, g: 0.13, b: 0.18))]
    case .orbit:
      [.init(position: 0, color: .init(r: 27 / 255, g: 32 / 255, b: 31 / 255)),
       .init(position: 1, color: .init(r: 49 / 255, g: 36 / 255, b: 30 / 255))]
    case .aurora:
      [.init(position: 0, color: .init(r: 0.025, g: 0.07, b: 0.15)),
       .init(position: 1, color: .init(r: 0.14, g: 0.055, b: 0.13))]
    }
  }
  public var glows: [Glow] {
    switch self {
    case .redBlue, .slate: []
    case .orbit:
      [.init(x: 0.26, y: 0.85, radiusX: 0.60, radiusY: 0.85,
             color: .init(r: 0.42, g: 0.35, b: 0.29, a: 0.26)),
       .init(x: 0.51, y: 1.03, radiusX: 0.26, radiusY: 0.55,
             color: .init(r: 1, g: 0.62, b: 0.23, a: 0.46))]
    case .aurora:
      [.init(x: 0.26, y: 0.73, radiusX: 0.65, radiusY: 0.90,
             color: .init(r: 0.02, g: 0.76, b: 0.82, a: 0.82)),
       .init(x: 0.76, y: 0.73, radiusX: 0.65, radiusY: 0.90,
             color: .init(r: 1, g: 0.24, b: 0.35, a: 0.80)),
       .init(x: 0.50, y: 0.99, radiusX: 0.43, radiusY: 0.90,
             color: .init(r: 1, g: 0.85, b: 0.64, a: 0.96))]
    }
  }
  /// Contrast belongs to text-bearing surfaces, never to the whole color field.
  public var ringColor: SRGBColor? {
    self == .orbit ? .init(r: 0.95, g: 0.74, b: 0.49, a: 0.28) : nil
  }
  public var grainOpacity: Double {
    switch self { case .redBlue: 0.24; case .slate: 0.035; case .orbit: 0.06; case .aurora: 0.15 }
  }

  /// Grid-test model of the same linear/radial layers, including either extreme of grain.
  public func sample(x: Double, y: Double, grain: Double = 0) -> SRGBColor {
    let x = min(1, max(0, x))
    let stops = self.stops
    var color = stops.last!.color
    for (a, b) in zip(stops, stops.dropFirst()) where x >= a.position && x <= b.position {
      let t = (x - a.position) / (b.position - a.position)
      color = .init(r: a.color.r + (b.color.r - a.color.r) * t,
                    g: a.color.g + (b.color.g - a.color.g) * t,
                    b: a.color.b + (b.color.b - a.color.b) * t)
      break
    }
    for glow in glows {
      let radius = hypot((x - glow.x) / glow.radiusX, (y - glow.y) / glow.radiusY)
      color = .composite(glow.color.withAlpha(glow.color.a * max(0, 1 - radius)), over: color)
    }
    if let ringColor, abs(hypot((x - 0.625) / 0.525, (y - 0.85) / 0.22) - 1) < 0.006 {
      color = .composite(ringColor, over: color)
    }
    return .composite((grain < 0 ? SRGBColor.black : .white).withAlpha(abs(grain) * grainOpacity), over: color)
  }

  /// Channel-wise bound independent of interpolation, overlap, or sampling density.
  /// Every glow may contribute its maximum simultaneously; grain is maximally white.
  public var brightestBound: SRGBColor {
    var bound = SRGBColor(r: stops.map(\.color.r).max()!, g: stops.map(\.color.g).max()!, b: stops.map(\.color.b).max()!)
    for glow in glows {
      let mixed = SRGBColor.composite(glow.color, over: bound)
      bound = .init(r: max(bound.r, mixed.r), g: max(bound.g, mixed.g), b: max(bound.b, mixed.b))
    }
    if let ringColor {
      let mixed = SRGBColor.composite(ringColor, over: bound)
      bound = .init(r: max(bound.r, mixed.r), g: max(bound.g, mixed.g), b: max(bound.b, mixed.b))
    }
    return .composite(.white.withAlpha(grainOpacity), over: bound)
  }

  /// Also bound compositing in linear light, independently of the render server's
  /// working color space. This is deliberately stricter than the sampled model.
  public var brightestLinearBound: SRGBColor {
    func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    func srgb(_ c: Double) -> Double { c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055 }
    let colors = stops.map(\.color)
    var r = colors.map { linear($0.r) }.max()!
    var g = colors.map { linear($0.g) }.max()!
    var b = colors.map { linear($0.b) }.max()!
    for c in glows.map(\.color) + (ringColor.map { [$0] } ?? []) {
      r = max(r, r * (1 - c.a) + linear(c.r) * c.a)
      g = max(g, g * (1 - c.a) + linear(c.g) * c.a)
      b = max(b, b * (1 - c.a) + linear(c.b) * c.a)
    }
    return .init(r: srgb(r * (1 - grainOpacity) + grainOpacity),
                 g: srgb(g * (1 - grainOpacity) + grainOpacity),
                 b: srgb(b * (1 - grainOpacity) + grainOpacity))
  }

}

/// The dark backdrops share a high-contrast foreground system. Pin badges retain
/// their existing black-on-white palette; the Paused badge retains black-on-amber.
public enum PanelBackgroundPalette {
  public static let primary = SRGBColor.white
  public static let secondary = SRGBColor.white.withAlpha(0.90)
  public static let placeholder = SRGBColor.white.withAlpha(0.90)
  public static let rowScrim = SRGBColor.black.withAlpha(0.35)
  public static let labelScrim = SRGBColor.black.withAlpha(0.80)
  public static let search = SRGBColor.black.withAlpha(0.80)
  public static let imageTile = SRGBColor.black.withAlpha(0.30)
  public static let imagePlaceholder = SRGBColor.black.withAlpha(0.80)
  public static let selection = SRGBColor.black.withAlpha(0.30)
}
