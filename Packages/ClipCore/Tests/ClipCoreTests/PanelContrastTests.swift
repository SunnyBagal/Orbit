import ClipCore
import Foundation
import Testing

@Suite("Panel WCAG contrast ratios (A026, story 74, issue 125)")
struct PanelContrastTests {
  @Test("WCAG relative luminance and contrast ratio match reference values")
  func wcagReferenceMath() {
    #expect(abs(SRGBColor.black.relativeLuminance - 0.0) < 1e-9)
    #expect(abs(SRGBColor.white.relativeLuminance - 1.0) < 1e-9)
    #expect(abs(SRGBColor.contrastRatio(foreground: .black, over: .white) - 21.0) < 1e-9)
    #expect(abs(SRGBColor.contrastRatio(foreground: .white, over: .black) - 21.0) < 1e-9)
    #expect(abs(SRGBColor.contrastRatio(foreground: .black, over: .black) - 1.0) < 1e-9)

    // Alpha compositing black at 0.5 over white gives sRGB (0.5, 0.5, 0.5) whose contrast vs white is ~3.95:1.
    let midGrayRatio = SRGBColor.contrastRatio(foreground: SRGBColor.black.withAlpha(0.5), over: .white)
    #expect(midGrayRatio > 3.9 && midGrayRatio < 4.0)
  }

  @Test("Every text, empty-state, placeholder, and badge foreground reaches >= 4.5:1 on darkest panel grain")
  func panelForegroundsMeetMinimumContrastAtDarkestGrain() {
    let darkestImages = PanelPalette.imagesFill.darkenedByGrain(PanelPalette.imagesGrain)
    let darkestText = PanelPalette.textFill.darkenedByGrain(PanelPalette.textGrain)
    let darkestImageTile = SRGBColor.composite(PanelPalette.imageTileOverlay, over: darkestImages)
    let minRatio = PanelPalette.minimumContrastRatio

    // 1. Primary black text on both panels at darkest grain.
    let imagesPrimary = SRGBColor.contrastRatio(foreground: PanelPalette.primaryText, over: darkestImages)
    let textPrimary = SRGBColor.contrastRatio(foreground: PanelPalette.primaryText, over: darkestText)
    #expect(imagesPrimary >= minRatio, "primary black on darkest images panel was \(imagesPrimary):1")
    #expect(textPrimary >= minRatio, "primary black on darkest text panel was \(textPrimary):1")

    // 2. Empty-state label (black at 0.8 alpha) on both panels at darkest grain.
    let imagesEmpty = SRGBColor.contrastRatio(foreground: PanelPalette.emptyStateText, over: darkestImages)
    let textEmpty = SRGBColor.contrastRatio(foreground: PanelPalette.emptyStateText, over: darkestText)
    #expect(imagesEmpty >= minRatio, "empty-state label on darkest images panel was \(imagesEmpty):1")
    #expect(textEmpty >= minRatio, "empty-state label on darkest text panel was \(textEmpty):1")

    // 3. Image placeholder icon over the 0.12-black tile surface on darkest images panel.
    let placeholderRatio = SRGBColor.contrastRatio(
      foreground: PanelPalette.imagePlaceholderForeground,
      over: darkestImageTile
    )
    #expect(placeholderRatio >= minRatio, "image placeholder on darkest red tile was \(placeholderRatio):1")

    // 4. Quick-slot pin badge (black on white @ 0.92) over both panels at darkest grain.
    let imagesBadgeBg = SRGBColor.composite(PanelPalette.pinBadgeBackdrop, over: darkestImages)
    let textBadgeBg = SRGBColor.composite(PanelPalette.pinBadgeBackdrop, over: darkestText)
    #expect(SRGBColor.contrastRatio(foreground: PanelPalette.primaryText, over: imagesBadgeBg) >= minRatio)
    #expect(SRGBColor.contrastRatio(foreground: PanelPalette.primaryText, over: textBadgeBg) >= minRatio)
  }
}
