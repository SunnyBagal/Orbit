import ClipCore
import Testing

@Suite("Drop card graphite palette")
struct DropCardContrastTests {
  @Test("Title and subtitle keep AA (4.5:1) on every state's ground; icons keep 3:1")
  func contrast() {
    for (name, state) in DropCardPalette.all {
      #expect(state.inner.a == 1, "\(name): inner ground must be opaque")
      let title = SRGBColor.contrastRatio(foreground: state.title, over: state.inner)
      let subtitle = SRGBColor.contrastRatio(foreground: state.subtitle, over: state.inner)
      let icon = SRGBColor.contrastRatio(foreground: state.iconTint,
                                         over: .composite(state.iconBackground, over: state.inner))
      #expect(title >= PanelPalette.minimumContrastRatio, "\(name): title \(title)")
      #expect(subtitle >= PanelPalette.minimumContrastRatio, "\(name): subtitle \(subtitle)")
      #expect(icon >= 3, "\(name): icon \(icon)")
      print("Drop card \(name): title \(title), subtitle \(subtitle), icon \(icon)")
    }
  }

  @Test("Graphite surfaces, champagne hover, distinct green saved and red rejected states")
  func distinctStates() {
    #expect(DropCardPalette.hover.border == DropCardPalette.accent)
    #expect(DropCardPalette.saved.border == DropCardPalette.success)
    #expect(DropCardPalette.rejected.border == DropCardPalette.reject)
    // Green and red, not two tints of one hue.
    #expect(DropCardPalette.success.g > DropCardPalette.success.r)
    #expect(DropCardPalette.reject.r > DropCardPalette.reject.g)
    // Graphite: the idle ground is a neutral dark, not the old white or red/blue panels.
    let idle = DropCardPalette.idle.inner
    #expect(idle.relativeLuminance < 0.02)
    #expect(max(idle.r, idle.g, idle.b) - min(idle.r, idle.g, idle.b) < 0.02)
  }
}
