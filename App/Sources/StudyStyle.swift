import AppKit
import ClipCore

extension NSColor {
  /// `0xRRGGBB` in sRGB, with a CSS-style 0–255 alpha where the study writes one.
  static func study(_ hex: UInt32, _ alpha: UInt32 = 0xFF) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: CGFloat(alpha) / 255)
  }

  /// CSS `color-mix(in srgb, self (1 - t), other t)`, premultiplied like the browser's.
  func mixed(_ t: CGFloat, with other: NSColor) -> NSColor {
    let a = usingColorSpace(.sRGB) ?? self, b = other.usingColorSpace(.sRGB) ?? other
    let wa = a.alphaComponent * (1 - t), wb = b.alphaComponent * t, alpha = wa + wb
    guard alpha > 0 else { return .clear }
    func c(_ x: CGFloat, _ y: CGFloat) -> CGFloat { (x * wa + y * wb) / alpha }
    return NSColor(srgbRed: c(a.redComponent, b.redComponent), green: c(a.greenComponent, b.greenComponent),
                   blue: c(a.blueComponent, b.blueComponent), alpha: alpha)
  }

  /// This colour painted over an opaque one.
  func over(_ base: NSColor) -> NSColor { base.mixed(alphaComponent, with: withAlphaComponent(1)) }
}

extension NSFont {
  /// CSS weights between AppKit's named ones (the study uses 480, 540, 610, 650…).
  static func study(_ size: CGFloat, _ css: CGFloat = 400, tabular: Bool = false) -> NSFont {
    let stops: [(CGFloat, CGFloat)] = [(400, 0), (500, 0.23), (600, 0.3), (700, 0.4)]
    var weight: CGFloat = css >= 700 ? 0.4 : 0
    for (low, high) in zip(stops, stops.dropFirst()) where css >= low.0 && css < high.0 {
      weight = low.1 + (high.1 - low.1) * (css - low.0) / (high.0 - low.0)
    }
    return tabular ? .monospacedDigitSystemFont(ofSize: size, weight: .init(weight)) : .systemFont(ofSize: size, weight: .init(weight))
  }
}

/// The Classic Library's surfaces, read from the approved study's final cascade. The other
/// designs fill the same roles from their own palettes, so every theme shares one composition.
struct StudyPalette: @unchecked Sendable {
  var ink, dim, muted, accent, sep, surface, paper, hover, selected, sideOn, page, panel: NSColor
  let isLight: Bool
  /// Increase Contrast is on: secondary and coloured text move toward full ink.
  var isStrong = false
  /// Classic light only; the other designs already pass with their own colours.
  var sideText: NSColor?
  var danger: NSColor { isStrong ? (isLight ? .study(0xA32424) : .study(0xFF9D94)) : .study(0xDA5151) }
  var dateRed: NSColor { isStrong ? (isLight ? .study(0xB3261E) : .study(0xFF9D94)) : .study(0xED6565) }

  /// Clipboard uses neutral grays at night. Every other section is navy.
  @MainActor
  static func current(history: Bool) -> StudyPalette {
    let theme = LibraryTheme.current
    let workspace = NSWorkspace.shared
    let p = make(theme, history: history)
    return workspace.accessibilityDisplayShouldIncreaseContrast ? p.strengthened() : p
  }

  /// Under Increase Contrast: secondary text, separators and coloured text move toward full ink.
  func strengthened() -> StudyPalette {
    var p = self
    p.isStrong = true
    p.muted = dim.mixed(0.5, with: ink)
    p.dim = dim.mixed(0.6, with: ink)
    p.sep = ink.withAlphaComponent(0.34)
    p.surface = ink.withAlphaComponent(0.10)
    return p
  }

  static func make(_ theme: LibraryTheme, history: Bool) -> StudyPalette {
    switch theme.variant {
    case .classicLight: return light
    case .classicDark: return history ? historyNight : night
    default:
      let c = theme.colors
      return StudyPalette(ink: c.primaryText, dim: c.subtleText, muted: c.mutedText, accent: c.accent, sep: c.border,
                          surface: c.controlFill, paper: c.buttonFill, hover: c.hoverFill, selected: c.selectedFill,
                          sideOn: c.sidebarSelectedFill, page: c.surface, panel: c.settingsCard, isLight: theme.isLight)
    }
  }

  static let light: StudyPalette = {
    let page = NSColor.study(0xFCFDFF), ink = NSColor.study(0x182135)
    return StudyPalette(ink: ink, dim: .study(0x58637A), muted: .study(0x667186), accent: .study(0x215EE4),
                        sep: .study(0x213059, 0x16), surface: .study(0x253559, 0x0B), paper: .white,
                        hover: .study(0x243769, 0x0E), selected: .study(0xE5EEFF), sideOn: .study(0xFFFFFF, 0xAD),
                        page: page, panel: page.mixed(0.024, with: ink), isLight: true, sideText: .study(0x4A546A))
  }()
  static let night: StudyPalette = {
    let page = NSColor.study(0x151925), ink = NSColor.study(0xF4F5FD)
    return StudyPalette(ink: ink, dim: .study(0xB8C0D4), muted: .study(0xA4AEC7), accent: .study(0x94BAFF),
                        sep: .study(0xC7DAFF, 0x1C), surface: .study(0xD9E0FF, 0x12), paper: .study(0x282D3C),
                        hover: .study(0xBBCFFF, 0x13), selected: .study(0x223657), sideOn: .study(0xAEC6FF, 0x20),
                        page: page, panel: page.mixed(0.024, with: ink), isLight: false)
  }()
  static let historyNight: StudyPalette = {
    var p = night
    p.page = .study(0x202124)
    p.paper = .study(0x343539)
    p.panel = .study(0x1C1D20)
    p.selected = .study(0x324565)
    p.dim = .study(0xC3C6CE)
    p.muted = .study(0xADB1BA)
    p.sep = .study(0xFFFFFF, 0x18)
    return p
  }()

  /// Small text on the selected row: `muted` there is just under 4.5:1.
  var onSelected: NSColor { isLight ? dim : dim.mixed(0.3, with: ink) }
  /// Counts and headings on the translucent light sidebar, readable over a black desktop too.
  var sideMuted: NSColor { isStrong ? muted : sideText ?? muted }
  var sideDim: NSColor { isStrong ? dim : sideText ?? dim }

  /// Text, link and file tiles.
  var textInk: NSColor { isLight ? .study(0xC78216) : .study(0xFFBF62) }
  var fileInk: NSColor { isLight ? .study(0x9371EE) : .study(0xC2A9FF) }
  var green: NSColor { isLight ? .study(0x08845A) : .study(0x55DB9F) }
  var amber: NSColor { isLight ? .study(0xA65A00) : .study(0xFFB64B) }
  var red: NSColor { isLight ? .study(0xCB423A) : .study(0xFF9389) }
}

// MARK: - Icons

/// The study's own glyphs: 24-unit outlines stroked at 1.85 with round caps and joins.
enum StudyIcon: String, CaseIterable {
  case home = "M20 12a8 8 0 1 1-8-8 M7 9C-4 19 1 23 14 15S24 1 17 5 M17 5a1.8 1.8 0 1 0 3.6 0a1.8 1.8 0 1 0-3.6 0"
  case clips = "M8 5H6q-2 0-2 2v13q0 2 2 2h12q2 0 2-2V7q0-2-2-2h-2 M9 2h6q1 0 1 1v3H8V3q0-1 1-1 M8 11h8m-8 5h5"
  case date = "M5 5h14q2 0 2 2v12q0 2-2 2H5q-2 0-2-2V7q0-2 2-2 M7 3v4m10-4v4M3 10h18M7 14h1m4 0h1m4 0h.1M7 17h1m4 0h1"
  case shelf = "M2 14 5 5h14l3 9v5q0 1-2 1H4q-2 0-2-1zM2 14h6l1 3h6l1-3h6"
  case agents = "M4 5h16q2 0 2 2v11q0 2-2 2H4q-2 0-2-2V7q0-2 2-2M6 10l3 3-3 3m6 0h5"
  case watch = "M1 12Q12-4 23 12Q12 28 1 12ZM8.5 12a3.5 3.5 0 1 0 7 0a3.5 3.5 0 1 0-7 0"
  case edit = "M3 6h4m4 0h10M3 17h11m4 0h3M7 6a2 2 0 1 0 4 0a2 2 0 1 0-4 0M14 17a2 2 0 1 0 4 0a2 2 0 1 0-4 0"
  case right = "M9 5l7 7-7 7", left = "M15 5l-7 7 7 7", close = "M6 6l12 12M18 6 6 18", down = "M5 9l7 7 7-7"
  case up = "M5 15l7-7 7 7", send = "M12 20V4M5 11l7-7 7 7"
  case search = "M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0m-2 5 6 6"
  case link = "M9 15l6-6M10 6l2-2a5.6 5.6 0 0 1 8 8l-2 2m-4 4-2 2a5.6 5.6 0 0 1-8-8l2-2"
  case text = "M3 6h18M3 12h18M3 18h10", code = "M7 7l-5 5 5 5M17 7l5 5-5 5M14 3l-4 18"
  case air = "M8 21l4-6 4 6z M5 18a10 10 0 1 1 14 0 M7 15a6 6 0 1 1 10 0 M10 11a2 2 0 1 1 4 0 2 2 0 1 1-4 0"
  case save = "M12 3v12m-5-5 5 5 5-5M3 15v5h18v-5", pop = "M12 5H4v15h15v-7M14 3h7v7m0-7L10 14"
  case play = "M6 3l14 9-14 9z", pause = "M8 5v14m8-14v14", check = "M4 12l5 5L20 6", plus = "M5 12h14M12 5v14"
  case tiles = "M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z"
  case folder = "M2 7V5q0-2 2-2h5l3 3h8q2 0 2 2v11q0 2-2 2H4q-2 0-2-2zM2 10h20"
  case rows = "M3 5h.5M3 12h.5M3 19h.5M8 5h13M8 12h13M8 19h13"
  case sun = "M7 12a5 5 0 1 0 10 0a5 5 0 1 0-10 0 M12 1v2m0 18v2M1 12h2m18 0h2M4 4l1.5 1.5M18.5 18.5 20 20M4 20l1.5-1.5M18.5 5.5 20 4"
  case moon = "M20 15A9 9 0 0 1 9 3a9.5 9.5 0 1 0 11 12Z"
  case pin = "M9 3h6l-1 8 4 4H6l4-4zM12 15v7", pulse = "M2 12h5l3-8 4 16 3-8h5"
  case image = "M3 4h18v16H3zM4 18l5-6 4 4 3-3 5 5M14 9a1.5 1.5 0 1 0 3 0 1.5 1.5 0 1 0-3 0"
  case paper = "M5 3h9l5 5v13H5zM14 3v6h5M9 13h6m-6 4h5", sort = "M3 6h12M3 11h9M3 16h6M18 8v13m-4-4 4 4 4-4"
  case expand = "M4 10V4h6m4 0h6v6m0 4v6h-6m-4 0H4v-6", copy = "M8 8h12v13H8zM4 16H3V3h12v1"
  case stack = "M3 6h11M3 12h11M3 18h6M18 12v10m-5-5h10", reverse = "M7 20V4L3 8m4-4 4 4M17 4v16l-4-4m4 4 4-4"
  case sparkle = "M12 2Q13 11 22 12Q13 13 12 22Q11 13 2 12Q11 11 12 2Z", terminal = "M3 6l6 6-6 6M12 18h9"
  case clock = "M12 2a10 10 0 1 0 .01 0M12 6v6l4 2", shield = "M12 2l9 4v6q0 6-9 10-9-4-9-10V6ZM8 12l3 3 5-6"
  case burst = "M12 2v7M17 3.34l-3.5 6.06M20.66 7l-6.06 3.5M22 12h-7M20.66 17l-6.06-3.5M17 20.66l-3.5-6.06M12 22v-7M7 20.66l3.5-6.06M3.34 17l6.06-3.5M2 12h7M3.34 7l6.06 3.5M7 3.34l3.5 6.06"

  nonisolated(unsafe) private static let paths: [StudyIcon: CGPath] = Dictionary(uniqueKeysWithValues: allCases.map { ($0, SVGOutline.parse($0.rawValue)) })
  var path: CGPath { Self.paths[self]! }

  /// A template image, so `contentTintColor` and drawing with a tint both work.
  func image(_ side: CGFloat, filled: Bool = false, label: String? = nil) -> NSImage {
    let path = self.path
    let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      StudyIcon.stroke(path, in: CGRect(x: 0, y: 0, width: side, height: side), color: .black, filled: filled, context: context)
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = label
    return image
  }

  /// Draws into a flipped context.
  func draw(in rect: CGRect, color: NSColor, filled: Bool = false) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    Self.stroke(path, in: rect, color: color, filled: filled, context: context)
  }

  private static func stroke(_ path: CGPath, in rect: CGRect, color: NSColor, filled: Bool, context: CGContext) {
    context.saveGState()
    context.translateBy(x: rect.minX, y: rect.minY)
    context.scaleBy(x: rect.width / 24, y: rect.height / 24)
    context.setLineWidth(1.85)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setStrokeColor(color.cgColor)
    if filled {
      context.setFillColor(color.cgColor)
      context.addPath(path)
      context.fillPath()
    }
    context.addPath(path)
    context.strokePath()
    context.restoreGState()
  }
}

/// Enough of SVG path data for the study's icons: every command, relative or absolute.
enum SVGOutline {
  static func parse(_ source: String) -> CGPath {
    let path = CGMutablePath()
    var at = CGPoint.zero, control: CGPoint?, quad: CGPoint?
    var index = source.startIndex
    func skip() { while index < source.endIndex, source[index] == " " || source[index] == "," { index = source.index(after: index) } }
    func number() -> CGFloat {
      skip()
      let start = index
      var dot = false
      while index < source.endIndex {
        let c = source[index]
        if c == "-" || c == "+" { if index != start { break } }
        else if c == "." { if dot { break }; dot = true }
        else if !c.isNumber { break }
        index = source.index(after: index)
      }
      return CGFloat(Double(source[start..<index]) ?? 0)
    }
    /// Arc flags are single digits, so "0 1 1-8-8" and "011-8" both read correctly.
    func flag() -> Bool {
      skip()
      guard index < source.endIndex else { return false }
      defer { index = source.index(after: index) }
      return source[index] == "1"
    }
    var command: Character = "M"
    while true {
      skip()
      guard index < source.endIndex else { break }
      if source[index].isLetter { command = source[index]; index = source.index(after: index) }
      else if command == "M" { command = "L" } else if command == "m" { command = "l" }
      let relative = command.isLowercase
      func point() -> CGPoint {
        let x = number(), y = number()
        return relative ? CGPoint(x: at.x + x, y: at.y + y) : CGPoint(x: x, y: y)
      }
      var nextControl: CGPoint?, nextQuad: CGPoint?
      switch command.uppercased() {
      case "M": at = point(); path.move(to: at)
      case "L": at = point(); path.addLine(to: at)
      case "H": let x = number(); at.x = relative ? at.x + x : x; path.addLine(to: at)
      case "V": let y = number(); at.y = relative ? at.y + y : y; path.addLine(to: at)
      case "C", "S":
        let a = command.uppercased() == "C" ? point() : CGPoint(x: 2 * at.x - (control ?? at).x, y: 2 * at.y - (control ?? at).y)
        let b = point(), end = point()
        path.addCurve(to: end, control1: a, control2: b)
        nextControl = b
        at = end
      case "Q", "T":
        let c = command.uppercased() == "Q" ? point() : CGPoint(x: 2 * at.x - (quad ?? at).x, y: 2 * at.y - (quad ?? at).y)
        let end = point()
        path.addQuadCurve(to: end, control: c)
        nextQuad = c
        at = end
      case "A":
        let rx = number(), ry = number(), _ = number(), large = flag(), sweep = flag(), end = point()
        arc(path, from: at, to: end, rx: rx, ry: ry, large: large, sweep: sweep)
        at = end
      case "Z": path.closeSubpath(); at = path.currentPoint
      default: return path
      }
      control = nextControl
      quad = nextQuad
    }
    return path
  }

  /// SVG endpoint arc to centre form (no axis rotation: the icons have none).
  private static func arc(_ path: CGMutablePath, from p: CGPoint, to q: CGPoint, rx: CGFloat, ry: CGFloat, large: Bool, sweep: Bool) {
    guard p != q, rx > 0, ry > 0 else { return }
    let x = (p.x - q.x) / 2 / rx, y = (p.y - q.y) / 2 / ry
    let d = x * x + y * y, grow = max(1, sqrt(d))
    let k = (large == sweep ? -1 : 1) * sqrt(max(0, 1 / min(d, 1) - 1))
    let cx = k * y, cy = -k * x
    let start = atan2(y - cy, x - cx)
    var delta = atan2(-y - cy, -x - cx) - start
    if sweep, delta < 0 { delta += 2 * .pi } else if !sweep, delta > 0 { delta -= 2 * .pi }
    let transform = CGAffineTransform(translationX: (p.x + q.x) / 2 + cx * rx, y: (p.y + q.y) / 2 + cy * ry)
      .scaledBy(x: rx * grow, y: ry * grow)
    path.addRelativeArc(center: .zero, radius: 1, startAngle: start, delta: delta, transform: transform)
  }
}

// MARK: - Views

/// A flipped, layer-backed container with an optional fill and one hairline edge.
class StudyBox: NSView {
  var fill: NSColor? { didSet { needsDisplay = true } }
  var radius: CGFloat = 0 { didSet { needsDisplay = true } }
  var stroke: NSColor? { didSet { needsDisplay = true } }
  var clips = false
  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }

  init(fill: NSColor? = nil, stroke: NSColor? = nil, radius: CGFloat = 0) {
    self.fill = fill
    self.stroke = stroke
    self.radius = radius
    super.init(frame: .zero)
    wantsLayer = true
    layerContentsRedrawPolicy = .onSetNeedsDisplay
  }
  required init?(coder: NSCoder) { nil }

  override func updateLayer() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.backgroundColor = fill?.cgColor
    layer?.borderColor = stroke?.cgColor
    layer?.borderWidth = stroke == nil ? 0 : 1
    layer?.cornerRadius = radius
    layer?.cornerCurve = radius < 6 ? .circular : .continuous
    layer?.masksToBounds = clips
    CATransaction.commit()
  }
}

/// Decoration only: passes every click through to what is under it.
final class StudyGhostBox: StudyBox {
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A plain filled circle.
final class StudyDot: NSView {
  var fill: NSColor? { didSet { needsDisplay = true } }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) { fill?.setFill(); NSBezierPath(ovalIn: bounds).fill() }
}

@MainActor
enum Study {
  static func label(_ text: String = "", _ size: CGFloat, _ weight: CGFloat = 400, _ color: NSColor, kern: CGFloat = -0.16,
                    tabular: Bool = false) -> NSTextField {
    let field = NSTextField(labelWithString: "")
    field.usesSingleLineMode = true
    field.lineBreakMode = .byTruncatingTail
    set(field, text, size, weight, color, kern: kern, tabular: tabular)
    return field
  }

  static func set(_ field: NSTextField, _ text: String, _ size: CGFloat, _ weight: CGFloat = 400, _ color: NSColor,
                  kern: CGFloat = -0.16, tabular: Bool = false) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = field.lineBreakMode
    paragraph.alignment = field.alignment
    let font = NSFont.study(size, weight, tabular: tabular)
    field.font = font
    field.textColor = color
    field.attributedStringValue = NSAttributedString(string: text, attributes: [
      .font: font, .foregroundColor: color, .kern: kern, .paragraphStyle: paragraph
    ])
  }

  static func width(_ text: String, _ font: NSFont, kern: CGFloat = -0.16) -> CGFloat {
    ceil((text as NSString).size(withAttributes: [.font: font, .kern: kern]).width)
  }

  /// Places a one-line label so its line box is centred on `y`.
  static func place(_ field: NSTextField, x: CGFloat, midY y: CGFloat, width: CGFloat) {
    let font = field.font ?? .systemFont(ofSize: 13)
    let height = ceil(font.ascender - font.descender + font.leading) + 1
    field.frame = NSRect(x: x, y: (y - height / 2).rounded(), width: max(0, width), height: height)
  }

  static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

/// Every push button of the study, drawn over a genuine `NSButton` so clicks, keyboard focus,
/// VoiceOver and target/action all stay AppKit's.
final class StudyButton: NSButton {
  enum Look {
    case pill, primary, copy, square, circle, plain, link, danger
    /// On the notch's black: a soft capsule, its warm primary, and a small round button.
    case notch, notchHot, notchCircle, rail
  }
  var run: (() -> Void)?
  var look: Look { didSet { needsDisplay = true } }
  var palette: StudyPalette { didSet { needsDisplay = true } }
  var glyph: StudyIcon? { didSet { needsDisplay = true } }
  var glyphSide: CGFloat = 14
  var glyphFilled = false
  var glyphTrails = false
  var fontSize: CGFloat = 12.5
  var fontWeight: CGFloat = 500
  var textColor: NSColor?
  var glyphColor: NSColor?
  var gap: CGFloat = 6
  var padding: CGFloat = 11
  /// A toggled tool: accent on the selection fill, or pins' own amber.
  var isOn = false { didSet { needsDisplay = true; setAccessibilityValue(isOn ? 1 : 0) } }
  var onInk: NSColor?
  var onFill: NSColor?
  /// A small round button that sits on a picture gets an opaque face and a rim.
  var solid = false
  /// Shown, for a moment, in place of the title ("Copied").
  private var flash: (text: String, task: Task<Void, Never>)?
  private var hovering = false
  private var area: NSTrackingArea?

  /// How much lighter than its card a `.notchCircle` is at rest.
  var lift: CGFloat = 0.1

  init(_ title: String = "", glyph: StudyIcon? = nil, look: Look = .pill, palette: StudyPalette, run: (() -> Void)? = nil) {
    self.look = look
    self.palette = palette
    self.glyph = glyph
    self.run = run
    super.init(frame: .zero)
    self.title = title
    isBordered = false
    setButtonType(.momentaryChange)
    target = self
    action = #selector(fire)
    wantsLayer = true
    focusRingType = .exterior
  }
  required init?(coder: NSCoder) { nil }

  @objc private func fire() { run?() }
  /// Dims the button when there is a reason it can't work, and gives that reason.
  func block(_ reason: String?) {
    guard let reason else { return }
    isEnabled = false
    toolTip = reason
    setAccessibilityHelp(reason)
  }
  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override var isEnabled: Bool { didSet { needsDisplay = true } }
  /// Reads as the confirmation ("Copied") while one shows, as the button looks and as VoiceOver says.
  override var title: String {
    get { if let flash, !flash.text.isEmpty { flash.text } else { super.title } }
    set { super.title = newValue; needsDisplay = true }
  }
  override var isHighlighted: Bool {
    didSet {
      guard isHighlighted != oldValue else { return }
      needsDisplay = true
      press(isHighlighted)
    }
  }

  private func press(_ down: Bool) {
    guard let layer, !Study.reduceMotion else { return }
    let scale: CGFloat = down ? 0.965 : 1
    let center = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
    let anchor = layer.anchorPoint
    let offset = CGPoint(x: center.x - layer.bounds.width * anchor.x, y: center.y - layer.bounds.height * anchor.y)
    CATransaction.begin()
    CATransaction.setAnimationDuration(0.15)
    layer.transform = down ? CATransform3DTranslate(CATransform3DScale(
      CATransform3DMakeTranslation(offset.x, offset.y, 0), scale, scale, 1), -offset.x, -offset.y, 0) : CATransform3DIdentity
    CATransaction.commit()
  }

  func confirm(_ text: String, spoken: String? = nil) {
    flash?.task.cancel()
    let task = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(1_150))
      guard !Task.isCancelled, let self else { return }
      self.flash = nil
      self.needsDisplay = true
    }
    flash = (text, task)
    needsDisplay = true
    NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
      .announcement: spoken ?? text, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
  }

  var corner: CGFloat {
    switch look {
    case .copy, .circle, .notch, .notchHot, .notchCircle, .rail: bounds.height / 2
    case .square: 7
    default: min(8, bounds.height / 2)
    }
  }

  var font0: NSFont { .study(fontSize, look == .primary ? max(fontWeight, 550) : fontWeight) }
  /// Width for the title and glyph, as the browser sizes the same button.
  var naturalWidth: CGFloat {
    let title = super.title // a confirmation never changes the width
    let text = title.isEmpty ? 0 : Study.width(title, font0)
    return ceil(text + (glyph == nil ? 0 : glyphSide + (title.isEmpty ? 0 : gap)) + padding * 2)
  }
  override var intrinsicContentSize: NSSize { NSSize(width: naturalWidth, height: 28) }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let area { removeTrackingArea(area) }
    let next = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil)
    area = next
    addTrackingArea(next)
  }
  override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
  override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); hovering = false }

  // What `OrbitButton` promises too: one named button for VoiceOver, and a keyboard stop that a click
  // does not take, so the list keeps its arrow keys and Return.
  /// For a button on a view that is reused for other clips, where VoiceOver gets an action instead.
  var isHiddenFromVoiceOver = false { didSet { cell?.setAccessibilityElement(!isHiddenFromVoiceOver) } }
  override func isAccessibilityElement() -> Bool { !isHiddenFromVoiceOver }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? {
    if let label = super.accessibilityLabel(), !label.isEmpty { return label }
    return title.isEmpty ? toolTip : title
  }
  override func accessibilityPerformPress() -> Bool { isEnabled && sendAction(action, to: target) }
  override var acceptsFirstResponder: Bool {
    let type = NSApp.currentEvent?.type
    return isEnabled && !isBeingClicked && type != .leftMouseDown && type != .rightMouseDown
  }
  /// A Tab stop when the system's keyboard navigation is on, like the Library's other buttons.
  override var canBecomeKeyView: Bool { isEnabled && NSApp.isFullKeyboardAccessEnabled && !isHiddenOrHasHiddenAncestor }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: corner, yRadius: corner).fill() }
  override var focusRingMaskBounds: NSRect { bounds }

  override func draw(_ dirtyRect: NSRect) {
    let hot = hovering && isEnabled
    let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: corner, yRadius: corner)
    let context = NSGraphicsContext.current?.cgContext
    context?.saveGState()
    if !isEnabled { context?.setAlpha(look == .copy ? 0.44 : 0.3) }
    context?.beginTransparencyLayer(auxiliaryInfo: nil)
    var ink = textColor ?? palette.ink
    switch look {
    case .pill:
      palette.paper.setFill()
      shape.fill()
      if hot { palette.surface.setFill(); shape.fill() }
      palette.sep.setStroke()
      shape.stroke()
    case .primary:
      let tones: [NSColor] = hot ? [.study(0x245AE0), .study(0x245AE0)] : [.study(0x427CF9), .study(0x2461EF)]
      NSGradient(colors: tones)?.draw(in: NSBezierPath(roundedRect: bounds, xRadius: corner, yRadius: corner), angle: 90)
      NSColor.white.withAlphaComponent(0.16).setFill()
      NSRect(x: corner, y: 0, width: bounds.width - corner * 2, height: 1).fill()
      ink = .white
    case .copy:
      NSGradient(colors: [.study(0xDE7E9D), .study(0x999BCA), .study(0xEFD68B)], atLocations: [0, 0.39, 1], colorSpace: .sRGB)?
        .draw(in: NSBezierPath(roundedRect: bounds, xRadius: corner, yRadius: corner), angle: 20)
      let inner = bounds.insetBy(dx: 2, dy: 2)
      let body = NSBezierPath(roundedRect: inner, xRadius: inner.height / 2, yRadius: inner.height / 2)
      NSGradient(starting: hot ? .study(0x2D2E36) : .study(0x222329), ending: hot ? .study(0x16181D) : .study(0x0E1014))?.draw(in: body, angle: 90)
      ink = .white
    case .square:
      ink = isOn ? (onInk ?? palette.accent) : palette.dim
      if isOn { (onFill ?? palette.selected).setFill(); shape.fill() }
      else if hot { palette.surface.setFill(); shape.fill() }
    case .circle:
      ink = palette.dim
      palette.paper.setFill()
      shape.fill()
      if hot { palette.hover.setFill(); shape.fill() }
      palette.sep.setStroke()
      shape.stroke()
    case .plain:
      ink = textColor ?? palette.dim
      if hot { palette.hover.setFill(); shape.fill() }
    case .link: ink = textColor ?? palette.accent
      if hot { palette.hover.setFill(); shape.fill() }
    case .notch, .notchCircle:
      ink = textColor ?? .white
      (onFill != nil ? onFill! : solid ? .study(hot ? 0x595962 : 0x34343B) : look == .notchCircle ? NSColor.white.withAlphaComponent(hot ? lift + 0.1 : lift) : hot ? NSColor.white.withAlphaComponent(0.2) : .study(0x242426)).setFill()
      NSBezierPath(roundedRect: bounds, xRadius: corner, yRadius: corner).fill()
      if solid { NSColor.white.withAlphaComponent(0.19).setStroke(); shape.stroke() }
    case .rail:
      ink = isOn || hot ? .white : .study(0xA6A6AD)
      if isOn { NSColor.study(0x2B2B2E).setFill(); NSBezierPath(roundedRect: bounds, xRadius: corner, yRadius: corner).fill() }
    case .notchHot:
      ink = .study(0x271100)
      (hot ? NSColor.study(0xFFD4AC) : .study(0xFFAB76)).setFill()
      NSBezierPath(roundedRect: bounds, xRadius: corner, yRadius: corner).fill()
    case .danger: ink = palette.danger
      if hot { palette.hover.setFill(); shape.fill() }
    }
    let text = flash?.text ?? title
    let mark = flash == nil ? glyph : .check
    let attributes: [NSAttributedString.Key: Any] = [.font: font0, .foregroundColor: ink, .kern: -0.16]
    let size = (text as NSString).size(withAttributes: attributes)
    let content = (text.isEmpty ? 0 : size.width) + (mark == nil ? 0 : glyphSide + (text.isEmpty ? 0 : gap))
    let room = bounds.width - 6
    var x = max(3, (bounds.width - min(content, room)) / 2)
    if alignment == .left { x = padding }
    if let mark, !glyphTrails {
      mark.draw(in: CGRect(x: x, y: (bounds.height - glyphSide) / 2, width: glyphSide, height: glyphSide),
                color: glyphColor ?? ink, filled: glyphFilled)
      x += glyphSide + gap
    }
    if !text.isEmpty {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      var drawn = attributes
      drawn[.paragraphStyle] = style
      let width = min(ceil(size.width) + 1, bounds.width - x - 3 - (glyphTrails && mark != nil ? glyphSide + gap : 0))
      (text as NSString).draw(in: NSRect(x: x, y: ((bounds.height - size.height) / 2).rounded(), width: max(0, width), height: ceil(size.height)),
                              withAttributes: drawn)
      x += width + gap
    }
    if let mark, glyphTrails {
      mark.draw(in: CGRect(x: x, y: (bounds.height - glyphSide) / 2, width: glyphSide, height: glyphSide), color: glyphColor ?? ink, filled: glyphFilled)
    }
    context?.endTransparencyLayer()
    context?.restoreGState()
  }
}

/// The study's segmented filter: a soft track with one raised choice.
final class StudySegments: StudyBox {
  private(set) var buttons: [Segment] = []
  var onPick: ((Int) -> Void)?
  var palette: StudyPalette { didSet { fill = palette.surface; buttons.forEach { $0.palette = palette } } }
  var selected = 0 {
    didSet { syncChosen() }
  }
  private func syncChosen() {
    for (i, b) in buttons.enumerated() {
      b.chosen = i == selected
      b.isTabStop = i == (buttons.indices.contains(selected) ? selected : 0) // none chosen: the first
    }
  }
  private func step(from i: Int, by d: Int) {
    guard buttons.indices.contains(i + d) else { return }
    window?.makeFirstResponder(buttons[i + d])
    buttons[i + d].run?()
  }
  let buttonPadding: CGFloat
  let buttonHeight: CGFloat
  let fontSize: CGFloat

  final class Segment: NSButton {
    var palette: StudyPalette { didSet { needsDisplay = true } }
    var glyph: StudyIcon?
    var size: CGFloat = 12
    var chosen = false { didSet { needsDisplay = true } }
    var run: (() -> Void)?
    private var hovering = false
    init(palette: StudyPalette) {
      self.palette = palette
      super.init(frame: .zero)
      isBordered = false
      setButtonType(.momentaryChange)
      target = self
      action = #selector(fire)
      wantsLayer = true
      addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { nil }
    @objc private func fire() { run?() }
    /// One Tab stop for the group, on the chosen segment, like the sidebar's rows: Tab reaches it
    /// whatever the system's keyboard navigation setting, the arrows move the choice.
    var isTabStop = false
    var onStep: ((Int) -> Void)?
    override var acceptsFirstResponder: Bool { isEnabled && !isBeingClicked }
    override var canBecomeKeyView: Bool { isTabStop && !isHiddenOrHasHiddenAncestor }
    override func keyDown(with event: NSEvent) {
      let back = userInterfaceLayoutDirection == .rightToLeft ? 1 : -1
      switch event.keyCode {
      case 123 where event.modifierFlags.isDisjoint(with: [.command, .option, .control]): onStep?(back)
      case 124 where event.modifierFlags.isDisjoint(with: [.command, .option, .control]): onStep?(-back)
      case 49, 36, 76: run?()
      default: super.keyDown(with: event)
      }
    }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func isAccessibilitySelected() -> Bool { chosen }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityValue() -> Any? { chosen ? 1 : 0 }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill() }
    override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
    override func draw(_ dirtyRect: NSRect) {
      let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
      if chosen {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .study(0x152242, 0x20)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        palette.paper.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        palette.sep.setStroke()
        shape.stroke()
      } else if hovering { palette.hover.setFill(); shape.fill() }
      let ink = chosen ? palette.ink : palette.dim
      if let glyph {
        glyph.draw(in: CGRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16), color: ink)
        return
      }
      let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.study(size, 500), .foregroundColor: ink, .kern: -0.16]
      let s = (title as NSString).size(withAttributes: attributes)
      (title as NSString).draw(at: NSPoint(x: (bounds.width - s.width) / 2, y: ((bounds.height - s.height) / 2).rounded()), withAttributes: attributes)
    }
  }

  init(_ titles: [String], glyphs: [StudyIcon?] = [], palette: StudyPalette, fontSize: CGFloat = 12, padding: CGFloat = 10, height: CGFloat = 25) {
    self.palette = palette
    self.fontSize = fontSize
    buttonPadding = padding
    buttonHeight = height
    super.init(fill: palette.surface, radius: 10)
    for (i, title) in titles.enumerated() {
      let button = Segment(palette: palette)
      button.title = title
      button.size = fontSize
      button.glyph = glyphs.indices.contains(i) ? glyphs[i] : nil
      button.chosen = i == 0
      button.setAccessibilityLabel(title)
      if button.glyph != nil { button.toolTip = title }
      button.run = { [weak self] in
        self?.selected = i
        self?.onPick?(i)
      }
      button.onStep = { [weak self] in self?.step(from: i, by: $0) }
      buttons.append(button)
      addSubview(button)
    }
    syncChosen()
    setAccessibilityElement(true)
    setAccessibilityRole(.radioGroup)
  }
  required init?(coder: NSCoder) { nil }

  func width(padding: CGFloat? = nil, fontSize size: CGFloat? = nil) -> CGFloat {
    buttons.reduce(CGFloat(5 + buttons.count)) { $0 + segmentWidth($1, padding ?? buttonPadding, size ?? fontSize) }
  }
  private func segmentWidth(_ b: Segment, _ padding: CGFloat, _ size: CGFloat) -> CGFloat {
    b.glyph != nil ? 36 : Study.width(b.title, .study(size, 500)) + padding * 2
  }

  /// Lays the segments out at `origin`; narrow panes tighten the padding exactly as the study does.
  func place(at origin: NSPoint, padding: CGFloat? = nil, fontSize size: CGFloat? = nil) {
    frame = NSRect(origin: origin, size: NSSize(width: width(padding: padding, fontSize: size), height: buttonHeight + 6))
    var x: CGFloat = 3
    for b in buttons {
      b.size = size ?? fontSize
      let w = segmentWidth(b, padding ?? buttonPadding, size ?? fontSize)
      b.frame = NSRect(x: x, y: 3, width: w, height: buttonHeight)
      x += w + 1
    }
  }
}

/// A 14 pt checkbox. The click area is larger than the mark; the mark sits at `markOrigin`.
final class StudyCheckbox: NSButton {
  static let blue = NSColor.study(0x2765F3)
  var palette = StudyPalette.light { didSet { needsDisplay = true } }
  var run: (() -> Void)?
  /// Quiet until its row is hovered or focused; a checked box is always full strength.
  var isProminent = false { didSet { if isProminent != oldValue { updateStrength() } } }
  private var focused = false { didSet { updateStrength() } }

  init() {
    super.init(frame: .zero)
    setButtonType(.switch)
    title = ""
    isBordered = false
    target = self
    action = #selector(fire)
    wantsLayer = true
    updateStrength()
  }
  required init?(coder: NSCoder) { nil }

  @objc private func fire() { updateStrength(); run?() }
  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  /// A click checks the clip and leaves the arrow keys and Return with the list.
  override var acceptsFirstResponder: Bool { !isBeingClicked }
  override func becomeFirstResponder() -> Bool { focused = true; return super.becomeFirstResponder() }
  override func resignFirstResponder() -> Bool { focused = false; return super.resignFirstResponder() }
  override var state: NSControl.StateValue { didSet { if state != oldValue { updateStrength() } } }
  var strength: CGFloat { state == .on || isProminent || focused ? 1 : 0.42 }
  private func updateStrength() { layer?.opacity = Float(strength); needsDisplay = true }

  override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
  override func accessibilityValue() -> Any? { state == .on ? 1 : 0 }
  /// A press without the pointer: the same action as a click, with no button flash to wait for.
  override func accessibilityPerformPress() -> Bool {
    guard isEnabled else { return false }
    setNextState()
    return sendAction(action, to: target)
  }

  var box: NSRect { NSRect(x: ((bounds.width - 14) / 2).rounded(), y: ((bounds.height - 14) / 2).rounded(), width: 14, height: 14) }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: box.insetBy(dx: -1, dy: -1), xRadius: 4, yRadius: 4).fill() }
  override var focusRingMaskBounds: NSRect { box.insetBy(dx: -1, dy: -1) }

  override func draw(_ dirtyRect: NSRect) {
    let shape = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 2.5, yRadius: 2.5)
    if state == .on {
      (isHighlighted ? Self.blue.mixed(0.15, with: .black) : Self.blue).setFill()
      NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
      let tick = NSBezierPath()
      tick.move(to: NSPoint(x: box.minX + 3.2, y: box.minY + 7.3))
      tick.line(to: NSPoint(x: box.minX + 5.9, y: box.minY + 10))
      tick.line(to: NSPoint(x: box.minX + 10.9, y: box.minY + 4.1))
      tick.lineWidth = 1.9
      tick.lineCapStyle = .round
      tick.lineJoinStyle = .round
      NSColor.white.setStroke()
      tick.stroke()
    } else {
      (palette.isLight ? NSColor.white : NSColor.study(0x3B3B3B)).setFill()
      shape.fill()
      (palette.isLight ? NSColor.study(0x767676) : NSColor.study(0x858585)).setStroke()
      shape.stroke()
    }
  }
}

/// A native pop-up with the study's quiet chrome. The menu itself stays AppKit's.
final class StudyPopUp: NSPopUpButton {
  var palette: StudyPalette { didSet { needsDisplay = true } }
  var showsFill = true
  var fontSize: CGFloat = 12.5
  var onPick: ((Int) -> Void)?

  init(palette: StudyPalette) {
    self.palette = palette
    super.init(frame: .zero, pullsDown: false)
    isBordered = false
    target = self
    action = #selector(fire)
    wantsLayer = true
  }
  required init?(coder: NSCoder) { nil }
  @objc private func fire() { needsDisplay = true; onPick?(indexOfSelectedItem) }
  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  func setChoices(_ titles: [String], selected: Int) {
    removeAllItems()
    // Added through the menu: `addItems(withTitles:)` drops repeated titles.
    for title in titles { menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: "")) }
    if titles.indices.contains(selected) { selectItem(at: selected) }
    needsDisplay = true
  }
  var fittingTitleWidth: CGFloat { Study.width(titleOfSelectedItem ?? "", .study(fontSize, 500)) }

  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }
  override var focusRingMaskBounds: NSRect { bounds }
  override func draw(_ dirtyRect: NSRect) {
    if showsFill {
      palette.surface.setFill()
      NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
    let ink = showsFill ? palette.ink : palette.dim
    let style = NSMutableParagraphStyle()
    style.lineBreakMode = .byTruncatingTail
    let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.study(fontSize, 500), .foregroundColor: ink, .kern: -0.16, .paragraphStyle: style]
    let text = (titleOfSelectedItem ?? "") as NSString
    let h = ceil(text.size(withAttributes: attributes).height), x: CGFloat = showsFill ? 14 : 1
    text.draw(in: NSRect(x: x, y: ((bounds.height - h) / 2).rounded(), width: bounds.width - x - 18, height: h), withAttributes: attributes)
    StudyIcon.down.draw(in: CGRect(x: bounds.width - 15, y: bounds.midY - 5, width: 10, height: 10), color: ink)
  }
}

/// The tinted tile that stands in for a clip without a picture.
final class StudyTile: NSView {
  enum Kind { case text, link, code, file }
  var kind = Kind.text { didSet { needsDisplay = true } }
  var palette: StudyPalette { didSet { needsDisplay = true } }
  var glyphSide: CGFloat = 17
  var radius: CGFloat = 9
  init(palette: StudyPalette) { self.palette = palette; super.init(frame: .zero); wantsLayer = true }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) { Self.draw(kind, in: bounds, palette: palette, glyph: glyphSide, radius: radius) }

  static func draw(_ kind: Kind, in rect: NSRect, palette: StudyPalette, glyph: CGFloat, radius: CGFloat) {
    let (fill, ink, icon): (NSColor, NSColor, StudyIcon) = switch kind {
    case .text: (.study(0xFFB546, 0x23), palette.textInk, .text)
    case .code: (.study(0xFFB546, 0x23), palette.textInk, .code)
    case .link: (.study(0x4088FF, palette.isLight ? 0x16 : 0x2A), palette.accent, .link)
    case .file: (.study(0x8870FF, 0x1E), palette.fileInk, .paper)
    }
    fill.setFill()
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    icon.draw(in: CGRect(x: rect.midX - glyph / 2, y: rect.midY - glyph / 2, width: glyph, height: glyph), color: ink)
  }
}

/// The study's Saturn badge: the Orbit mark on its blue-violet tile.
final class StudySaturn: NSView {
  override var isFlipped: Bool { true }
  override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; setAccessibilityElement(false) }
  required init?(coder: NSCoder) { nil }
  override func draw(_ dirtyRect: NSRect) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    let shape = NSBezierPath(roundedRect: bounds, xRadius: bounds.width * 10 / 35, yRadius: bounds.width * 10 / 35)
    context.saveGState()
    shape.addClip()
    NSGradient(starting: .study(0x3C7BF5), ending: .study(0x252891))?.draw(in: bounds, angle: 55)
    func glow(_ color: NSColor, at: CGPoint, reach: CGFloat) {
      NSGradient(starting: color, ending: color.withAlphaComponent(0))?.draw(
        fromCenter: at, radius: 0, toCenter: at, radius: reach, options: [])
    }
    glow(.study(0x83D4FF), at: CGPoint(x: bounds.width * 0.9, y: 0), reach: bounds.width * 0.9)
    glow(.study(0xC392FF), at: CGPoint(x: bounds.width * 0.09, y: bounds.height * 1.08), reach: bounds.width * 0.78)
    NSColor.white.withAlphaComponent(0.47).setFill()
    NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    context.translateBy(x: bounds.midX, y: bounds.midY)
    context.rotate(by: -14 * .pi / 180)
    let side = bounds.width * 27 / 35
    StudyIcon.home.draw(in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side), color: .white)
    context.restoreGState()
  }
}

extension NSScrollView {
  /// Thin overlay scroller, no chrome.
  static func study(_ document: NSView?) -> NSScrollView {
    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.hasVerticalScroller = true
    scroll.hasHorizontalScroller = false
    scroll.autohidesScrollers = true
    scroll.documentView = document
    MainActor.assumeIsolated { LibraryTokens.styleOverlayScroller(scroll) }
    return scroll
  }
}

extension WorkspaceTool {
  var title: String { self == .queue ? "Pins & queue" : rawValue }
  var glyph: StudyIcon {
    switch self {
    case .shelves: .folder
    case .queue: .pin
    case .activity: .pulse
    case .agents: .agents
    case .calendar: .date
    }
  }
  func tint(_ palette: StudyPalette) -> NSColor {
    switch self {
    case .shelves: palette.accent
    case .queue: .study(0xE38225)
    case .activity: .study(0x0CA57B)
    case .agents: .study(0x915DE4)
    case .calendar: .study(0xEB5861)
    }
  }
}

extension ShelfTint {
  /// Folder colours, and the softer dots beside names.
  var folder: NSColor {
    switch self {
    case .blue: .study(0x408CFC)
    case .mint: .study(0x16B286)
    case .orange: .study(0xFC9947)
    case .pink: .study(0xEF7382)
    case .purple: .study(0x8F6BEA)
    case .lemon: .study(0xDFBB45)
    }
  }
  var dot: NSColor { Self.dot(Self.allCases.firstIndex(of: self) ?? 0) }
  static func dot(_ index: Int) -> NSColor {
    let hues: [UInt32] = [0x78BDFF, 0x62DFB1, 0xFFBD72, 0xFFA1AF, 0xC3A0FF, 0xF4EDB6]
    return .study(hues[index % hues.count])
  }
}

extension LibraryCategory {
  var glyph: StudyIcon {
    switch self {
    case .links: .link
    case .files: .paper
    case .code: .agents
    case .notes: .text
    case .snippets: .clips
    case .images: .image
    }
  }
}
