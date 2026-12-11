import Foundation

/// Static panel backdrops sampled in the normalized coordinate space of the *pair*.
public enum PanelBackgroundStyle: String, CaseIterable, Sendable {
  case redBlue = "red-blue"
  case slate
  case orbit
  case aurora

  public static let defaultsKey = "OrbitPanelBackground"
  /// Used whenever the user never picked a background (no stored value, or an unknown one).
  /// An explicit pick, `red-blue` included, is stored and always wins.
  public static let defaultStyle: Self = .slate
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
      // Neutral graphite, the Library's Graphite surface (#232428) into its canvas (#1C1D20).
      [.init(position: 0, color: .init(r: 0x25 / 255, g: 0x26 / 255, b: 0x2A / 255)),
       .init(position: 1, color: .init(r: 0x1C / 255, g: 0x1D / 255, b: 0x20 / 255))]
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
  /// Feathered backing under every row. The vivid fields need it for text contrast; the
  /// graphite Slate field already gives the Library's ink more than 4.5:1, so its rows sit
  /// directly on the surface, like the Library's feed.
  public var rowScrim: SRGBColor {
    self == .slate ? .black.withAlpha(0) : PanelBackgroundPalette.rowScrim
  }
  /// The row backing while selected, under the accent fill and border.
  public var selectedRowScrim: SRGBColor {
    let row = rowScrim
    guard row.a > 0 else { return row }
    return .black.withAlpha(1 - (1 - PanelBackgroundPalette.selection.a) * (1 - row.a))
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

/// The panel chrome, in the Library's Graphite tokens (`LibraryTheme.swift`, design A): its
/// ink, surfaces and champagne accent. Every backdrop shares it. The App probe checks these
/// values against the Library's own tokens so the two can't drift. Pin badges retain their
/// existing black-on-white palette; the Paused badge retains black-on-amber.
public enum PanelBackgroundPalette {
  /// Graphite ink (`primaryText`, #EEECE7).
  public static let ink = SRGBColor(r: 0xEE / 255, g: 0xEC / 255, b: 0xE7 / 255)
  /// Graphite champagne accent (#E3C99A).
  public static let accent = SRGBColor(r: 0xE3 / 255, g: 0xC9 / 255, b: 0x9A / 255)
  public static let primary = ink
  /// Graphite `subtleText`.
  public static let secondary = ink.withAlpha(0.74)
  /// Graphite `mutedText`.
  public static let placeholder = ink.withAlpha(0.68)
  public static let rowScrim = SRGBColor.black.withAlpha(0.35)
  /// Graphite surface (#232428), nearly opaque so labels read on every backdrop.
  public static let labelScrim = SRGBColor(r: 0x23 / 255, g: 0x24 / 255, b: 0x28 / 255, a: 0.96)
  /// Graphite input fill (#2A2B30).
  public static let search = SRGBColor(r: 0x2A / 255, g: 0x2B / 255, b: 0x30 / 255, a: 0.96)
  public static let imageTile = SRGBColor.black.withAlpha(0.30)
  /// Graphite floating surface (#2C2D32) behind a missing image's icon.
  public static let imagePlaceholder = SRGBColor(r: 0x2C / 255, g: 0x2D / 255, b: 0x32 / 255, a: 0.96)
  /// Extra darkening of a selected row's backing on the vivid backdrops.
  public static let selection = SRGBColor.black.withAlpha(0.30)
  /// Graphite `selectedFill`: the selected row's tint.
  public static let selectedFill = accent.withAlpha(0.12)
  /// The selected row's border, and the selected image tile's.
  public static let selectedBorder = accent
  /// Graphite `borderFocus`: the search field while it takes the keyboard.
  public static let focusBorder = accent.withAlpha(0.60)
}
