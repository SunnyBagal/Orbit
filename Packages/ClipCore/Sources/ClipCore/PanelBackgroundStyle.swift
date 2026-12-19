import Foundation

/// The panels' background: one flat color for the whole notch shape, menu-bar strip included.
/// The stored identifiers are older than these colors and never change, so a saved pick always
/// names a style that still exists.
public enum PanelBackgroundStyle: String, CaseIterable, Sendable {
  case slate
  case orbit
  case aurora
  case redBlue = "red-blue"

  public static let defaultsKey = "OrbitPanelBackground"
  /// Used whenever the user never picked a background (no stored value, or an unknown one).
  public static let defaultStyle: Self = .slate

  public var title: String {
    switch self {
    case .slate: "Notch Black"
    case .orbit: "Graphite"
    case .aurora: "Soft Gray"
    case .redBlue: "Midnight Blue"
    }
  }

  public var color: SRGBColor {
    switch self {
    case .slate: .black
    case .orbit: .init(r: 0x1E / 255, g: 0x1E / 255, b: 0x20 / 255)
    case .aurora: .init(r: 0x38 / 255, g: 0x38 / 255, b: 0x3B / 255)
    case .redBlue: .init(r: 0x10 / 255, g: 0x1B / 255, b: 0x38 / 255)
    }
  }

  /// Rows sit directly on the color: every style gives the ink more than 4.5:1 by itself.
  public var rowScrim: SRGBColor { .black.withAlpha(0) }
  public var selectedRowScrim: SRGBColor { rowScrim }

  /// The color at a point of the pair of panels. Flat, so it is the same everywhere; the contrast
  /// tests sample it as a field.
  public func sample(x: Double, y: Double, grain: Double = 0) -> SRGBColor { color }
  public var brightestBound: SRGBColor { color }
  public var brightestLinearBound: SRGBColor { color }
}

/// The panel chrome: the Library's Graphite ink and champagne accent on neutral near-black
/// surfaces that belong on a dark panel. Every background shares it. Pin badges retain their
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
  /// Labels need no plate on a flat dark background.
  public static let labelScrim = SRGBColor.black.withAlpha(0)
  /// The search field (#1C1C1E).
  public static let search = SRGBColor(r: 0x1C / 255, g: 0x1C / 255, b: 0x1E / 255, a: 0.96)
  public static let imageTile = SRGBColor.black.withAlpha(0.30)
  /// Behind a missing image's icon (#242426).
  public static let imagePlaceholder = SRGBColor(r: 0x24 / 255, g: 0x24 / 255, b: 0x26 / 255, a: 0.96)
  /// The selected row: a neutral fill, like Finder's sidebar.
  public static let selectedFill = SRGBColor(r: 1, g: 1, b: 1, a: 0.15)
  /// The selected image tile's ring, and the selected row's outline under Increase Contrast.
  public static let selectedBorder = ink
  /// Graphite `borderFocus`: the search field while it takes the keyboard.
  public static let focusBorder = accent.withAlpha(0.60)
}
