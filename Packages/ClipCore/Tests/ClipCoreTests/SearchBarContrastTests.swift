import ClipCore
import Testing

@Suite("Search bar contrast inside the text panel (issue 215)")
struct SearchBarContrastTests {
  /// The bar's capsule over the darkest pixel of the grainy blue text panel.
  private var darkestBar: SRGBColor {
    SRGBColor.composite(PanelPalette.searchBarBackdrop,
                        over: PanelPalette.textFill.darkenedByGrain(PanelPalette.textGrain))
  }

  /// The bar's capsule over the plain blue fill.
  private var plainBar: SRGBColor {
    SRGBColor.composite(PanelPalette.searchBarBackdrop, over: PanelPalette.textFill)
  }

  @Test("Placeholder and icon stay at or above 4.5:1 on the bar")
  func placeholderIsReadable() {
    for bar in [darkestBar, plainBar] {
      let ratio = SRGBColor.contrastRatio(foreground: PanelPalette.searchPlaceholderText, over: bar)
      #expect(ratio >= PanelPalette.minimumContrastRatio)
    }
  }

  @Test("Typed text stays at or above 4.5:1 on the bar")
  func typedTextIsReadable() {
    for bar in [darkestBar, plainBar] {
      let ratio = SRGBColor.contrastRatio(foreground: PanelPalette.primaryText, over: bar)
      #expect(ratio >= PanelPalette.minimumContrastRatio)
    }
  }
}
