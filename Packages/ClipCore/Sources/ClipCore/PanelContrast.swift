import Foundation

/// sRGB color in `0...1` channel space with WCAG 2.1 relative-luminance and contrast math
/// (SPEC "Look", story 74, A026, issue 125).
public struct SRGBColor: Equatable, Sendable {
  public let r: Double
  public let g: Double
  public let b: Double
  public let a: Double

  public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
    self.r = min(max(r, 0), 1)
    self.g = min(max(g, 0), 1)
    self.b = min(max(b, 0), 1)
    self.a = min(max(a, 0), 1)
  }

  public static let black = SRGBColor(r: 0, g: 0, b: 0, a: 1)
  public static let white = SRGBColor(r: 1, g: 1, b: 1, a: 1)

  public func withAlpha(_ alpha: Double) -> SRGBColor {
    SRGBColor(r: r, g: g, b: b, a: alpha)
  }

  /// Standard source-over alpha compositing of `foreground` over an opaque `background`.
  public static func composite(_ foreground: SRGBColor, over background: SRGBColor) -> SRGBColor {
    let alpha = foreground.a
    let inv = 1.0 - alpha
    return SRGBColor(
      r: foreground.r * alpha + background.r * inv,
      g: foreground.g * alpha + background.g * inv,
      b: foreground.b * alpha + background.b * inv,
      a: 1.0
    )
  }

  /// Applies the darkest possible pixel from `PanelSurface.noiseTile(grain:)` (black at `grain / 255`).
  public func darkenedByGrain(_ grain: UInt8) -> SRGBColor {
    Self.composite(SRGBColor.black.withAlpha(Double(grain) / 255.0), over: self)
  }

  /// WCAG 2.1 relative luminance for an opaque sRGB color.
  public var relativeLuminance: Double {
    0.2126 * Self.linearize(r) + 0.7152 * Self.linearize(g) + 0.0722 * Self.linearize(b)
  }

  /// WCAG 2.1 contrast ratio between `foreground` (alpha-composited over `background`) and `background`.
  public static func contrastRatio(foreground: SRGBColor, over background: SRGBColor) -> Double {
    let fg = foreground.a < 1.0 ? composite(foreground, over: background) : foreground
    let l1 = fg.relativeLuminance
    let l2 = background.relativeLuminance
    let lighter = max(l1, l2)
    let darker = min(l1, l2)
    return (lighter + 0.05) / (darker + 0.05)
  }

  private static func linearize(_ channel: Double) -> Double {
    channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
  }
}

/// Shared panel fill, grain, and foreground palette used by Orbit's red (images) and blue (text) panels.
public enum PanelPalette {
  /// Minimum WCAG AA normal-text contrast ratio required by SPEC ("Look", story 74).
  public static let minimumContrastRatio: Double = 4.5

  /// Images (left) panel fill and grain from `OrbitApp.swift`.
  public static let imagesFill = SRGBColor(r: 238.0 / 255.0, g: 91.0 / 255.0, b: 83.0 / 255.0)
  public static let imagesGrain: UInt8 = 9

  /// Text (right) panel fill and grain from `OrbitApp.swift`.
  public static let textFill = SRGBColor(r: 98.0 / 255.0, g: 164.0 / 255.0, b: 245.0 / 255.0)
  public static let textGrain: UInt8 = 13

  /// Primary text and heading color.
  public static let primaryText = SRGBColor.black

  /// Empty-state label color (`NSColor.black.withAlphaComponent(0.8)`).
  public static let emptyStateText = SRGBColor.black.withAlpha(0.8)

  /// Image tile backdrop overlay (`NSColor.black.withAlphaComponent(0.12)`) over the images panel.
  public static let imageTileOverlay = SRGBColor.black.withAlpha(0.12)

  /// Image placeholder icon color inside an image tile (full black so contrast over the
  /// 0.12-black tile backdrop on darkest red grain exceeds 4.5:1; 0.8 alpha was only 4.00:1).
  public static let imagePlaceholderForeground = SRGBColor.black

  /// Pin quick-slot badge backdrop (`NSColor.white.withAlphaComponent(0.92)`).
  public static let pinBadgeBackdrop = SRGBColor.white.withAlpha(0.92)

  /// Search bar capsule at the top of the text panel (white at 0.28 over the blue fill).
  public static let searchBarBackdrop = SRGBColor.white.withAlpha(0.28)

  /// "Type to search…" placeholder and magnifier inside the search bar. Black at 0.65 over
  /// the bar on the darkest blue grain is ≥ 5:1; typed text uses `primaryText`.
  public static let searchPlaceholderText = SRGBColor.black.withAlpha(0.65)

  /// Hairline where the flush image and text panels meet.
  public static let panelSeam = SRGBColor.black.withAlpha(0.14)
}
