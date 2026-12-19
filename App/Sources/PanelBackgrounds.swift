import AppKit
import ClipCore
import QuartzCore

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
    // The Library's highlight inset (4 pt in, 2 pt from each neighbour).
    selection.frame = NSRect(x: 4, y: 2, width: max(0, bounds.width - 8), height: max(0, bounds.height - 4))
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
