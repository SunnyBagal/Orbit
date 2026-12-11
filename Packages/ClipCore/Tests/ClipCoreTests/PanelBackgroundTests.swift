import ClipCore
import Testing
import Foundation

@Suite("Continuous panel backgrounds")
struct PanelBackgroundTests {
  @Test("Every style keeps every text role above AA across a dense grid and extreme grain")
  func contrast() {
    for style in PanelBackgroundStyle.allCases {
      var worst = Double.infinity
      for iy in 0...40 {
        for ix in 0...64 {
          for grain in [-1.0, 1.0] {
            let x = Double(ix) / 64
            let y = Double(iy) / 40
            let bg = style.sample(x: x, y: y, grain: grain)
            worst = min(worst, minimumContrast(bg, style: style, includeRow: false))
            if x >= 0.5 {
              // The extra radial backing exists only on the Aurora text side.
              let radius = hypot((x - 0.50) / 0.43, (y - 0.99) / 0.90)
              let local = style == .aurora
                ? SRGBColor.composite(.black.withAlpha(0.72 * max(0, 1 - radius)), over: bg) : bg
              worst = min(worst, minimumContrast(local, style: style))
            }
          }
        }
      }
      #expect(worst >= 4.5, "\(style.rawValue): grid minimum \(worst)")
      let bound = minimumContrast(style.brightestBound, style: style, includeRow: false)
      #expect(bound >= 4.5, "\(style.rawValue): conservative bound \(bound)")
      let linearBound = minimumContrast(style.brightestLinearBound, style: style, linearScrim: true, includeRow: false)
      #expect(linearBound >= 4.5, "\(style.rawValue): linear-light control bound \(linearBound)")
      print("Panel background \(style.rawValue): grid \(worst), conservative bound \(bound), linear-light control bound \(linearBound)")
    }
  }

  private func minimumContrast(_ field: SRGBColor, style: PanelBackgroundStyle, linearScrim: Bool = false,
                               includeRow: Bool = true) -> Double {
    // Thumbnails carry no text; missing-image icons keep their stronger backing.
    // Rows now have spatial grounds, so an impossible all-glows/all-grain bound
    // cannot describe them. The AppKit probe checks every pixel under row titles,
    // including the actual renderer's feathering/blending, with no text or shadow.
    // Keep both conservative bounds for the uniform label/search/icon grounds.
    func over(_ color: SRGBColor, _ bg: SRGBColor) -> SRGBColor {
      guard linearScrim else { return .composite(color, over: bg) }
      func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
      func srgb(_ c: Double) -> Double { c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055 }
      return .init(r: srgb(linear(color.r) * color.a + linear(bg.r) * (1 - color.a)),
                   g: srgb(linear(color.g) * color.a + linear(bg.g) * (1 - color.a)),
                   b: srgb(linear(color.b) * color.a + linear(bg.b) * (1 - color.a)))
    }
    let bg = over(style.rowScrim, field)
    let selected = SRGBColor.composite(PanelBackgroundPalette.selectedFill, over: over(style.selectedRowScrim, field))
    let label = over(PanelBackgroundPalette.labelScrim, field)
    let search = over(PanelBackgroundPalette.search, field)
    let tile = over(PanelBackgroundPalette.imagePlaceholder, field)
    let badge = SRGBColor.composite(PanelPalette.pinBadgeBackdrop, over: bg)
    let paused = SRGBColor.composite(.init(r: 238 / 255, g: 173 / 255, b: 42 / 255, a: 0.96), over: bg)
    var ratios = [
      SRGBColor.contrastRatio(foreground: PanelBackgroundPalette.secondary, over: label),
      SRGBColor.contrastRatio(foreground: PanelBackgroundPalette.placeholder, over: search),
      SRGBColor.contrastRatio(foreground: PanelBackgroundPalette.primary, over: tile),
      SRGBColor.contrastRatio(foreground: .black, over: badge),
      SRGBColor.contrastRatio(foreground: .black, over: paused),
    ]
    if includeRow {
      ratios += [
        SRGBColor.contrastRatio(foreground: PanelBackgroundPalette.primary, over: bg),
        SRGBColor.contrastRatio(foreground: PanelBackgroundPalette.primary, over: selected),
      ]
    }
    return ratios.min()!
  }

  @Test("Default and persistence identifiers are stable; the seam has one continuous coordinate")
  func identifiersAndSeam() {
    #expect(PanelBackgroundStyle.defaultStyle == .slate)
    #expect(Set(PanelBackgroundStyle.allCases.map(\.rawValue)).count == 4)
    for style in PanelBackgroundStyle.allCases {
      for y in [0.0, 0.5, 1.0] {
        let a = style.sample(x: 0.5 - 1e-9, y: y)
        let b = style.sample(x: 0.5 + 1e-9, y: y)
        #expect(abs(a.r - b.r) + abs(a.g - b.g) + abs(a.b - b.b) < 1e-6)
      }
    }
  }
}
