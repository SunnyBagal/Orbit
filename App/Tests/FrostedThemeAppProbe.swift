import AppKit
import ClipCore

/// Standalone probe (T81): the Frosted design and "Match system light and dark".
/// - Every variant (each design's light and dark one) keeps text at 4.5:1 and marks at 3:1 on its
///   surfaces. Frosted's surfaces are composited over its tint over a range of desktops, white and
///   black included, with the blur material's own tint ignored (the worst case).
/// - Each design maps to the agreed light and dark pair; Paper is Graphite's light pair.
/// - Reduce Transparency or Increase Contrast turn Frosted opaque: its layers flattened onto its
///   tint, with Graphite's or Paper's backdrop, and text no weaker than over glass.
/// - The match setting defaults on, reads back, and a change posts only when the variant changes.
@main
@MainActor
enum FrostedThemeAppProbe {
  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var failures: [String] = []
    var pairs = 0
    for design in LibraryDesign.allCases {
      for light in [false, true] {
        // As shown on this Mac: under Increase Contrast or Reduce Transparency, Frosted's fallback.
        let base = LibraryTheme.make(design, light: light)
        let (count, misses, worst) = check(base)
        pairs += count
        failures += misses
        print("  \(misses.isEmpty ? "PASS" : "FAIL") \(design.displayName) \(light ? "light" : "dark") -> \(base.variant.rawValue): \(count) pairs, lowest text \(String(format: "%.2f", worst))")
      }
    }
    do {
      try verifyPairs()
      try verifyFallback()
      try verifyMatchSetting()
    } catch {
      failures.append("\(error)")
    }
    guard failures.isEmpty else {
      print("Frosted theme probe failed:")
      failures.forEach { print("  - \($0)") }
      exit(1)
    }
    print("Frosted theme probe passed: \(pairs) pairs across \(LibraryVariant.allCases.count) variants, pairs, fallback and match setting.")
  }

  struct Failure: Error, CustomStringConvertible { let description: String }

  private static func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw Failure(description: message) }
  }

  // MARK: Contrast

  private static func srgb(_ color: NSColor) -> SRGBColor {
    let c = color.usingColorSpace(.sRGB) ?? color
    return SRGBColor(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: Double(c.alphaComponent))
  }

  private static func over(_ top: NSColor, _ bottom: SRGBColor) -> SRGBColor {
    SRGBColor.composite(srgb(top), over: bottom)
  }

  private static func hex(_ v: UInt32) -> SRGBColor {
    SRGBColor(r: Double((v >> 16) & 0xFF) / 255, g: Double((v >> 8) & 0xFF) / 255, b: Double(v & 0xFF) / 255)
  }

  /// Desktops behind the glass: the extremes, mid gray, and the mockup's wallpaper colors.
  private static let desktops: [SRGBColor] = [.white, .black, hex(0x808080), hex(0xF0BF86), hex(0xC9786A), hex(0x16324F), hex(0x46B0C4)]

  /// What the canvas composites to: itself when opaque; over glass, the tint over each desktop.
  private static func canvases(_ theme: LibraryTheme) -> [SRGBColor] {
    let canvas = srgb(theme.colors.canvas)
    guard theme.isGlass else { return [canvas.withAlpha(1)] }
    return desktops.map { SRGBColor.composite(canvas, over: $0) }
  }

  private static func check(_ theme: LibraryTheme) -> (Int, [String], Double) {
    let c = theme.colors
    var misses: [String] = []
    var count = 0
    var worst = 99.0
    func text(_ name: String, _ fg: NSColor, _ ground: SRGBColor, _ where_: String, min: Double = 4.5) {
      count += 1
      let r = SRGBColor.contrastRatio(foreground: srgb(fg), over: ground)
      if min >= 4.5 { worst = Swift.min(worst, r) }
      if r < min {
        misses.append("\(theme.variant.rawValue): \(name) on \(where_) is \(String(format: "%.2f", r)):1, needs \(min)")
      }
    }
    for (index, canvas) in canvases(theme).enumerated() {
      let at = theme.isGlass ? " (desktop \(index))" : ""
      // Over glass the canvas is the tint; opaque designs also get their backdrop's glow.
      let glow = theme.isGlass ? canvas : SRGBColor.composite(srgb(theme.backdropPalette.glow).withAlpha(min(0.45, 0.18 * Double(theme.backdropPalette.intensity))), over: canvas)
      let lift = theme.isLight && !theme.isGlass ? SRGBColor.composite(SRGBColor.white.withAlpha(0.42 * Double(theme.backdropPalette.intensity)), over: glow) : glow
      let sidebar = over(c.sidebar, canvas)
      let surface = over(c.surface, lift)
      let card = over(c.settingsCard, lift)
      // Over glass no text sits on the bare tint (the window background, gaps and edges): every
      // surface that carries text has its own plate, checked below. Opaque designs keep the canvas.
      let bareCanvas: [(String, SRGBColor)] = theme.isGlass ? [] : [("canvas", lift)]
      let grounds: [(String, SRGBColor)] = bareCanvas + [
        ("surface", surface), ("surface footer", over(c.surfaceFooter, surface)),
        ("selected row", over(c.selectedFill, surface)), ("hovered row", over(c.hoverFill, surface)),
        ("control", over(c.controlFill, surface)), ("control hover", over(c.controlFillHover, surface)),
        ("search field", over(c.inputFill, lift)), ("settings card", card), ("floating toast", over(c.floating, surface)),
        // The Library header sits on a plate of the surface layer; the preview's text sheet on the preview card.
        ("header plate", surface), ("preview text sheet", over(c.surfaceFooter, card)),
        // The standalone Settings window's title bar and toolbar labels sit on this plate.
        ("settings toolbar plate", over(theme.toolbarPlate, lift)),
      ]
      for (name, ground) in grounds {
        text("primary text", c.primaryText, ground, name + at)
        text("subtle text", c.subtleText, ground, name + at)
        text("muted text", c.mutedText, ground, name + at)
      }
      let sidebarGrounds: [(String, SRGBColor)] = [
        ("sidebar", sidebar), ("sidebar hover", over(c.hoverFill, sidebar)), ("sidebar selection", over(c.sidebarSelectedFill, sidebar)),
      ]
      for (name, ground) in sidebarGrounds {
        text("sidebar text", c.sidebarText, ground, name + at)
        text("muted text", c.mutedText, ground, name + at)
        text("sidebar icon", c.sidebarIcon, ground, name + at, min: 3)
      }
      text("accent", c.accent, surface, "surface" + at)
      text("accent", c.accent, over(c.accentFill, surface), "accent fill" + at)
      text("accent", c.accent, over(c.accentFillHover, surface), "accent fill hover" + at)
      text("accent", c.accent, over(c.accentFill, card), "settings accent fill" + at)
      text("success", c.success, card, "settings card" + at)
      text("warning", c.warning, card, "settings card" + at)
      let badge = LibraryCategoryBadgeStyle.colors(c)
      text("category badge", badge.text, over(badge.fill, surface), "badge" + at)
      let button = OrbitButton.simpleColors(theme)
      for fill in button.fills { text("simple button", button.text, over(fill, surface), "button" + at) }
      text("focus border", c.borderFocus, over(c.inputFill, lift), "search field" + at, min: 3)
      // The selected row's outline (drawn under Increase Contrast) against the fill it sits on.
      text("selection outline", c.accent, over(c.selectedFill, surface), "selected row" + at, min: 3)
    }
    return (count, misses, worst)
  }

  // MARK: Pairs, fallback, setting

  private static func verifyPairs() throws {
    let expected: [(LibraryDesign, LibraryVariant, LibraryVariant)] = [
      (.graphite, .paper, .graphite), (.paper, .paper, .paper), (.slate, .slateLight, .slate),
      (.harbor, .harborLight, .harbor), (.frosted, .frostedLight, .frostedDark),
      (.macOS, .macOSLight, .macOSDark), (.classic, .classicLight, .classicDark),
    ]
    try require(Set(expected.map(\.0)) == Set(LibraryDesign.allCases), "every design has its expected pair")
    for (design, light, dark) in expected {
      try require(design.variant(light: true) == light && design.variant(light: false) == dark,
                  "\(design.displayName) should pair \(light.rawValue) and \(dark.rawValue)")
      let plain = NSWorkspace.shared
      guard !plain.accessibilityDisplayShouldIncreaseContrast, !plain.accessibilityDisplayShouldReduceTransparency else { continue }
      let l = LibraryTheme.make(design, light: true), d = LibraryTheme.make(design, light: false)
      try require(l.isLight && d.isLight == (design == .paper), "\(design.displayName): light must be light, and dark dark except for Paper")
      try require(l.design == design && d.design == design, "\(design.displayName): a variant must keep the chosen design")
      try require(l.isGlass == [.classic, .frosted, .macOS].contains(design) && d.isGlass == l.isGlass, "\(design.displayName): only Classic, Frosted and macOS are glass")
    }
    try require(LibraryDesign.allCases.allSatisfy { $0.isNaturallyLight == ($0 == .paper || $0 == .classic) }, "natural variants: Paper and Classic light, the rest dark")
    try require(LibraryDesign(rawValue: "E") == .frosted && LibraryDesign(rawValue: "F") == .macOS && LibraryDesign(rawValue: "G") == .classic
                && Set(LibraryDesign.allCases.map(\.displayName)) == ["Classic", "Graphite", "Paper", "Slate", "Harbor", "Frosted", "macOS"]
                && LibraryDesign.allCases.count == 7, "Frosted is design E, macOS design F and Classic design G, of seven")
    // Glass: the window paints nothing and the tint is translucent; opaque designs paint the canvas.
    let frosted = LibraryTheme.make(.frosted, light: false)
    if frosted.isGlass {
      try require(frosted.windowFill.alphaComponent == 0, "Frosted window fill must be clear")
      try require(frosted.colors.canvas.alphaComponent == LibraryTheme.frostedDarkTintAlpha, "Frosted dark tint alpha")
      try require(frosted.makeBackdropView() is FrostedBackdropView, "Frosted backdrop must be the blur view")
    }
    try require(LibraryTheme.make(.graphite).windowFill.alphaComponent == 1, "Graphite window fill must be opaque")
  }

  private static func verifyFallback() throws {
    for (light, variant) in [(false, LibraryVariant.graphite), (true, .paper)] {
      for (ic, rt) in [(false, true), (true, false), (true, true)] {
        let t = LibraryTheme.make(.frosted, light: light).adjusted(increaseContrast: ic, reduceTransparency: rt)
        try require(!t.isGlass && t.variant == variant && t.design == .frosted && t.isLight == light,
                    "Frosted \(light ? "light" : "dark") with IC=\(ic) RT=\(rt) should be opaque \(variant.rawValue)")
        try require(t.windowFill.alphaComponent == 1 && t.colors.canvas.alphaComponent == 1, "fallback canvas must be opaque")
        if rt {
          try require([t.colors.surface, t.colors.settingsCard, t.colors.surfaceFooter].allSatisfy { $0.alphaComponent == 1 },
                      "Reduce Transparency fallback surfaces must be opaque")
        }
        try require(!(t.makeBackdropView() is FrostedBackdropView), "fallback must not use the blur")
        let glass = LibraryTheme.make(.frosted, light: light).colors
        if LibraryTheme.make(.frosted, light: light).isGlass {
          try require(zip([t.colors.subtleText, t.colors.mutedText, t.colors.sidebarText], [glass.subtleText, glass.mutedText, glass.sidebarText])
                        .allSatisfy { $0.alphaComponent >= $1.alphaComponent }, "fallback text must not be weaker than Frosted's")
          // Opaque tint within a few levels of Graphite's or Paper's canvas.
          let tint = glass.canvas.withAlphaComponent(1).usingColorSpace(.sRGB)!
          try require(t.colors.canvas.usingColorSpace(.sRGB) == tint, "fallback canvas must be Frosted's tint made opaque")
        }
      }
    }
  }

  private static func verifyMatchSetting() throws {
    let suite = "orbit.probe.frosted.\(getpid())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "no scratch defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    try require(LibraryDesign.matchesSystem(in: defaults), "Match system light and dark must default on")
    final class Counter: @unchecked Sendable { var value = 0 }
    let posts = Counter()
    let token = NotificationCenter.default.addObserver(forName: LibraryDesign.didChangeNotification, object: nil, queue: nil) { _ in posts.value += 1 }
    defer { NotificationCenter.default.removeObserver(token) }
    let systemLight = LibraryTheme.systemIsLight
    LibraryTheme.select(.slate, defaults: defaults)
    try require(LibraryTheme.current.design == .slate && LibraryTheme.current.variant == LibraryDesign.slate.variant(light: systemLight),
                "with matching on, Slate shows its \(systemLight ? "light" : "dark") variant")
    LibraryTheme.setMatchesSystem(false, defaults: defaults)
    try require(!LibraryDesign.matchesSystem(in: defaults), "turning matching off must stick")
    try require(LibraryTheme.current.variant == .slate, "with matching off, Slate shows its own dark variant")
    let before = posts.value
    LibraryTheme.setMatchesSystem(false, defaults: defaults)
    try require(posts.value == before, "re-setting the same value must not post")
    LibraryTheme.setMatchesSystem(true, defaults: defaults)
    try require(posts.value == before + (systemLight ? 1 : 0), "turning matching on posts only when the variant changes")
    // Choosing Paper over Graphite still posts (the checkmark moves) even when both show one variant.
    LibraryTheme.select(.graphite, defaults: defaults)
    let mid = posts.value
    LibraryTheme.select(.paper, defaults: defaults)
    try require(posts.value == mid + 1 && LibraryTheme.current.design == .paper, "selecting another design must post")
    LibraryTheme.select(.paper, defaults: defaults)
    try require(posts.value == mid + 1, "re-selecting the shown design must not post")
  }
}
