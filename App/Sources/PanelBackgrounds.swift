import AppKit
import ClipCore
import QuartzCore

@MainActor
final class PanelBackgroundController: NSObject {
  // Foundation defaults are thread-safe; only observer removal uses this outside MainActor.
  nonisolated(unsafe) private let defaults: UserDefaults
  private(set) var study: StudyBackground?
  private(set) var style: PanelBackgroundStyle
  var onChange: ((PanelBackgroundStyle) -> Void)?
  let menu = NSMenu(title: "Panel Background")

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    style = defaults.string(forKey: PanelBackgroundStyle.defaultsKey).flatMap(PanelBackgroundStyle.init(rawValue:))
      ?? .defaultStyle
    study = Self.study(in: defaults)
    super.init()
    for style in PanelBackgroundStyle.allCases {
      let item = menu.addItem(withTitle: style.title, action: #selector(selectStyle(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = style.rawValue
    }
    menu.addItem(.separator())
    for theme in StudyBackground.allCases {
      let item = menu.addItem(withTitle: theme.title, action: #selector(selectStyle(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = theme.rawValue
    }
    updateChecks()
    defaults.addObserver(self, forKeyPath: PanelBackgroundStyle.defaultsKey, options: [.new], context: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged),
                                           name: UserDefaults.didChangeNotification, object: defaults)
  }

  /// Classic Dusk until a background is picked. Any saved pick, plain colours included, stays.
  private static func study(in defaults: UserDefaults) -> StudyBackground? {
    guard let saved = defaults.string(forKey: PanelBackgroundStyle.defaultsKey) else { return .dusk }
    return StudyBackground(rawValue: saved)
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
    let gradient = Self.study(in: defaults)
    guard next != style || gradient != study else { return }
    study = gradient
    style = next
    updateChecks()
    onChange?(style)
  }
  @objc private func selectStyle(_ item: NSMenuItem) {
    guard let raw = item.representedObject as? String, PanelBackgroundStyle(rawValue: raw) != nil || StudyBackground(rawValue: raw) != nil else { return }
    defaults.set(raw, forKey: PanelBackgroundStyle.defaultsKey)
    refresh()
  }
  private func updateChecks() {
    for item in menu.items { item.state = item.representedObject as? String == (study?.rawValue ?? style.rawValue) ? .on : .off }
  }
}

/// The panel chrome's radii; the Library's are its own. The panels' outer corners are the notch
/// shape's curve (`NotchOutline`); `panel` is for the drop card and other free-standing cards.
enum PanelGraphite {
  static let radii = LibraryRadii(panel: 22, row: 8, control: 8, small: 4)
}

/// Rows own their selected look: a neutral rounded fill, like Finder's sidebar, with an outline
/// only under Increase Contrast. Only visible row views are allocated.
final class PanelSelectionRowView: NSTableRowView {
  static let identifier = NSUserInterfaceItemIdentifier("panel-selection-row")
  private let selection = CALayer()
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
    selection.name = "row-selection"
    selection.cornerRadius = PanelGraphite.radii.row
    selection.cornerCurve = .continuous
    selection.backgroundColor = NSColor(PanelBackgroundPalette.selectedFill).cgColor
    selection.borderColor = NSColor(PanelBackgroundPalette.selectedBorder).cgColor
    layer?.insertSublayer(selection, at: 0)
    updateLayer()
  }
  required init?(coder: NSCoder) { nil }
  override func drawSelection(in dirtyRect: NSRect) {}
  override func drawBackground(in dirtyRect: NSRect) {}
  override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    selection.frame = bounds
    CATransaction.commit()
  }
  override func updateLayer() {
    layer?.backgroundColor = NSColor.clear.cgColor
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    selection.isHidden = !isSelected
    selection.borderWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1 : 0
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

/// Optional study backgrounds share the same coordinates on both halves of the Classic panel.
enum StudyBackground: String, CaseIterable {
  case dusk = "Classic Dusk", slate = "Quiet Slate", crimson = "Blue / Crimson"
  case graphite = "Orbit Graphite", aurora = "Notch Aurora"

  /// The raw value is the saved setting, so it keeps the old name.
  var title: String { self == .graphite ? "Soltro Graphite" : rawValue }

  func backdrop(in bounds: CGRect, right: Bool) -> CALayer {
    let root = CALayer()
    root.name = "orbit-study"
    root.frame = bounds
    root.masksToBounds = true
    let offset: CGFloat = right ? -1 : 0
    func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
      NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
              blue: CGFloat(rgb & 255) / 255, alpha: alpha).cgColor
    }
    func linear(_ stops: [Int]) {
      let layer = CAGradientLayer()
      layer.frame = root.bounds
      layer.colors = stops.map { color($0) }
      if stops.count == 3 { layer.locations = [0, 0.48, 1] }
      layer.startPoint = CGPoint(x: offset, y: 0.5)
      layer.endPoint = CGPoint(x: offset + 2, y: 0.5)
      root.addSublayer(layer)
    }
    func glow(_ rgb: Int, _ opacity: CGFloat, x: CGFloat, y: CGFloat, rx: CGFloat, ry: CGFloat) {
      let light = CAGradientLayer()
      light.type = .radial
      light.colors = [color(rgb, opacity), color(rgb, 0)]
      light.startPoint = CGPoint(x: 0.5, y: 0.5)
      light.endPoint = CGPoint(x: 1, y: 1)
      let center = CGPoint(x: (offset + 2 * x) * bounds.width, y: (1 - y) * bounds.height)
      let dx = rx * 2 * bounds.width
      let dy = ry * bounds.height
      light.frame = CGRect(x: center.x - dx, y: center.y - dy, width: 2 * dx, height: 2 * dy)
      root.addSublayer(light)
    }
    switch self {
    case .slate: linear([0x1e2a40, 0x151e30])
    case .crimson: linear([0x1e3cff, 0x6a2bd9, 0xe0193a])
    case .dusk:
      root.backgroundColor = color(0x150f23)
      glow(0x184782, 1, x: 0.95, y: 0.60, rx: 0.766, ry: 0.484)
      glow(0x812944, 1, x: 0.10, y: 0.50, rx: 0.764, ry: 0.424)
    case .graphite:
      linear([0x211e1d, 0x2b2725])
      glow(0x6b594a, 0.26, x: 0.26, y: 0.85, rx: 0.60, ry: 0.85)
      glow(0xff9e3b, 0.46, x: 0.51, y: 1.03, rx: 0.26, ry: 0.55)
    case .aurora:
      linear([0x061226, 0x240e21])
      glow(0xff3d59, 0.8, x: 0.76, y: 0.73, rx: 0.65, ry: 0.90)
      glow(0x05c2d1, 0.82, x: 0.26, y: 0.73, rx: 0.65, ry: 0.90)
      glow(0xffd9a3, 0.94, x: 0.5, y: 0.99, rx: 0.43, ry: 0.90)
    }
    return root
  }
}

extension OrbitPanel {
  func applyStudyBackground(_ study: StudyBackground?, right: Bool) {
    guard let layer = contentView?.layer else { return }
    layer.sublayers?.filter { $0.name == "orbit-study" }.forEach { $0.removeFromSuperlayer() }
    guard let study else { return }
    layer.insertSublayer(study.backdrop(in: layer.bounds, right: right), at: 0)
  }
}
