import AppKit
import ClipCore

/// The Orbit Library's switchable design versions. Stored in the `OrbitLibraryDesign` default
/// (`defaults write com.sunnybagal.orbit OrbitLibraryDesign -string A|B|C|D|E|F`) and picked live in
/// Settings → Appearance. Each version is a palette and a backdrop; the layout, type and corner
/// radii are Harbor's in every version (owner, round 8). With "Match system light and dark" on
/// (the default), each design shows its light or dark variant with macOS (`LibraryVariant`).
enum LibraryDesign: String, CaseIterable, Sendable {
  /// The approved Classic study: solid pages beside a translucent sidebar, daylight or night.
  case classic = "G"
  case graphite = "A"
  case paper = "B"
  case slate = "C"
  case harbor = "D"
  /// Glass over the desktop: behind-window blur with a contrast-safe tint (T81).
  case frosted = "E"
  /// Finder's look: its grays over a translucent window, its selection, and clips shown as the
  /// documents macOS would save them as.
  case macOS = "F"

  static let defaultsKey = "OrbitLibraryDesign"
  static let fallback: LibraryDesign = .classic
  static let didChangeNotification = Notification.Name("com.sunnybagal.orbit.libraryDesignDidChange")

  var displayName: String {
    switch self {
    case .classic: "Classic"
    case .graphite: "Graphite"
    case .paper: "Paper"
    case .slate: "Slate"
    case .harbor: "Harbor"
    case .frosted: "Frosted"
    case .macOS: "macOS"
    }
  }

  var summary: String {
    switch self {
    case .classic: "Orbit’s own look"
    case .graphite: "Warm charcoal"
    case .paper: "Soft daylight"
    case .slate: "Cool blue-gray"
    case .harbor: "Deep teal"
    case .frosted: "Glass over desktop"
    case .macOS: "Just like Finder"
    }
  }

  /// The variant a design shows when it does not follow the system: Paper is light, the rest dark.
  var isNaturallyLight: Bool { self == .paper || self == .classic }

  /// Light and dark pairs: Graphite shows Paper under a light system, but Paper is always light.
  /// Following the system there meant that picking Paper on a dark Mac showed Graphite. Slate,
  /// Harbor, Frosted and macOS each have a light and a dark variant of their own.
  func variant(light: Bool) -> LibraryVariant {
    switch self {
    case .classic: light ? .classicLight : .classicDark
    case .graphite: light ? .paper : .graphite
    case .paper: .paper
    case .slate: light ? .slateLight : .slate
    case .harbor: light ? .harborLight : .harbor
    case .frosted: light ? .frostedLight : .frostedDark
    case .macOS: light ? .macOSLight : .macOSDark
    }
  }

  /// Paper has no dark variant, so the toolbar's sun and moon have nothing to switch there.
  var switchesLightAndDark: Bool { variant(light: true) != variant(light: false) }

  static func stored(in defaults: UserDefaults = .standard) -> LibraryDesign {
    guard let raw = defaults.string(forKey: defaultsKey)?.trimmingCharacters(in: .whitespaces).uppercased() else {
      return fallback
    }
    return LibraryDesign(rawValue: raw) ?? fallback
  }

  /// "Match system light and dark" in Settings → Appearance; on unless turned off.
  static let matchSystemKey = "OrbitLibraryMatchSystemAppearance"

  /// The toolbar's sun and moon: an explicit choice, used while "Match system" is off.
  static let prefersLightKey = "OrbitLibraryPrefersLight"

  func showsLight(in defaults: UserDefaults = .standard) -> Bool {
    defaults.object(forKey: Self.prefersLightKey) as? Bool ?? isNaturallyLight
  }

  static func matchesSystem(in defaults: UserDefaults = .standard) -> Bool {
    defaults.object(forKey: matchSystemKey) as? Bool ?? true
  }
}

/// One palette and backdrop. A design shows one or two of these (see `LibraryDesign.variant`).
enum LibraryVariant: String, CaseIterable, Sendable {
  case classicLight, classicDark, graphite, paper, slate, slateLight, harbor, harborLight, frostedDark, frostedLight, macOSDark, macOSLight
}


/// Corner radii, from the outermost surface in. Smaller than the first Library (14–16 / 11 / 9).
struct LibraryRadii: Sendable {
  let panel: CGFloat
  let row: CGFloat
  let control: CGFloat
  let small: CGFloat
}

/// At most five sizes; hierarchy comes from weight, tracking only on caps labels.
struct LibraryTypeScale: Sendable {
  let title: CGFloat
  let body: CGFloat
  let preview: CGFloat
  let code: CGFloat
  let meta: CGFloat
  let caps: CGFloat
  let capsTracking: CGFloat
}

struct LibraryMetrics: Sendable {
  let textRowHeight: CGFloat
  let imageRowHeight: CGFloat
  let sidebarRowHeight: CGFloat
  let thumbSize: CGSize
  /// Right gutter reserved in scroll views so an overlay scroller never covers content.
  let scrollerGutter: CGFloat
}

/// Every color the Library and its embedded Settings use. Translucent values are composited over
/// `canvas` (or the surface named in the comment) when checked for WCAG contrast.
struct LibraryColors: @unchecked Sendable {
  let canvas: NSColor
  let sidebar: NSColor
  /// Feed and preview surfaces.
  let surface: NSColor
  let surfaceFooter: NSColor
  let settingsCard: NSColor
  let inputFill: NSColor
  let controlFill: NSColor
  let controlFillHover: NSColor
  let floating: NSColor
  let border: NSColor
  let borderStrong: NSColor
  let borderFocus: NSColor
  let primaryText: NSColor
  let subtleText: NSColor
  let mutedText: NSColor
  let sidebarText: NSColor
  let sidebarIcon: NSColor
  let sidebarSelectedFill: NSColor
  let selectedFill: NSColor
  let hoverFill: NSColor
  let accent: NSColor
  let accentFill: NSColor
  let accentFillHover: NSColor
  /// Simple and stateful buttons (opaque): at rest, then hovered or pressed.
  let buttonFill: NSColor
  let buttonFillHover: NSColor
  let success: NSColor
  let warning: NSColor
  let shadowOpacity: Float
}

extension LibraryColors {
  /// Increase Contrast lifts secondary text, icons and hairlines toward full ink and makes the
  /// focus border opaque; Reduce Transparency makes the translucent surfaces opaque, so the
  /// animated backdrop no longer shows through the feed, preview and Settings cards.
  func adjusted(increaseContrast: Bool, reduceTransparency: Bool) -> LibraryColors {
    func opaque(_ c: NSColor) -> NSColor { reduceTransparency ? c.withAlphaComponent(1) : c }
    func lift(_ c: NSColor, _ alpha: CGFloat) -> NSColor {
      increaseContrast ? c.withAlphaComponent(max(c.alphaComponent, alpha)) : c
    }
    return LibraryColors(
      canvas: canvas, sidebar: sidebar,
      surface: opaque(surface), surfaceFooter: opaque(surfaceFooter), settingsCard: opaque(settingsCard),
      inputFill: inputFill, controlFill: lift(controlFill, 0.12), controlFillHover: lift(controlFillHover, 0.18),
      floating: floating,
      border: lift(border, 0.28), borderStrong: lift(borderStrong, 0.40), borderFocus: lift(borderFocus, 1),
      primaryText: primaryText, subtleText: lift(subtleText, 0.88), mutedText: lift(mutedText, 0.80),
      sidebarText: lift(sidebarText, 0.88), sidebarIcon: lift(sidebarIcon, 0.80),
      sidebarSelectedFill: lift(sidebarSelectedFill, 0.14), selectedFill: lift(selectedFill, 0.20),
      hoverFill: hoverFill, accent: accent, accentFill: lift(accentFill, 0.24), accentFillHover: lift(accentFillHover, 0.32),
      buttonFill: buttonFill, buttonFillHover: buttonFillHover,
      success: success, warning: warning, shadowOpacity: shadowOpacity
    )
  }
}

extension LibraryColors {
  /// Frosted without glass: every layer composited onto the opaque tint, so nothing shows through.
  func flattenedGlass() -> LibraryColors {
    func on(_ top: NSColor, _ under: NSColor) -> NSColor {
      let t = top.usingColorSpace(.sRGB) ?? top, u = under.usingColorSpace(.sRGB) ?? under
      let a = t.alphaComponent
      return NSColor(srgbRed: t.redComponent * a + u.redComponent * (1 - a),
                     green: t.greenComponent * a + u.greenComponent * (1 - a),
                     blue: t.blueComponent * a + u.blueComponent * (1 - a), alpha: 1)
    }
    let tint = canvas.withAlphaComponent(1)
    let flatSurface = on(surface, tint)
    return LibraryColors(
      canvas: tint, sidebar: on(sidebar, tint),
      surface: flatSurface, surfaceFooter: on(surfaceFooter, flatSurface), settingsCard: on(settingsCard, tint),
      inputFill: on(inputFill, tint), controlFill: controlFill, controlFillHover: controlFillHover,
      floating: floating, border: border, borderStrong: borderStrong, borderFocus: borderFocus,
      primaryText: primaryText, subtleText: subtleText, mutedText: mutedText,
      sidebarText: sidebarText, sidebarIcon: sidebarIcon,
      sidebarSelectedFill: sidebarSelectedFill, selectedFill: selectedFill, hoverFill: hoverFill,
      accent: accent, accentFill: accentFill, accentFillHover: accentFillHover,
      buttonFill: buttonFill, buttonFillHover: buttonFillHover,
      success: success, warning: warning, shadowOpacity: shadowOpacity
    )
  }
}

struct LibraryTheme: @unchecked Sendable {
  /// The design picked in Settings (its tile carries the checkmark).
  let design: LibraryDesign
  /// The palette shown: the design's light or dark variant.
  let variant: LibraryVariant
  let isLight: Bool
  let colors: LibraryColors
  // One layout for every design: Harbor's. Tiles and thumbnails share `thumbSize`, so the feed's
  // leading column lines up.
  let radii = LibraryRadii(panel: 14, row: 10, control: 8, small: 7)
  let type = LibraryTypeScale(title: 23, body: 14, preview: 15, code: 13, meta: 11.5, caps: 11, capsTracking: 0.4)
  let metrics = LibraryMetrics(
    textRowHeight: 66, imageRowHeight: 66, sidebarRowHeight: 35,
    thumbSize: CGSize(width: 40, height: 40), scrollerGutter: 12
  )
  let backdrop: LibraryBackdropStyle
  /// Frosted: the window is clear and the desktop shows through a behind-window blur. `canvas`
  /// is then the tint laid over the blur, and every surface is a lighter translucent layer.
  /// False under Reduce Transparency or Increase Contrast, which show Frosted flattened onto its
  /// opaque tint with Graphite's (dark) or Paper's (light) backdrop.
  let isGlass: Bool

  init(design: LibraryDesign, variant: LibraryVariant, isLight: Bool, colors: LibraryColors,
       backdrop: LibraryBackdropStyle, isGlass: Bool = false) {
    self.design = design
    self.variant = variant
    self.isLight = isLight
    self.colors = colors
    self.backdrop = backdrop
    self.isGlass = isGlass
  }

  /// Rows show each clip as macOS would show its file: a page with the text on it, the type's own
  /// icon, or the picture in its own proportions.
  var showsDocumentIcons: Bool { design == .macOS }

  /// The selected row takes the system's accent color with white text while the window is key,
  /// and `selectedFill` (Finder's gray) while it isn't. Other designs always use `selectedFill`.
  var emphasizesSelection: Bool { design == .macOS }

  // Use the quieter reading surface behind the inspector, away from the scrolling list.
  var previewSurface: NSColor { colors.settingsCard }

  /// The plate behind the stand-alone Settings window's title and toolbar labels over glass:
  /// the Settings card layer, so that text meets the same contrast as the cards.
  var toolbarPlate: NSColor { colors.settingsCard }

  /// What the window and the Library's root view paint: clear over glass, else the canvas.
  var windowFill: NSColor { isGlass ? .clear : colors.canvas }

  /// The Library's backdrop: the animated one, or over glass the blur and its tint.
  @MainActor
  func makeBackdropView() -> any LibraryBackdrop {
    design == .classic ? ClassicBackdropView(theme: self) : isGlass ? FrostedBackdropView(tint: colors.canvas, palette: backdropPalette)
      : backdrop.makeView(palette: backdropPalette)
  }

  /// Applies this design to a Library or Settings window. With `glassUnderContent`, a Frosted
  /// design also puts its blur under the window's content view (the stand-alone Settings window;
  /// the Library brings its own backdrop).
  @MainActor
  func style(_ window: NSWindow, glassUnderContent: Bool = false) {
    window.appearance = appearance
    window.isOpaque = !isGlass
    window.backgroundColor = windowFill
    guard glassUnderContent, let content = window.contentView else { return }
    content.subviews.filter { $0 is FrostedBackdropView }.forEach { $0.removeFromSuperview() }
    if let frame = content.superview {
      frame.subviews.filter { $0 is FrostedToolbarPlateView }.forEach { $0.removeFromSuperview() }
      if isGlass {
        // The title bar and toolbar sit above the content view, on the bare tint. Plate them.
        let top = window.contentLayoutRect.maxY
        let plate = FrostedToolbarPlateView(frame: NSRect(x: 0, y: top, width: frame.bounds.width,
                                                          height: max(0, frame.bounds.height - top)))
        plate.install(tint: colors.canvas, palette: backdropPalette, plate: toolbarPlate)
        plate.autoresizingMask = [.width, .minYMargin]
        frame.addSubview(plate, positioned: .below, relativeTo: content)
      }
    }
    if isGlass {
      let glass = FrostedBackdropView(tint: colors.canvas, palette: backdropPalette)
      glass.frame = content.bounds
      glass.autoresizingMask = [.width, .height]
      content.addSubview(glass, positioned: .below, relativeTo: nil)
    }
  }

  /// Full-strength category hues, with darker counterparts for the daylight design.
  func categoryInk(_ category: LibraryCategory) -> NSColor {
    // Increase Contrast raises the selected fill to 20%; retain legibility on that tile.
    let stronger = colors.selectedFill.alphaComponent >= 0.20
    let hex: UInt32 = switch category {
    case .links: isLight ? (stronger ? 0x005A6A : 0x007184) : 0x5AD2E6
    case .files: isLight ? (stronger ? 0x873600 : 0xA14200) : 0xFFA25C
    case .code: isLight ? 0x6530A5 : (stronger ? 0xD2B8FF : 0xB88CFF)
    case .notes: isLight ? 0x0050B5 : (stronger ? 0x94C3FF : 0x64A8FF)
    case .snippets: isLight ? 0x8F370D : 0xF2C489
    case .images: isLight ? 0x286B2D : 0x8FD18A
    }
    let hue = Self.rgb(hex)
    // Frosted's thin plates let more of the desktop through: move its icons toward the ink.
    guard isGlass, design == .frosted else { return hue }
    return hue.blended(withFraction: 0.35, of: isLight ? .black : .white) ?? hue
  }

  static let categoryTileAlpha: CGFloat = 0.18

  var appearance: NSAppearance? { NSAppearance(named: isLight ? .aqua : .darkAqua) }
  var scrollerKnobStyle: NSScroller.KnobStyle { isLight ? .dark : .light }

  /// The backdrop's colors, from this design's tokens: the canvas as base, the accent as key
  /// light, ink for hairlines, and a quiet counter-tone so the glow never reads as one flat wash.
  /// Round 2 (owner): the orbit a little more visible, about a third stronger in every design.
  var backdropPalette: BackdropPalette {
    func rgb(_ hex: UInt32) -> NSColor {
      NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
    switch variant {
    case .graphite:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: colors.primaryText, glow: rgb(0xF2D7A8), secondary: rgb(0xA77A66), intensity: 0.85)
    case .paper:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: rgb(0x3A332B), glow: rgb(0xE9A27A), secondary: rgb(0x7FA08A), intensity: 1.1, isLight: true)
    case .slate:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: colors.primaryText, glow: rgb(0x94CFFF), secondary: rgb(0x778FE0), intensity: 0.66)
    case .slateLight:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: rgb(0x2A3A55), glow: rgb(0x8DB4EA), secondary: rgb(0x9A92D8), intensity: 0.9, isLight: true)
    case .harbor:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: colors.primaryText, glow: rgb(0x337B80), secondary: rgb(0x56539A), intensity: 0.55)
    case .harborLight:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: rgb(0x1F3A40), glow: rgb(0x7CC6BE), secondary: rgb(0x8E8BC8), intensity: 0.9, isLight: true)
    case .classicLight, .classicDark, .frostedDark, .frostedLight, .macOSDark, .macOSLight:
      // No animated backdrop over glass: the desktop is the backdrop. Glow = canvas, so contrast
      // checks see the tint itself.
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: colors.primaryText, glow: colors.canvas.withAlphaComponent(1), intensity: 0.2, isLight: isLight)
    }
  }

  /// Read on the main thread only (all Library and Settings views are main-actor).
  nonisolated(unsafe) private(set) static var current = LibraryTheme.make(LibraryDesign.stored())

  /// Switches the design for every open Library/Settings window and persists it.
  @MainActor
  static func select(_ design: LibraryDesign, defaults: UserDefaults = .standard, persist: Bool = true) {
    if persist {
      defaults.set(design.rawValue, forKey: LibraryDesign.defaultsKey)
      defaults.removeObject(forKey: LibraryDesign.prefersLightKey)
    }
    apply(resolve(design, defaults: defaults))
  }

  /// Turns "Match system light and dark" on or off and shows the result right away.
  @MainActor
  static func setMatchesSystem(_ on: Bool, defaults: UserDefaults = .standard) {
    defaults.set(on, forKey: LibraryDesign.matchSystemKey)
    apply(resolve(current.design, defaults: defaults))
  }

  /// The toolbar's sun and moon. Leaves "Match system" so the choice sticks.
  @MainActor
  static func toggleAppearance(_ defaults: UserDefaults = .standard) {
    // On Paper it would only turn "Match system" off and change nothing that shows.
    guard current.design.switchesLightAndDark else { return }
    let light = !current.isLight
    defaults.set(false, forKey: LibraryDesign.matchSystemKey)
    defaults.set(light, forKey: LibraryDesign.prefersLightKey)
    apply(resolve(current.design, defaults: defaults))
  }

  /// Re-reads the default (the argument domain wins, so `-OrbitLibraryDesign B` works for a launch).
  @MainActor
  static func reloadFromDefaults(_ defaults: UserDefaults = .standard) {
    apply(resolve(LibraryDesign.stored(in: defaults), defaults: defaults))
  }

  /// The theme for a design under the current system appearance and display options.
  @MainActor
  static func resolve(_ design: LibraryDesign, defaults: UserDefaults = .standard) -> LibraryTheme {
    make(design, light: LibraryDesign.matchesSystem(in: defaults) ? systemIsLight : design.showsLight(in: defaults))
  }

  /// Posts only when what is shown changes: another design, or another variant of it.
  @MainActor
  private static func apply(_ theme: LibraryTheme) {
    guard theme.design != current.design || theme.variant != current.variant || theme.isGlass != current.isGlass else { return }
    current = theme
    NotificationCenter.default.post(name: LibraryDesign.didChangeNotification, object: nil)
  }

  /// macOS light or dark, from the app's effective appearance (the app never sets its own).
  @MainActor
  static var systemIsLight: Bool {
    guard let app = NSApp else { return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") != "Dark" }
    return app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
  }

  /// `systemIsLight` from any thread: off the main thread, from the global default.
  nonisolated static var systemIsLightNow: Bool {
    guard Thread.isMainThread else { return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") != "Dark" }
    return MainActor.assumeIsolated { systemIsLight }
  }

  @MainActor private static var systemAppearanceObservation: NSKeyValueObservation?

  /// Follows macOS light and dark while the app runs. Idempotent; called when a Library or
  /// Settings window opens. A change re-resolves the current design (no-op when matching is off).
  @MainActor
  static func followSystemAppearance(_ defaults: UserDefaults = .standard) {
    if systemAppearanceObservation == nil, let app = NSApp {
      systemAppearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { _, _ in
        DispatchQueue.main.async {
          MainActor.assumeIsolated { LibraryTheme.apply(LibraryTheme.resolve(LibraryTheme.current.design)) }
        }
      }
    }
    apply(resolve(current.design, defaults: defaults))
  }

  /// The theme for a design: its light or dark variant, or with `light` nil the one it shows
  /// now (the system's when matching is on, else its natural one). Tiles pass
  /// `design.isNaturallyLight` to draw each design as itself.
  static func make(_ design: LibraryDesign, light: Bool? = nil) -> LibraryTheme {
    let shown = LibraryDesign.matchesSystem() ? systemIsLightNow : design.showsLight()
    let variant = design.variant(light: light ?? shown)
    let base: LibraryTheme = switch variant {
    case .classicLight: classic(light: true)
    case .classicDark: classic(light: false)
    case .graphite: graphite
    case .paper: paper
    case .slate: slate
    case .slateLight: slateLight
    case .harbor: harbor
    case .harborLight: harborLight
    case .frostedDark: frostedDark
    case .frostedLight: frostedLight
    case .macOSDark: macOSDark
    case .macOSLight: macOSLight
    }
    let workspace = NSWorkspace.shared
    return base.retagged(design)
      .adjusted(increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
                reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency)
  }

  private func retagged(_ design: LibraryDesign) -> LibraryTheme {
    LibraryTheme(design: design, variant: variant, isLight: isLight, colors: colors,
                 backdrop: backdrop, isGlass: isGlass)
  }

  /// System Settings → Accessibility → Display. The palette is custom, so AppKit's own
  /// Increase Contrast / Reduce Transparency handling never reaches it. Frosted turns opaque
  /// under either option: glass can promise neither.
  func adjusted(increaseContrast: Bool, reduceTransparency: Bool) -> LibraryTheme {
    guard increaseContrast || reduceTransparency else { return self }
    if design == .classic {
      // Only the sidebar is glass. Both options make it the same solid page as the rest.
      return LibraryTheme(design: design, variant: variant, isLight: isLight,
                          colors: colors.adjusted(increaseContrast: increaseContrast, reduceTransparency: true),
                          backdrop: backdrop)
    }
    // Glass falls back to its own layers flattened onto its opaque tint (warm charcoal or paper,
    // within a few levels of Graphite's and Paper's canvas) with their backdrop: opaque, and its
    // text never weaker than over glass.
    let fallback = isLight ? Self.paper : Self.graphite
    return LibraryTheme(
      design: design, variant: isGlass ? fallback.variant : variant, isLight: isLight,
      colors: (isGlass ? colors.flattenedGlass() : colors)
        .adjusted(increaseContrast: increaseContrast, reduceTransparency: reduceTransparency),
      backdrop: isGlass ? fallback.backdrop : backdrop
    )
  }

  @MainActor private static var displayOptionsObserver: NSObjectProtocol?
  @MainActor private static var displayOptionsFollowers: Set<ObjectIdentifier> = []

  /// The Library and Settings windows follow the display accessibility options while open. They
  /// share one observer, so a change rebuilds each open window once however many are open.
  @MainActor
  static func followDisplayOptions(_ on: Bool, for window: AnyObject) {
    if on { displayOptionsFollowers.insert(ObjectIdentifier(window)) }
    else { displayOptionsFollowers.remove(ObjectIdentifier(window)) }
    let center = NSWorkspace.shared.notificationCenter
    if displayOptionsFollowers.isEmpty {
      if let displayOptionsObserver { center.removeObserver(displayOptionsObserver) }
      displayOptionsObserver = nil
    } else if displayOptionsObserver == nil {
      displayOptionsObserver = center.addObserver(
        forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated { refreshForDisplayOptions() }
      }
    }
  }

  /// Rebuilds open Library/Settings windows when the display accessibility options change.
  @MainActor
  static func refreshForDisplayOptions() {
    current = resolve(current.design)
    NotificationCenter.default.post(name: LibraryDesign.didChangeNotification, object: nil)
  }

  // MARK: - G · Classic

  /// Settings and the shared pieces read these; the pages read `StudyPalette` directly.
  private static func classic(light: Bool) -> LibraryTheme {
    let p = light ? StudyPalette.light : StudyPalette.historyNight
    // Settings puts this text on more grounds than the study shows: a little stronger, so all pass 4.5:1.
    return LibraryTheme(
      design: .classic, variant: light ? .classicLight : .classicDark, isLight: light,
      colors: LibraryColors(
        canvas: p.page, sidebar: .clear, surface: p.page, surfaceFooter: p.panel, settingsCard: p.panel,
        inputFill: p.paper, controlFill: p.ink.withAlphaComponent(light ? 0.05 : 0.08),
        controlFillHover: p.ink.withAlphaComponent(light ? 0.09 : 0.14), floating: p.paper,
        border: p.sep, borderStrong: p.ink.withAlphaComponent(light ? 0.16 : 0.18), borderFocus: p.accent,
        primaryText: p.ink, subtleText: p.dim, mutedText: light ? p.dim : p.muted.mixed(0.08, with: p.ink), sidebarText: p.ink, sidebarIcon: p.dim,
        sidebarSelectedFill: p.sideOn, selectedFill: p.selected, hoverFill: p.hover,
        accent: p.accent, accentFill: p.accent.withAlphaComponent(light ? 0.08 : 0.12), accentFillHover: p.accent.withAlphaComponent(light ? 0.11 : 0.2),
        buttonFill: p.paper, buttonFillHover: p.paper.mixed(0.08, with: p.ink),
        success: light ? .study(0x077A53) : p.green, warning: p.amber, shadowOpacity: light ? 0.14 : 0.32
      ),
      backdrop: light ? .lightField : .orbit, isGlass: true
    )
  }

  // MARK: - A · Graphite

  private static let graphite: LibraryTheme = {
    let ink = rgb(0xF7F1E9)
    let accent = rgb(0xF2C489)
    return LibraryTheme(
      design: .graphite,
      variant: .graphite,
      isLight: false,
      colors: LibraryColors(
        canvas: rgb(0x211E1D),
        sidebar: rgb(0x191716),
        surface: rgb(0x2B2725, 0.94),
        surfaceFooter: rgb(0x242120, 0.96),
        settingsCard: rgb(0x2B2725, 0.96),
        inputFill: rgb(0x36302C),
        controlFill: ink.withAlphaComponent(0.07),
        controlFillHover: ink.withAlphaComponent(0.12),
        floating: rgb(0x39312B),
        border: ink.withAlphaComponent(0.075),
        borderStrong: ink.withAlphaComponent(0.13),
        borderFocus: accent.withAlphaComponent(0.60),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.74),
        mutedText: ink.withAlphaComponent(0.68),
        sidebarText: ink.withAlphaComponent(0.74),
        sidebarIcon: ink.withAlphaComponent(0.58),
        sidebarSelectedFill: ink.withAlphaComponent(0.10),
        selectedFill: ink.withAlphaComponent(0.12),
        hoverFill: ink.withAlphaComponent(0.045),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.16),
        accentFillHover: accent.withAlphaComponent(0.24),
        buttonFill: rgb(0x3F3833),
        buttonFillHover: rgb(0x50473F),
        success: rgb(0x5FD38D),
        warning: rgb(0xF2B84B),
        shadowOpacity: 0.32
      ),
      backdrop: .orbit
    )
  }()

  // MARK: - B · Paper

  private static let paper: LibraryTheme = {
    let ink = rgb(0x1F1E1B)
    let accent = rgb(0x9C4622)
    return LibraryTheme(
      design: .paper,
      variant: .paper,
      isLight: true,
      colors: LibraryColors(
        canvas: rgb(0xF2F0EB),
        sidebar: rgb(0xEAE7E0),
        surface: rgb(0xFCFBF8, 0.96),
        surfaceFooter: rgb(0xF7F5F1, 0.98),
        settingsCard: rgb(0xFCFBF8),
        inputFill: rgb(0xFFFFFF),
        controlFill: ink.withAlphaComponent(0.05),
        controlFillHover: ink.withAlphaComponent(0.09),
        floating: rgb(0xFFFFFF),
        border: ink.withAlphaComponent(0.085),
        borderStrong: ink.withAlphaComponent(0.14),
        borderFocus: accent.withAlphaComponent(0.85),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.74),
        mutedText: ink.withAlphaComponent(0.66),
        sidebarText: ink.withAlphaComponent(0.78),
        sidebarIcon: ink.withAlphaComponent(0.62),
        sidebarSelectedFill: ink.withAlphaComponent(0.08),
        selectedFill: ink.withAlphaComponent(0.08),
        hoverFill: ink.withAlphaComponent(0.04),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.10),
        accentFillHover: accent.withAlphaComponent(0.13),
        buttonFill: rgb(0xEFECE5),
        buttonFillHover: rgb(0xE2DDD3),
        success: rgb(0x1E7F49),
        warning: rgb(0x9A5B00),
        shadowOpacity: 0.12
      ),
      backdrop: .lightField
    )
  }()

  // MARK: - C · Slate

  private static let slate: LibraryTheme = {
    let ink = rgb(0xEFF5FF)
    let accent = rgb(0x9FCBFF)
    return LibraryTheme(
      design: .slate,
      variant: .slate,
      isLight: false,
      colors: LibraryColors(
        canvas: rgb(0x151E30),
        sidebar: rgb(0x10192A),
        surface: rgb(0x1E2A40, 0.95),
        surfaceFooter: rgb(0x182336, 0.97),
        settingsCard: rgb(0x1E2A40, 0.96),
        inputFill: rgb(0x263550),
        controlFill: ink.withAlphaComponent(0.07),
        controlFillHover: ink.withAlphaComponent(0.12),
        floating: rgb(0x2B3D59),
        border: ink.withAlphaComponent(0.075),
        borderStrong: ink.withAlphaComponent(0.13),
        borderFocus: accent.withAlphaComponent(0.60),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.74),
        mutedText: ink.withAlphaComponent(0.68),
        sidebarText: ink.withAlphaComponent(0.74),
        sidebarIcon: ink.withAlphaComponent(0.58),
        sidebarSelectedFill: ink.withAlphaComponent(0.10),
        selectedFill: ink.withAlphaComponent(0.12),
        hoverFill: ink.withAlphaComponent(0.045),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.15),
        accentFillHover: accent.withAlphaComponent(0.23),
        buttonFill: rgb(0x2D3E5B),
        buttonFillHover: rgb(0x3A4F71),
        success: rgb(0x6FD39A),
        warning: rgb(0xF0B65A),
        shadowOpacity: 0.30
      ),
      backdrop: .dotMatrix
    )
  }()

  // MARK: - D · Harbor

  private static let harbor: LibraryTheme = {
    let ink = rgb(0xEFF7F8)
    let accent = rgb(0x80E0CF)
    return LibraryTheme(
      design: .harbor,
      variant: .harbor,
      isLight: false,
      colors: LibraryColors(
        canvas: rgb(0x0D171F),
        sidebar: rgb(0x0E2229),
        surface: rgb(0x15232E),
        surfaceFooter: rgb(0x151D2C),
        settingsCard: rgb(0x1D2739),
        inputFill: rgb(0x1A2E39),
        controlFill: ink.withAlphaComponent(0.075),
        controlFillHover: ink.withAlphaComponent(0.14),
        floating: rgb(0x263B47),
        border: ink.withAlphaComponent(0.07),
        borderStrong: ink.withAlphaComponent(0.16),
        borderFocus: accent.withAlphaComponent(0.72),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.79),
        mutedText: ink.withAlphaComponent(0.68),
        sidebarText: ink.withAlphaComponent(0.79),
        sidebarIcon: ink.withAlphaComponent(0.66),
        sidebarSelectedFill: ink.withAlphaComponent(0.10),
        selectedFill: ink.withAlphaComponent(0.12),
        hoverFill: ink.withAlphaComponent(0.055),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.16),
        accentFillHover: accent.withAlphaComponent(0.24),
        buttonFill: rgb(0x2B3C50),
        buttonFillHover: rgb(0x354E63),
        success: accent,
        warning: rgb(0xFFCB89),
        shadowOpacity: 0.25
      ),
      backdrop: .lightField
    )
  }()

  // MARK: - Light pairs (T81): Slate and Harbor in daylight

  private static let slateLight: LibraryTheme = {
    let ink = rgb(0x17202E)
    let accent = rgb(0x2F5E9E)
    return LibraryTheme(
      design: .slate,
      variant: .slateLight,
      isLight: true,
      colors: LibraryColors(
        canvas: rgb(0xEEF2F7),
        sidebar: rgb(0xE4E9F1),
        surface: rgb(0xFAFBFD, 0.96),
        surfaceFooter: rgb(0xF4F6FA, 0.98),
        settingsCard: rgb(0xFAFBFD),
        inputFill: rgb(0xFFFFFF),
        controlFill: ink.withAlphaComponent(0.05),
        controlFillHover: ink.withAlphaComponent(0.09),
        floating: rgb(0xFFFFFF),
        border: ink.withAlphaComponent(0.085),
        borderStrong: ink.withAlphaComponent(0.14),
        borderFocus: accent.withAlphaComponent(0.85),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.74),
        mutedText: ink.withAlphaComponent(0.66),
        sidebarText: ink.withAlphaComponent(0.78),
        sidebarIcon: ink.withAlphaComponent(0.62),
        sidebarSelectedFill: ink.withAlphaComponent(0.08),
        selectedFill: ink.withAlphaComponent(0.08),
        hoverFill: ink.withAlphaComponent(0.04),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.10),
        accentFillHover: accent.withAlphaComponent(0.13),
        buttonFill: rgb(0xE6EBF2),
        buttonFillHover: rgb(0xD8DFEA),
        success: rgb(0x1D7A4A),
        warning: rgb(0x94580A),
        shadowOpacity: 0.12
      ),
      backdrop: .dotMatrix
    )
  }()

  private static let harborLight: LibraryTheme = {
    let ink = rgb(0x0F2328)
    let accent = rgb(0x0B6B60)
    return LibraryTheme(
      design: .harbor,
      variant: .harborLight,
      isLight: true,
      colors: LibraryColors(
        canvas: rgb(0xEAF2F2),
        sidebar: rgb(0xDEEBEB),
        surface: rgb(0xF8FBFB),
        surfaceFooter: rgb(0xF1F6F6),
        settingsCard: rgb(0xF6F9FA),
        inputFill: rgb(0xFFFFFF),
        controlFill: ink.withAlphaComponent(0.05),
        controlFillHover: ink.withAlphaComponent(0.09),
        floating: rgb(0xFFFFFF),
        border: ink.withAlphaComponent(0.085),
        borderStrong: ink.withAlphaComponent(0.15),
        borderFocus: accent.withAlphaComponent(0.80),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.76),
        mutedText: ink.withAlphaComponent(0.68),
        sidebarText: ink.withAlphaComponent(0.78),
        sidebarIcon: ink.withAlphaComponent(0.62),
        sidebarSelectedFill: ink.withAlphaComponent(0.08),
        selectedFill: ink.withAlphaComponent(0.08),
        hoverFill: ink.withAlphaComponent(0.04),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.10),
        accentFillHover: accent.withAlphaComponent(0.14),
        buttonFill: rgb(0xE1EBEC),
        buttonFillHover: rgb(0xD2E1E2),
        success: accent,
        warning: rgb(0x8F5600),
        shadowOpacity: 0.12
      ),
      backdrop: .lightField
    )
  }()

  // MARK: - E · Frosted (T81)
  //
  // The glass stays light: `canvas`, the tint over the behind-window blur, is all the window
  // background, the gaps between cards and the edges get, so the desktop clearly shows. Every
  // surface that carries text (sidebar, feed and preview cards, the Library header, search field,
  // Settings cards) is its own denser "plate" of the tint's colour (the paper white in the light
  // variant) laid over the blur. Each plate is the lowest alpha that keeps its text at 4.5:1 and
  // its marks at 3:1 in FrostedThemeAppProbe with the material ignored and the desktop behind at
  // its worst (white, black, orange, navy and others). Near-white text on black plates
  // (near-black on white in the light variant) is what lets the plates be this thin.

  static let frostedDarkTintAlpha: CGFloat = 0.30
  static let frostedLightTintAlpha: CGFloat = 0.30

  private static let frostedDark: LibraryTheme = {
    let ink = rgb(0xFFFAF4)
    let accent = rgb(0xF8DBB4)
    let layer = rgb(0xFFFFFF)
    let plate = rgb(0x000000)
    return LibraryTheme(
      design: .frosted,
      variant: .frostedDark,
      isLight: false,
      colors: LibraryColors(
        canvas: rgb(0x000000, frostedDarkTintAlpha),
        sidebar: plate.withAlphaComponent(0.58),
        surface: plate.withAlphaComponent(0.62),
        surfaceFooter: plate.withAlphaComponent(0.20),
        settingsCard: plate.withAlphaComponent(0.62),
        inputFill: plate.withAlphaComponent(0.52),
        controlFill: ink.withAlphaComponent(0.07),
        controlFillHover: ink.withAlphaComponent(0.10),
        floating: rgb(0x39312B),
        border: layer.withAlphaComponent(0.09),
        borderStrong: layer.withAlphaComponent(0.14),
        borderFocus: accent.withAlphaComponent(0.70),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.94),
        mutedText: ink.withAlphaComponent(0.93),
        sidebarText: ink.withAlphaComponent(0.94),
        sidebarIcon: ink.withAlphaComponent(0.72),
        sidebarSelectedFill: ink.withAlphaComponent(0.09),
        selectedFill: ink.withAlphaComponent(0.11),
        hoverFill: layer.withAlphaComponent(0.05),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.08),
        accentFillHover: accent.withAlphaComponent(0.11),
        buttonFill: rgb(0x3F3833),
        buttonFillHover: rgb(0x50473F),
        success: rgb(0x86E5AC),
        warning: rgb(0xF8CE78),
        shadowOpacity: 0.30
      ),
      backdrop: .orbit,
      isGlass: true
    )
  }()

  private static let frostedLight: LibraryTheme = {
    let ink = rgb(0x0E0D0C)
    let accent = rgb(0x6B2A10)
    let layer = rgb(0xFFFFFF)
    return LibraryTheme(
      design: .frosted,
      variant: .frostedLight,
      isLight: true,
      colors: LibraryColors(
        canvas: rgb(0xF8F6F3, frostedLightTintAlpha),
        sidebar: layer.withAlphaComponent(0.43),
        surface: layer.withAlphaComponent(0.61),
        surfaceFooter: layer.withAlphaComponent(0.25),
        settingsCard: layer.withAlphaComponent(0.66),
        inputFill: layer.withAlphaComponent(0.43),
        controlFill: ink.withAlphaComponent(0.05),
        controlFillHover: ink.withAlphaComponent(0.09),
        floating: rgb(0xFFFFFF),
        border: ink.withAlphaComponent(0.10),
        borderStrong: ink.withAlphaComponent(0.16),
        borderFocus: accent.withAlphaComponent(0.85),
        primaryText: ink,
        subtleText: ink.withAlphaComponent(0.86),
        mutedText: ink.withAlphaComponent(0.82),
        sidebarText: ink.withAlphaComponent(0.86),
        sidebarIcon: ink.withAlphaComponent(0.70),
        sidebarSelectedFill: ink.withAlphaComponent(0.08),
        selectedFill: ink.withAlphaComponent(0.08),
        hoverFill: ink.withAlphaComponent(0.04),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.08),
        accentFillHover: accent.withAlphaComponent(0.11),
        buttonFill: rgb(0xEFECE5),
        buttonFillHover: rgb(0xE2DDD3),
        success: rgb(0x0E5A2F),
        warning: rgb(0x6B3D00),
        shadowOpacity: 0.12
      ),
      backdrop: .lightField,
      isGlass: true
    )
  }()

  // MARK: - F · macOS
  //
  // Finder's neutral grays. The window is glass like Frosted, so the sidebar and the gaps pick up
  // the desktop, but the lists sit on nearly solid content, as Finder's do.

  private static let macOSDark: LibraryTheme = {
    let ink = rgb(0xFFFFFF)
    let accent = rgb(0x6CB4FF)
    let content = rgb(0x1E1E1E)
    return LibraryTheme(
      design: .macOS,
      variant: .macOSDark,
      isLight: false,
      colors: LibraryColors(
        canvas: rgb(0x1E1E1E, 0.50),
        sidebar: rgb(0x1C1C1C, 0.74),
        surface: content.withAlphaComponent(0.90),
        surfaceFooter: ink.withAlphaComponent(0.03),
        settingsCard: content.withAlphaComponent(0.90),
        inputFill: rgb(0x2A2A2A, 0.86),
        controlFill: ink.withAlphaComponent(0.07),
        controlFillHover: ink.withAlphaComponent(0.11),
        floating: rgb(0x323232),
        border: ink.withAlphaComponent(0.09),
        borderStrong: ink.withAlphaComponent(0.15),
        borderFocus: accent.withAlphaComponent(0.75),
        primaryText: ink.withAlphaComponent(0.92),
        subtleText: ink.withAlphaComponent(0.78),
        mutedText: ink.withAlphaComponent(0.76),
        sidebarText: ink.withAlphaComponent(0.90),
        sidebarIcon: accent,
        sidebarSelectedFill: ink.withAlphaComponent(0.12),
        selectedFill: ink.withAlphaComponent(0.14),
        hoverFill: ink.withAlphaComponent(0.05),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.14),
        accentFillHover: accent.withAlphaComponent(0.17),
        buttonFill: rgb(0x3A3A3C),
        buttonFillHover: rgb(0x48484A),
        success: rgb(0x5FD38D),
        warning: rgb(0xF2B84B),
        shadowOpacity: 0.30
      ),
      backdrop: .orbit,
      isGlass: true
    )
  }()

  private static let macOSLight: LibraryTheme = {
    let ink = rgb(0x000000)
    let accent = rgb(0x0058C7)
    let content = rgb(0xFFFFFF)
    return LibraryTheme(
      design: .macOS,
      variant: .macOSLight,
      isLight: true,
      colors: LibraryColors(
        canvas: rgb(0xF2F2F2, 0.50),
        sidebar: rgb(0xF4F4F4, 0.66),
        surface: content.withAlphaComponent(0.90),
        surfaceFooter: ink.withAlphaComponent(0.02),
        settingsCard: content.withAlphaComponent(0.90),
        inputFill: content.withAlphaComponent(0.86),
        controlFill: ink.withAlphaComponent(0.05),
        controlFillHover: ink.withAlphaComponent(0.09),
        floating: rgb(0xFFFFFF),
        border: ink.withAlphaComponent(0.10),
        borderStrong: ink.withAlphaComponent(0.16),
        borderFocus: accent.withAlphaComponent(0.85),
        primaryText: ink.withAlphaComponent(0.88),
        subtleText: ink.withAlphaComponent(0.72),
        mutedText: ink.withAlphaComponent(0.68),
        sidebarText: ink.withAlphaComponent(0.84),
        sidebarIcon: accent,
        sidebarSelectedFill: ink.withAlphaComponent(0.09),
        selectedFill: ink.withAlphaComponent(0.10),
        hoverFill: ink.withAlphaComponent(0.04),
        accent: accent,
        accentFill: accent.withAlphaComponent(0.09),
        accentFillHover: accent.withAlphaComponent(0.13),
        buttonFill: rgb(0xECECEC),
        buttonFillHover: rgb(0xDEDEDE),
        success: rgb(0x146B3A),
        warning: rgb(0x7A4600),
        shadowOpacity: 0.12
      ),
      backdrop: .lightField,
      isGlass: true
    )
  }()

  private static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
      srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
      green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255,
      alpha: alpha
    )
  }
}

/// Frosted's backdrop: a behind-window blur of the desktop with the design's tint on top. Nothing
/// animates, so `setActive` has nothing to pause; the WindowServer does the blur.
@MainActor
final class FrostedBackdropView: NSView, LibraryBackdrop {
  var palette: BackdropPalette
  private let blur = NSVisualEffectView()
  private let tint: TintView

  /// The tint sets its layer in `updateLayer`, like the Library's other surfaces, so it is also
  /// drawn by `cacheDisplay` renders.
  private final class TintView: NSView {
    let color: NSColor
    init(_ color: NSColor) {
      self.color = color
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = color.cgColor }
  }

  init(tint color: NSColor, palette: BackdropPalette) {
    self.palette = palette
    self.tint = TintView(color)
    super.init(frame: .zero)
    blur.material = .hudWindow
    blur.blendingMode = .behindWindow
    blur.state = .active
    blur.autoresizingMask = [.width, .height]
    tint.autoresizingMask = [.width, .height]
    addSubview(blur)
    addSubview(tint)
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    blur.frame = bounds
    tint.frame = bounds
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  func setActive(_ active: Bool) {}
}

/// The plate behind the Settings window's title bar and toolbar over Frosted glass.
/// Same glass as the content below (blur, then tint), with the plate layer on top.
final class FrostedToolbarPlateView: NSView {
  @MainActor
  func install(tint: NSColor, palette: BackdropPalette, plate: NSColor) {
    let glass = FrostedBackdropView(tint: tint, palette: palette)
    glass.frame = bounds
    glass.autoresizingMask = [.width, .height]
    addSubview(glass)
    let layer = NSView(frame: bounds)
    layer.wantsLayer = true
    layer.layer?.backgroundColor = plate.cgColor
    layer.autoresizingMask = [.width, .height]
    addSubview(layer)
  }
}

/// Classic's glass: the desktop, blurred, under the study's own diagonal wash. Night uses a
/// neutral wash for Clipboard and a blue-violet one for every other section.
final class ClassicBackdropView: NSView, LibraryBackdrop {
  var palette: BackdropPalette
  var isHistory = true { didSet { if isHistory != oldValue { refresh() } } }
  private let blur = NSVisualEffectView()
  private let wash = CAGradientLayer()
  private let veil = NSView()
  private let theme: LibraryTheme

  init(theme: LibraryTheme) {
    self.theme = theme
    palette = theme.backdropPalette
    super.init(frame: .zero)
    blur.material = .hudWindow
    blur.blendingMode = .behindWindow
    blur.state = .active
    blur.isHidden = !theme.isGlass
    veil.wantsLayer = true
    veil.layer?.addSublayer(wash)
    addSubview(blur)
    addSubview(veil)
  }
  required init?(coder: NSCoder) { nil }
  override func layout() {
    super.layout()
    blur.frame = bounds
    veil.frame = bounds
    refresh()
  }

  private func refresh() {
    var colors: [NSColor], stops: [NSNumber] = [0, 1]
    if theme.isLight { colors = [.study(0xEEF5FF, 0xDC), .study(0xFAF1FF, 0xCB), .study(0xFFF9ED, 0xE6)]; stops = [0, 0.55, 1] }
    else if isHistory { colors = [.study(0x191A1D, 0xF2), .study(0x292830, 0xED)] }
    else { colors = [.study(0x111529, 0xED), .study(0x272237, 0xD9)] }
    if !theme.isGlass { colors = colors.map { $0.withAlphaComponent(1) } }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    wash.frame = veil.bounds
    wash.colors = colors.map(\.cgColor)
    wash.locations = stops
    // CSS gradient line for the angle, in the layer's unit space (layer y runs upward here).
    let degrees: CGFloat = theme.isLight ? 155 : isHistory ? 157 : 125
    let a = degrees * .pi / 180, w = max(1, bounds.width), h = max(1, bounds.height)
    let half = (abs(w * sin(a)) + abs(h * cos(a))) / 2
    let dx = sin(a) * half / w, dy = cos(a) * half / h
    wash.startPoint = CGPoint(x: 0.5 - dx, y: 0.5 - dy)
    wash.endPoint = CGPoint(x: 0.5 + dx, y: 0.5 + dy)
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  func setActive(_ active: Bool) {}
}
