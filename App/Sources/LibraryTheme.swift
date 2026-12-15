import AppKit
import ClipCore

/// The Orbit Library's switchable design versions. Stored in the `OrbitLibraryDesign` default
/// (`defaults write com.sunnybagal.orbit OrbitLibraryDesign -string A|B|C|D`) and picked live in
/// Settings → Appearance. Each version is a palette and a backdrop; the layout, type and corner
/// radii are Harbor's in every version (owner, round 8).
enum LibraryDesign: String, CaseIterable, Sendable {
  case graphite = "A"
  case paper = "B"
  case slate = "C"
  case harbor = "D"

  static let defaultsKey = "OrbitLibraryDesign"
  static let fallback: LibraryDesign = .graphite
  static let didChangeNotification = Notification.Name("com.sunnybagal.orbit.libraryDesignDidChange")

  var displayName: String {
    switch self {
    case .graphite: "Graphite"
    case .paper: "Paper"
    case .slate: "Slate"
    case .harbor: "Harbor"
    }
  }

  var summary: String {
    switch self {
    case .graphite: "Warm charcoal"
    case .paper: "Soft daylight"
    case .slate: "Cool blue-gray"
    case .harbor: "Deep teal"
    }
  }

  static func stored(in defaults: UserDefaults = .standard) -> LibraryDesign {
    guard let raw = defaults.string(forKey: defaultsKey)?.trimmingCharacters(in: .whitespaces).uppercased() else {
      return fallback
    }
    return LibraryDesign(rawValue: raw) ?? fallback
  }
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

struct LibraryTheme: @unchecked Sendable {
  let design: LibraryDesign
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
  /// The selected feed row and sidebar row carry an accent band down their whole left side,
  /// clipped by the row's own rounded shape (round 5: every design uses it).
  let showsSelectionBar: Bool

  // Use the quieter reading surface behind the inspector, away from the scrolling list.
  var previewSurface: NSColor { colors.settingsCard }

  /// Full-strength category hues, with darker counterparts for the daylight design.
  func categoryInk(_ category: LibraryCategory) -> NSColor {
    // Increase Contrast raises the selected fill to 20%; retain legibility on that tile.
    let stronger = !isLight && colors.selectedFill.alphaComponent >= 0.20
    let hex: UInt32 = switch category {
    case .links: isLight ? 0x007184 : 0x5AD2E6
    case .files: isLight ? 0xA14200 : 0xFFA25C
    case .code: isLight ? 0x6530A5 : (stronger ? 0xC6A4FF : 0xB88CFF)
    case .notes: isLight ? 0x0050B5 : (stronger ? 0x80B8FF : 0x64A8FF)
    case .snippets: isLight ? 0x8F370D : 0xF2C489
    case .images: isLight ? 0x286B2D : 0x8FD18A
    }
    return Self.rgb(hex)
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
    switch design {
    case .graphite:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: colors.primaryText, glow: rgb(0xF2D7A8), secondary: rgb(0xA77A66), intensity: 0.85)
    case .paper:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: rgb(0x3A332B), glow: rgb(0xE9A27A), secondary: rgb(0x7FA08A), intensity: 1.1, isLight: true)
    case .slate:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: colors.primaryText, glow: rgb(0x94CFFF), secondary: rgb(0x778FE0), intensity: 0.66)
    case .harbor:
      return BackdropPalette(base: colors.canvas, accent: colors.accent, line: colors.primaryText, glow: rgb(0x337B80), secondary: rgb(0x56539A), intensity: 0.55)
    }
  }

  /// Read on the main thread only (all Library and Settings views are main-actor).
  nonisolated(unsafe) private(set) static var current = LibraryTheme.make(LibraryDesign.stored())

  /// Switches the design for every open Library/Settings window and persists it.
  @MainActor
  static func select(_ design: LibraryDesign, defaults: UserDefaults = .standard, persist: Bool = true) {
    if persist { defaults.set(design.rawValue, forKey: LibraryDesign.defaultsKey) }
    guard design != current.design else { return }
    current = make(design)
    NotificationCenter.default.post(name: LibraryDesign.didChangeNotification, object: nil)
  }

  /// Re-reads the default (the argument domain wins, so `-OrbitLibraryDesign B` works for a launch).
  @MainActor
  static func reloadFromDefaults(_ defaults: UserDefaults = .standard) {
    let design = LibraryDesign.stored(in: defaults)
    guard design != current.design else { return }
    current = make(design)
    NotificationCenter.default.post(name: LibraryDesign.didChangeNotification, object: nil)
  }

  static func make(_ design: LibraryDesign) -> LibraryTheme {
    let base: LibraryTheme = switch design {
    case .graphite: graphite
    case .paper: paper
    case .slate: slate
    case .harbor: harbor
    }
    let workspace = NSWorkspace.shared
    return base.adjusted(increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
                         reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency)
  }

  /// System Settings → Accessibility → Display. The palette is custom, so AppKit's own
  /// Increase Contrast / Reduce Transparency handling never reaches it.
  func adjusted(increaseContrast: Bool, reduceTransparency: Bool) -> LibraryTheme {
    guard increaseContrast || reduceTransparency else { return self }
    return LibraryTheme(
      design: design, isLight: isLight,
      colors: colors.adjusted(increaseContrast: increaseContrast, reduceTransparency: reduceTransparency),
      backdrop: backdrop, showsSelectionBar: showsSelectionBar
    )
  }

  /// Rebuilds open Library/Settings windows when the display accessibility options change.
  @MainActor
  static func refreshForDisplayOptions() {
    current = make(current.design)
    NotificationCenter.default.post(name: LibraryDesign.didChangeNotification, object: nil)
  }

  // MARK: - A · Graphite

  private static let graphite: LibraryTheme = {
    let ink = rgb(0xF7F1E9)
    let accent = rgb(0xF2C489)
    return LibraryTheme(
      design: .graphite,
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
        sidebarSelectedFill: ink.withAlphaComponent(0.075),
        selectedFill: accent.withAlphaComponent(0.12),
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
      backdrop: .orbit,
      showsSelectionBar: true
    )
  }()

  // MARK: - B · Paper

  private static let paper: LibraryTheme = {
    let ink = rgb(0x1F1E1B)
    let accent = rgb(0x9C4622)
    return LibraryTheme(
      design: .paper,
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
        sidebarSelectedFill: ink.withAlphaComponent(0.065),
        selectedFill: accent.withAlphaComponent(0.09),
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
      backdrop: .lightField,
      showsSelectionBar: true
    )
  }()

  // MARK: - C · Slate

  private static let slate: LibraryTheme = {
    let ink = rgb(0xEFF5FF)
    let accent = rgb(0x9FCBFF)
    return LibraryTheme(
      design: .slate,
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
        sidebarSelectedFill: ink.withAlphaComponent(0.075),
        selectedFill: accent.withAlphaComponent(0.11),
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
      backdrop: .dotMatrix,
      showsSelectionBar: true
    )
  }()

  // MARK: - D · Harbor

  private static let harbor: LibraryTheme = {
    let ink = rgb(0xEFF7F8)
    let accent = rgb(0x80E0CF)
    return LibraryTheme(
      design: .harbor,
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
        sidebarSelectedFill: accent.withAlphaComponent(0.13),
        selectedFill: accent.withAlphaComponent(0.14),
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
      backdrop: .lightField,
      showsSelectionBar: true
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
