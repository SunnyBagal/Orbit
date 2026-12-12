import AppKit
import ClipCore

/// Standalone probe: every Library design keeps text at WCAG AA (4.5:1) on every surface it is
/// drawn on, and icons and focus marks at 3:1. Translucent fills are composited over what they
/// sit on, and the canvas is also checked under the backdrop's brightest glow, so a lighter or
/// warmer design can't quietly lose contrast. Uses ClipCore's `SRGBColor.contrastRatio`.
@main
@MainActor
enum LibraryThemeContrastAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    var failures: [String] = []
    var checked = 0
    for design in LibraryDesign.allCases {
      let theme = LibraryTheme.make(design)
      let (count, misses) = check(theme)
      checked += count
      failures += misses
      let worst = worstTextRatio(theme)
      let worstMark = markPairs(theme).map { ratio($0.1, $0.2) }.min() ?? 0
      print("  \(misses.isEmpty ? "PASS" : "FAIL") \(design.rawValue) \(design.displayName): \(count) pairs, lowest text ratio \(String(format: "%.2f", worst)), lowest icon ratio \(String(format: "%.2f", worstMark))")
    }
    do {
      try verifySelectionRoundTrip()
    } catch {
      failures.append("\(error)")
    }
    guard failures.isEmpty else {
      print("Library theme contrast probe failed:")
      failures.forEach { print("  - \($0)") }
      exit(1)
    }
    print("Library theme contrast probe passed: \(checked) text and icon pairs across \(LibraryDesign.allCases.count) designs meet WCAG AA.")
  }

  // MARK: Colors

  private static func srgb(_ color: NSColor) -> SRGBColor {
    let c = color.usingColorSpace(.sRGB) ?? color
    return SRGBColor(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: Double(c.alphaComponent))
  }

  private static func over(_ top: NSColor, _ bottom: SRGBColor) -> SRGBColor {
    SRGBColor.composite(srgb(top), over: bottom)
  }

  private struct Ground {
    let name: String
    let color: SRGBColor
  }

  /// Every surface Library or Settings text sits on, composited down to an opaque color.
  private static func grounds(_ theme: LibraryTheme) -> [Ground] {
    let c = theme.colors
    let canvas = srgb(c.canvas).withAlpha(1)
    let palette = theme.backdropPalette
    // The brightest point of any backdrop: its glow at the highest peak alpha a backdrop uses
    // (0.18), scaled by the palette's intensity, laid over the canvas.
    let glowAlpha = min(0.45, 0.18 * Double(palette.intensity))
    let canvasGlow = SRGBColor.composite(srgb(palette.glow).withAlpha(glowAlpha), over: canvas)
    let lightLift = theme.isLight ? SRGBColor.composite(SRGBColor.white.withAlpha(0.42 * Double(palette.intensity)), over: canvasGlow) : canvasGlow
    let sidebar = over(c.sidebar, canvas)
    let surface = over(c.surface, lightLift)
    return [
      Ground(name: "canvas", color: canvas),
      Ground(name: "canvas under backdrop glow", color: lightLift),
      Ground(name: "sidebar", color: sidebar),
      Ground(name: "sidebar hover", color: over(c.hoverFill, sidebar)),
      Ground(name: "surface", color: surface),
      Ground(name: "surface footer", color: over(c.surfaceFooter, surface)),
      Ground(name: "selected row", color: over(c.selectedFill, surface)),
      Ground(name: "hovered row", color: over(c.hoverFill, surface)),
      Ground(name: "control", color: over(c.controlFill, surface)),
      Ground(name: "control hover", color: over(c.controlFillHover, surface)),
      Ground(name: "search field", color: over(c.inputFill, lightLift)),
      Ground(name: "settings card", color: over(c.settingsCard, lightLift)),
      Ground(name: "floating toast", color: over(c.floating, surface)),
    ]
  }

  private static func textPairs(_ theme: LibraryTheme) -> [(String, NSColor, Ground)] {
    let c = theme.colors
    let g = grounds(theme)
    var pairs: [(String, NSColor, Ground)] = []
    for ground in g where ground.name != "sidebar" && ground.name != "sidebar hover" {
      pairs.append(("primary text", c.primaryText, ground))
      pairs.append(("subtle text", c.subtleText, ground))
      pairs.append(("muted text", c.mutedText, ground))
    }
    let sidebar = g.first { $0.name == "sidebar" }!
    let sidebarSelected = Ground(name: "sidebar selection", color: over(c.sidebarSelectedFill, sidebar.color))
    for ground in [sidebar, g.first { $0.name == "sidebar hover" }!, sidebarSelected] {
      pairs.append(("sidebar text", c.sidebarText, ground))
      pairs.append(("primary text", c.primaryText, ground))
      pairs.append(("muted text", c.mutedText, ground))
    }
    let surface = g.first { $0.name == "surface" }!
    let settings = g.first { $0.name == "settings card" }!
    // Accent-colored labels: the Copy button and Settings' "Choose…" on their tinted fills.
    pairs.append(("accent on accent fill", c.accent, Ground(name: "accent fill", color: over(c.accentFill, surface.color))))
    pairs.append(("accent on accent hover", c.accent, Ground(name: "accent fill hover", color: over(c.accentFillHover, surface.color))))
    pairs.append(("accent on settings accent fill", c.accent, Ground(name: "settings accent fill", color: over(c.accentFill, settings.color))))
    // Round 4: the Where / Source URL value is accent-coloured link text in the details.
    pairs.append(("accent link text", c.accent, surface))
    // Round 6: the details header's app + category badge, and the simple buttons' text (Plain Text,
    // Save As, Export .txt, Reveal, Change) on their rest and pressed fills.
    let badge = LibraryCategoryBadgeStyle.colors(c)
    pairs.append(("category badge text", badge.text, Ground(name: "category badge", color: over(badge.fill, surface.color))))
    let button = OrbitButton.simpleColors(theme)
    for (index, fill) in button.fills.enumerated() {
      pairs.append(("simple button text", button.text, Ground(name: index == 0 ? "simple button" : "simple button pressed", color: srgb(fill))))
    }
    pairs.append(("success text", c.success, settings))
    pairs.append(("warning text", c.warning, settings))
    return pairs
  }

  /// Non-text marks (WCAG 1.4.11, 3:1): icons, the selection bar, the focus border.
  private static func markPairs(_ theme: LibraryTheme) -> [(String, NSColor, Ground)] {
    let c = theme.colors
    let g = grounds(theme)
    let sidebar = g.first { $0.name == "sidebar" }!
    let surface = g.first { $0.name == "surface" }!
    let search = g.first { $0.name == "search field" }!
    let sidebarSelected = Ground(name: "sidebar selection", color: over(c.sidebarSelectedFill, sidebar.color))
    let selectedRow = g.first { $0.name == "selected row" }!
    // Round 8: each category symbol on its 10% tile, over the row at rest, hovered and selected.
    let tiles: [(String, NSColor, Ground)] = LibraryCategory.allCases.filter { $0 != .images }.flatMap { category in
      let ink = theme.categoryInk(category)
      return [surface, g.first { $0.name == "hovered row" }!, selectedRow].map { row in
        ("\(category.displayName) tile symbol", ink,
         Ground(name: "its tile, \(row.name)", color: over(ink.withAlphaComponent(LibraryTheme.categoryTileAlpha), row.color)))
      }
    }
    return tiles + [
      ("sidebar icon", c.sidebarIcon, sidebar),
      ("accent icon", c.accent, surface),
      ("accent selection bar", c.accent, sidebarSelected),
      // The selected row's left band (and its border under Increase Contrast), against the row fill
      // inside and the feed surface outside.
      ("selected row band", c.accent, selectedRow),
      ("selected row band", c.accent, surface),
      ("focus border", c.borderFocus, search),
    ]
  }

  private static func ratio(_ fg: NSColor, _ ground: Ground) -> Double {
    SRGBColor.contrastRatio(foreground: srgb(fg), over: ground.color)
  }

  private static func check(_ theme: LibraryTheme) -> (Int, [String]) {
    var misses: [String] = []
    let text = textPairs(theme)
    for (name, fg, ground) in text {
      let r = ratio(fg, ground)
      if r < PanelPalette.minimumContrastRatio {
        misses.append("\(theme.design.displayName): \(name) on \(ground.name) is \(String(format: "%.2f", r)):1, needs 4.5")
      }
    }
    let marks = markPairs(theme)
    for (name, fg, ground) in marks {
      let r = ratio(fg, ground)
      if r < 3.0 {
        misses.append("\(theme.design.displayName): \(name) on \(ground.name) is \(String(format: "%.2f", r)):1, needs 3.0")
      }
    }
    return (text.count + marks.count, misses)
  }

  private static func worstTextRatio(_ theme: LibraryTheme) -> Double {
    textPairs(theme).map { ratio($0.1, $0.2) }.min() ?? 0
  }

  // MARK: Switch

  /// The defaults key reads back what Settings writes, case- and whitespace-insensitively, and
  /// an unknown value falls back to the default design instead of failing.
  private static func verifySelectionRoundTrip() throws {
    guard let defaults = UserDefaults(suiteName: "orbit.probe.librarytheme.\(getpid())") else {
      throw Failure(description: "could not open scratch defaults")
    }
    defer { defaults.removePersistentDomain(forName: "orbit.probe.librarytheme.\(getpid())") }
    final class Counter: @unchecked Sendable { var value = 0 }
    let notified = Counter()
    let token = NotificationCenter.default.addObserver(forName: LibraryDesign.didChangeNotification, object: nil, queue: nil) { _ in
      notified.value += 1
    }
    defer { NotificationCenter.default.removeObserver(token) }
    // Only a real change posts: selecting the design already showing is a no-op.
    var expected = 0
    for design in LibraryDesign.allCases + [LibraryDesign.allCases[0]] {
      if design != LibraryTheme.current.design { expected += 1 }
      LibraryTheme.select(design, defaults: defaults)
      guard LibraryTheme.current.design == design, LibraryDesign.stored(in: defaults) == design else {
        throw Failure(description: "selecting \(design.rawValue) did not stick")
      }
    }
    guard notified.value == expected else {
      throw Failure(description: "expected \(expected) change notifications, got \(notified.value)")
    }
    LibraryTheme.select(LibraryTheme.current.design, defaults: defaults)
    guard notified.value == expected else {
      throw Failure(description: "re-selecting the current design should not post a change")
    }
    defaults.set(" b ", forKey: LibraryDesign.defaultsKey)
    guard LibraryDesign.stored(in: defaults) == .paper else {
      throw Failure(description: "a lowercase, padded value should read as B")
    }
    defaults.set("Z", forKey: LibraryDesign.defaultsKey)
    guard LibraryDesign.stored(in: defaults) == .graphite else {
      throw Failure(description: "an unknown value should fall back to A")
    }
  }
}
