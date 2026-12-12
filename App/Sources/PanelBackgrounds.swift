import AppKit
import ClipCore
import QuartzCore

/// Each window clips one translated copy of this same union-sized coordinate field.
@MainActor
final class PanelBackgroundLayers {
  let style: PanelBackgroundStyle
  let root = CALayer()
  let gradient = CAGradientLayer()
  let grain = CALayer()
  private let orbit = CAShapeLayer()
  private var glows: [CAGradientLayer] = []
  private let auroraScrim = CAGradientLayer()
  private var lastPanel = CGRect.null
  private var lastUnion = CGRect.null

  init(style: PanelBackgroundStyle) {
    self.style = style
    root.name = "panel-background-union"
    gradient.name = "linear-field"
    gradient.startPoint = CGPoint(x: 0, y: 0.5)
    gradient.endPoint = CGPoint(x: 1, y: 0.5)
    gradient.colors = style.stops.map { NSColor($0.color).cgColor }
    gradient.locations = style.stops.map { NSNumber(value: $0.position) }
    root.addSublayer(gradient)
    for spec in style.glows {
      let glow = CAGradientLayer()
      glow.type = .radial
      glow.startPoint = CGPoint(x: 0.5, y: 0.5)
      glow.endPoint = CGPoint(x: 1, y: 1)
      let color = spec.color
      glow.colors = [NSColor(color).cgColor, NSColor(color.withAlpha(0)).cgColor]
      root.addSublayer(glow)
      glows.append(glow)
    }
    if let color = style.ringColor {
      orbit.name = "orbital-arc"
      orbit.fillColor = NSColor.clear.cgColor
      orbit.strokeColor = NSColor(color).cgColor
      orbit.lineWidth = 1
      root.addSublayer(orbit)
    }
    grain.name = "aligned-grain"
    grain.backgroundColor = Self.noise.cgColor
    grain.opacity = Float(style.grainOpacity)
    root.addSublayer(grain)
    if style == .aurora {
      auroraScrim.name = "aurora-local-contrast"
      auroraScrim.type = .radial
      auroraScrim.startPoint = CGPoint(x: 0.5, y: 0.5)
      auroraScrim.endPoint = CGPoint(x: 1, y: 1)
      auroraScrim.colors = [NSColor.black.withAlphaComponent(0.72).cgColor, NSColor.clear.cgColor]
      root.addSublayer(auroraScrim)
    }
  }

  func layout(panel: CGRect, union: CGRect) {
    guard panel != lastPanel || union != lastUnion else { return }
    lastPanel = panel
    lastUnion = union
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    root.frame = CGRect(x: union.minX - panel.minX, y: union.minY - panel.minY,
                        width: union.width, height: union.height)
    gradient.frame = root.bounds
    grain.frame = root.bounds
    // Only the text panel receives extra darkening, aligned with the cream glow.
    // The shared field and image panel keep the original luminous core.
    auroraScrim.isHidden = panel.minX == union.minX
    auroraScrim.frame = CGRect(x: (0.50 - 0.43) * union.width, y: (0.99 - 0.90) * union.height,
                               width: 0.86 * union.width, height: 1.80 * union.height)
    if style.ringColor != nil {
      orbit.frame = root.bounds
      orbit.path = CGPath(ellipseIn: CGRect(x: union.width * 0.10, y: union.height * 0.63,
                                           width: union.width * 1.05, height: union.height * 0.44), transform: nil)
    }
    for (layer, spec) in zip(glows, style.glows) {
      layer.frame = CGRect(x: (spec.x - spec.radiusX) * union.width,
                           y: (spec.y - spec.radiusY) * union.height,
                           width: 2 * spec.radiusX * union.width,
                           height: 2 * spec.radiusY * union.height)
    }
    CATransaction.commit()
  }

  /// One deterministic 64 px tile, shared across all surfaces/styles. A union-sized
  /// layer fixes both phase and scale across the seam; only its opacity varies.
  private static let noise: NSColor = {
    let side = 64
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    var state: UInt32 = 0x1585B2D3
    for offset in stride(from: 0, to: pixels.count, by: 4) {
      state = state &* 1_664_525 &+ 1_013_904_223
      let alpha = UInt8(state >> 24)
      let channel = state & 0x8000 == 0 ? alpha : 0
      pixels[offset] = channel
      pixels[offset + 1] = channel
      pixels[offset + 2] = channel
      pixels[offset + 3] = alpha
    }
    let provider = CGDataProvider(data: Data(pixels) as CFData)!
    let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    return NSColor(patternImage: NSImage(cgImage: image, size: NSSize(width: 64, height: 64)))
  }()
}

@MainActor
final class PanelBackgroundController: NSObject {
  // Foundation defaults are thread-safe; only observer removal uses this outside MainActor.
  nonisolated(unsafe) private let defaults: UserDefaults
  private(set) var style: PanelBackgroundStyle
  var onChange: ((PanelBackgroundStyle) -> Void)?
  let menu = NSMenu(title: "Panel Background")

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    style = defaults.string(forKey: PanelBackgroundStyle.defaultsKey).flatMap(PanelBackgroundStyle.init(rawValue:))
      ?? .defaultStyle
    super.init()
    for style in PanelBackgroundStyle.allCases {
      let item = menu.addItem(withTitle: style.title, action: #selector(selectStyle(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = style.rawValue
    }
    updateChecks()
    defaults.addObserver(self, forKeyPath: PanelBackgroundStyle.defaultsKey, options: [.new], context: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged),
                                           name: UserDefaults.didChangeNotification, object: defaults)
  }

  deinit {
    defaults.removeObserver(self, forKeyPath: PanelBackgroundStyle.defaultsKey)
    NotificationCenter.default.removeObserver(self)
  }

  nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                         change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
    Task { @MainActor [weak self] in self?.refresh() }
  }
  @objc nonisolated private func defaultsChanged() {
    Task { @MainActor [weak self] in self?.refresh() }
  }

  func refresh() {
    // Event-driven; no preference-polling timer. Also called on menu/open so a
    // `defaults write` is picked up even if CFPreferences coalesces notifications.
    let next = defaults.string(forKey: PanelBackgroundStyle.defaultsKey).flatMap(PanelBackgroundStyle.init(rawValue:))
      ?? .defaultStyle
    guard next != style else { return }
    style = next
    updateChecks()
    onChange?(style)
  }
  @objc private func selectStyle(_ item: NSMenuItem) {
    guard let raw = item.representedObject as? String, PanelBackgroundStyle(rawValue: raw) != nil else { return }
    defaults.set(raw, forKey: PanelBackgroundStyle.defaultsKey)
    refresh()
  }
  private func updateChecks() {
    for item in menu.items { item.state = item.representedObject as? String == style.rawValue ? .on : .off }
  }
}

/// The panel chrome's radii. The panels keep these tighter corners; the Library's are its own.
enum PanelGraphite {
  static let radii = LibraryRadii(panel: 10, row: 7, control: 6, small: 4)
  /// The selected row's emphasized left side, inside its 1 pt accent border.
  static let selectionEdgeWidth: CGFloat = 3
}

/// Rows own their selected look: the Library's selected-row treatment, a full accent border
/// that follows the row's corner radius exactly with the left side emphasized over its full
/// height, on a champagne tint. On the vivid backdrops a feathered dark backing keeps the
/// text contrast; on graphite Slate there is none. Only visible row views are allocated.
final class PanelSelectionRowView: NSTableRowView {
  static let identifier = NSUserInterfaceItemIdentifier("panel-selection-row")
  private let scrim = CAGradientLayer()
  private let feather = CAGradientLayer()
  private let selection = CALayer()
  private let selectionEdge = CALayer()
  /// Follows the panel this row is in; rows outside a panel use the default style.
  private(set) var panelStyle = PanelBackgroundStyle.defaultStyle
  override var wantsUpdateLayer: Bool { true }
  override var isSelected: Bool {
    get { super.isSelected }
    set { super.isSelected = newValue; updateLayer() }
  }
  override var selectionHighlightStyle: NSTableView.SelectionHighlightStyle { didSet { updateLayer() } }
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    identifier = Self.identifier
    selectionHighlightStyle = .none
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    scrim.name = "row-contrast-scrim"
    scrim.startPoint = CGPoint(x: 0, y: 0.5)
    scrim.endPoint = CGPoint(x: 1, y: 0.5)
    scrim.locations = [0, 0.08, 0.92, 1]
    feather.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
    feather.locations = [0, 0.18, 0.82, 1]
    feather.startPoint = CGPoint(x: 0.5, y: 0)
    feather.endPoint = CGPoint(x: 0.5, y: 1)
    scrim.mask = feather
    layer?.insertSublayer(scrim, at: 0)
    selection.name = "row-selection"
    selection.cornerRadius = PanelGraphite.radii.row
    selection.cornerCurve = .continuous
    // Clipping to the same rounded rect makes the left emphasis follow the corners exactly.
    selection.masksToBounds = true
    selection.borderWidth = 1
    selection.backgroundColor = NSColor(PanelBackgroundPalette.selectedFill).cgColor
    selection.borderColor = NSColor(PanelBackgroundPalette.selectedBorder).cgColor
    selectionEdge.name = "row-selection-edge"
    selectionEdge.backgroundColor = NSColor(PanelBackgroundPalette.selectedBorder).cgColor
    selection.addSublayer(selectionEdge)
    layer?.insertSublayer(selection, above: scrim)
    updateLayer()
  }
  required init?(coder: NSCoder) { nil }
  override func drawSelection(in dirtyRect: NSRect) {}
  override func drawBackground(in dirtyRect: NSRect) {}
  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let style = (window as? OrbitPanel)?.backgroundStyle { setPanelStyle(style) }
  }
  func setPanelStyle(_ style: PanelBackgroundStyle) {
    guard style != panelStyle else { return }
    panelStyle = style
    updateLayer()
  }
  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    scrim.frame = bounds.insetBy(dx: -28, dy: 0)
    feather.frame = scrim.bounds
    // The Library's highlight inset (4 pt in, 2 pt from each neighbour).
    selection.frame = NSRect(x: 4, y: 2, width: max(0, bounds.width - 8), height: max(0, bounds.height - 4))
    selectionEdge.frame = CGRect(x: 0, y: 0, width: PanelGraphite.selectionEdgeWidth, height: selection.bounds.height)
    CATransaction.commit()
  }
  override func updateLayer() {
    layer?.backgroundColor = NSColor.clear.cgColor
    let color = isSelected ? panelStyle.selectedRowScrim : panelStyle.rowScrim
    let clear = NSColor.clear.cgColor
    let dark = NSColor(color).cgColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    scrim.colors = [clear, dark, dark, clear]
    scrim.isHidden = color.a == 0
    selection.isHidden = !isSelected
    CATransaction.commit()
  }
}

extension TextListController {
  func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
    tableView.makeView(withIdentifier: PanelSelectionRowView.identifier, owner: nil) as? PanelSelectionRowView
      ?? PanelSelectionRowView(frame: .zero)
  }
}

/// Only the small text-bearing label receives a scrim; its surrounding field stays vivid.
@MainActor
func applyPanelLabelScrim(_ label: NSTextField) {
  label.drawsBackground = true
  label.backgroundColor = NSColor(PanelBackgroundPalette.labelScrim)
  label.wantsLayer = true
  label.layer?.cornerRadius = PanelGraphite.radii.small
  label.layer?.masksToBounds = true
}
