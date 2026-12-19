import Foundation

/// The drop card's colors: black like the notch it hangs from, with the champagne accent while a
/// drag hovers, green once a drop is saved and red when one is rejected. Inner grounds are
/// opaque (premixed over the canvas), so the contrast checks measure exactly what is drawn.
public enum DropCardPalette {
  public struct State: Equatable, Sendable {
    public let inner: SRGBColor
    public let dots: SRGBColor
    public let border: SRGBColor
    public let iconBackground: SRGBColor
    public let iconBorder: SRGBColor
    public let iconTint: SRGBColor
    public let title: SRGBColor
    public let subtitle: SRGBColor
  }

  /// The drop area (#0E0E0F), a step up from the card.
  public static let canvas = SRGBColor(r: 0x0E / 255, g: 0x0E / 255, b: 0x0F / 255)
  /// The card around the drop area, and the preview card.
  public static let card = SRGBColor.black
  /// The icon badge (#1F1F21).
  public static let floating = SRGBColor(r: 0x1F / 255, g: 0x1F / 255, b: 0x21 / 255)
  public static let ink = PanelBackgroundPalette.ink
  public static let accent = PanelBackgroundPalette.accent
  /// Graphite `success` (#5FD38D).
  public static let success = SRGBColor(r: 0x5F / 255, g: 0xD3 / 255, b: 0x8D / 255)
  /// A coral red that keeps 4.5:1 on the dark ground.
  public static let reject = SRGBColor(r: 0xF2 / 255, g: 0x70 / 255, b: 0x6A / 255)

  public static let idle = State(
    inner: canvas,
    dots: ink.withAlpha(0.10),
    border: ink.withAlpha(0.24),
    iconBackground: floating,
    iconBorder: ink.withAlpha(0.13),
    iconTint: ink,
    title: ink,
    subtitle: ink.withAlpha(0.74)
  )

  public static let hover = State(
    inner: .composite(accent.withAlpha(0.08), over: canvas),
    dots: accent.withAlpha(0.22),
    border: accent,
    iconBackground: .composite(accent.withAlpha(0.16), over: floating),
    iconBorder: accent.withAlpha(0.45),
    iconTint: accent,
    title: ink,
    subtitle: ink.withAlpha(0.74)
  )

  public static let saved = State(
    inner: .composite(success.withAlpha(0.10), over: canvas),
    dots: success.withAlpha(0.20),
    border: success,
    iconBackground: success,
    iconBorder: success,
    iconTint: canvas,
    title: ink,
    subtitle: success
  )

  public static let rejected = State(
    inner: .composite(reject.withAlpha(0.10), over: canvas),
    dots: reject.withAlpha(0.20),
    border: reject,
    iconBackground: .composite(reject.withAlpha(0.16), over: floating),
    iconBorder: reject.withAlpha(0.45),
    iconTint: reject,
    title: ink,
    subtitle: reject
  )

  public static let all: [(name: String, state: State)] = [
    ("idle", idle), ("hover", hover), ("saved", saved), ("rejected", rejected),
  ]
}
