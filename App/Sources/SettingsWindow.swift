import AppKit
import ApplicationServices
import ClipCore
import KeyboardShortcuts
import UniformTypeIdentifiers

@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate, NSToolbarDelegate {
  private(set) var window: NSWindow?
  private weak var controller: OrbitSettingsViewController?
  private static let toolbarID = NSToolbar.Identifier("OrbitSettingsToolbar")
  private static func itemID(_ tab: OrbitSettingsViewController.Tab) -> NSToolbarItem.Identifier {
    NSToolbarItem.Identifier("orbit.settings.\(tab.title.lowercased())")
  }
  private static func tab(for id: NSToolbarItem.Identifier) -> OrbitSettingsViewController.Tab? {
    OrbitSettingsViewController.Tab.allCases.first { itemID($0) == id }
  }
  private var designObserver: NSObjectProtocol?

  /// With `tab`, an already open window moves to that section too (a new one opens at the last
  /// selected section, which the Library's embedded Settings keeps in step).
  /// Returns the window: its title is the section's name, so nobody can look for it by title.
  @discardableResult
  func show(settings: AppSettings, tab: OrbitSettingsViewController.Tab? = nil) -> NSWindow? {
    prepareWindow(settings: settings)
    if let tab { controller?.select(tab) }
    NSApp.activate()
    window?.makeKeyAndOrderFront(nil)
    return window
  }

  /// Builds the window without ordering it in, so probes can inspect it offscreen.
  func prepareWindow(settings: AppSettings) {
    if designObserver == nil {
      designObserver = NotificationCenter.default.addObserver(
        forName: LibraryDesign.didChangeNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let window = self.window else { return }
          let entry = self.controller?.takeEntryState()
          let size = window.contentLayoutRect.size
          let fresh = self.makeController(settings: settings)
          window.contentViewController = fresh
          LibraryTheme.current.style(window, glassUnderContent: true)
          window.setContentSize(size)
          self.syncToolbar()
          window.layoutIfNeeded() // the first layout builds the fields again
          if let entry { fresh.restore(entry, in: window) }
        }
      }
    }
    LibraryTheme.followDisplayOptions(true, for: self)
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
    LibraryTheme.followSystemAppearance()
    if window == nil {
      let vc = makeController(settings: settings)
      let window = OrbitCueWindow(
        contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered,
        defer: false
      )
      window.title = "Soltro Settings"
      window.contentMinSize = NSSize(width: 540, height: 420)
      window.isReleasedWhenClosed = false
      window.autorecalculatesKeyViewLoop = true
      window.delegate = self
      window.contentViewController = vc
      let toolbar = NSToolbar(identifier: Self.toolbarID)
      toolbar.delegate = self
      toolbar.displayMode = .iconAndLabel
      toolbar.allowsUserCustomization = false
      toolbar.autosavesConfiguration = false
      window.toolbarStyle = .preference
      window.toolbar = toolbar
      LibraryTheme.current.style(window, glassUnderContent: true)
      window.center()
      self.window = window
      syncToolbar()
    }
  }

  private func makeController(settings: AppSettings) -> OrbitSettingsViewController {
    let vc = OrbitSettingsViewController(settings: settings, onRevealFolder: { url in
      if FileManager.default.fileExists(atPath: url.path) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
      } else {
        NSWorkspace.shared.open(url.deletingLastPathComponent())
      }
    })
    vc.usesWindowToolbar = true
    vc.onTabChange = { [weak self] _ in self?.syncToolbar() }
    controller = vc
    return vc
  }

  /// Keeps the toolbar selection and the window title on the current section.
  private func syncToolbar() {
    let tab = OrbitSettingsViewController.lastSelectedTab
    window?.toolbar?.selectedItemIdentifier = Self.itemID(tab)
    window?.title = tab.title
  }

  @objc private func toolbarItemPressed(_ sender: NSToolbarItem) {
    guard let tab = Self.tab(for: sender.itemIdentifier) else { return }
    controller?.select(tab)
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    OrbitSettingsViewController.Tab.allCases.map(Self.itemID)
  }
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.flexibleSpace] + OrbitSettingsViewController.Tab.allCases.map(Self.itemID) + [.flexibleSpace]
  }
  func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    OrbitSettingsViewController.Tab.allCases.map(Self.itemID)
  }
  func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    guard let tab = Self.tab(for: itemIdentifier) else { return nil }
    let item = NSToolbarItem(itemIdentifier: itemIdentifier)
    item.label = tab.title
    item.paletteLabel = tab.title
    item.toolTip = tab.title
    item.image = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: tab.title)
    item.target = self
    item.action = #selector(toolbarItemPressed(_:))
    item.isBordered = true
    return item
  }

  func windowWillClose(_ notification: Notification) {
    if let designObserver { NotificationCenter.default.removeObserver(designObserver) }
    designObserver = nil
    LibraryTheme.followDisplayOptions(false, for: self)
    window?.contentViewController = nil
    window?.contentView = nil
    window = nil
  }
}

/// Reads the Accessibility permission and opens its System Settings pane. Tests replace both.
@MainActor
struct DirectPasteAccess {
  var isTrusted: @MainActor () -> Bool = { AXIsProcessTrusted() }
  var openSettings: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
}

/// Pure AppKit embedded Settings section rendered inside the Orbit Library window (and the
/// standalone `SettingsWindow` fallback). Uses `CALayer`-backed cards and `KeyboardShortcuts.RecorderCocoa`
/// so opening Settings never loads SwiftUI or AttributeGraph into Orbit's memory footprint.
@MainActor
final class OrbitSettingsViewController: NSViewController {
  /// Says why a change to the allowlist isn't made. Probes replace it.
  var showRefusal: (NSAlert) -> Void = { $0.runModal() }
  /// Asks before only the listed apps count, and lets the person pick apps under a title. Probes replace both.
  var askAllowlist: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
  /// Shows a question as a sheet on the window. Probes replace it.
  var askOnSheet: @MainActor (NSAlert, NSWindow) async -> NSApplication.ModalResponse = { await $0.beginSheetModal(for: $1) }
  lazy var pickApps: (String) -> [String] = { [weak self] in self?.runAppPicker(title: $0) ?? [] }

  enum Tab: Int, CaseIterable {
    case general
    case appearance
    case history
    case exports
    case filters

    var title: String {
      switch self {
      case .general: "General"
      case .appearance: "Appearance"
      case .history: "History"
      case .exports: "Exports"
      case .filters: "Filters"
      }
    }

    var symbol: String {
      switch self {
      case .general: "gearshape"
      case .appearance: "circle.lefthalf.filled"
      case .history: "clock.arrow.circlepath"
      case .exports: "folder"
      case .filters: "line.3.horizontal.decrease.circle"
      }
    }
  }

  private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
    var onCommandNumber: ((Int) -> Bool)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      // Not Caps Lock's flag or the keypad's.
      let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
      // A digit sent without its key, as by a tool that types for the person, counts as well.
      if flags == .command, let n = PinShortcuts.number(Int(event.keyCode)) ?? Int(event.commandKey ?? ""), onCommandNumber?(n) == true {
        return true
      }
      return super.performKeyEquivalent(with: event)
    }
  }

  /// True in the standalone window, where an `NSToolbar` replaces the title and the tab bar.
  /// The Library's embedded Settings keeps its own header and tab bar.
  var usesWindowToolbar = false
  var onTabChange: ((Tab) -> Void)?
  /// The embedded page's "Open in Window" button: opens the stand-alone window at this section.
  /// The button is hidden while this is nil, and always in the stand-alone window.
  var onOpenInWindow: ((Tab) -> Void)? { didSet { if isViewLoaded { openInWindowButton.isHidden = !showsOpenInWindow; layoutChrome(animatedPill: false) } } }
  private var showsOpenInWindow: Bool { !usesWindowToolbar && onOpenInWindow != nil }
  /// The last answer to `askWhetherPinsFillBudget`.
  private var pinsFillBudget = false
  private var pinsTask: Task<Void, Never>?
  /// The folder for pictures that Exports names.
  private var shownImageFolder: URL?
  /// macOS's answer, only while the page is built from it.
  private var answeredImageFolder: URL?
  private var imageFolderTask: Task<Void, Never>?
  private var limitsTask: Task<Void, Never>?

  func select(_ tab: Tab) { selectTab(tab) }

  private final class LayerCardView: NSView {
    private let fillColor: NSColor
    private let strokeColor: NSColor
    private let radius: CGFloat
    /// A text field inside shows keyboard focus here, as the Library's search field does.
    var isFocused = false { didSet { if isFocused != oldValue { applyAppearance() } } }

    override var isFlipped: Bool { true }

    /// Set on the section bar: the bar becomes one key view and Left/Right call this with a step
    /// in visual order (already flipped for right-to-left). Space and Return keep the selection.
    var onKeyStep: ((Int) -> Void)?
    override var acceptsFirstResponder: Bool { onKeyStep != nil }
    override var canBecomeKeyView: Bool { onKeyStep != nil }
    override var focusRingMaskBounds: NSRect { onKeyStep == nil ? .zero : KeyboardFocusCue.ringBounds(for: self) }
    override func drawFocusRingMask() {
      NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
    override func keyDown(with event: NSEvent) {
      guard let onKeyStep else { return super.keyDown(with: event) }
      let rtl = userInterfaceLayoutDirection == .rightToLeft
      switch event.keyCode {
      case 123: onKeyStep(rtl ? 1 : -1)
      case 124: onKeyStep(rtl ? -1 : 1)
      case 49, 36, 76: break
      default: super.keyDown(with: event)
      }
    }

    init(fill: NSColor, border: NSColor, cornerRadius: CGFloat = LibraryTokens.radii.panel, topSpecular: Bool = false) {
      self.fillColor = fill
      self.strokeColor = border
      self.radius = cornerRadius
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      applyAppearance()
    }

    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { applyAppearance() }
    override func viewDidChangeEffectiveAppearance() {
      super.viewDidChangeEffectiveAppearance()
      applyAppearance()
    }

    private func applyAppearance() {
      layer?.backgroundColor = fillColor.cgColor
      layer?.borderColor = (isFocused ? LibraryPalette.borderFocus : strokeColor).cgColor
      layer?.borderWidth = isFocused || strokeColor != .clear ? 1 : 0
      layer?.cornerRadius = radius
      layer?.cornerCurve = .continuous
      layer?.masksToBounds = radius > 0
    }
  }

  /// One selectable design in Settings → Appearance: a miniature of the Library in that design's
  /// own colors, its name, and one line. Behaves as a radio button for VoiceOver and the keyboard.
  private final class DesignTileView: NSView {
    let design: LibraryDesign
    var onSelect: (() -> Void)?
    private let isCurrent: Bool
    private let preview = FlippedView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let check = NSImageView()
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
    override func drawFocusRingMask() {
      let r = LibraryTokens.radii.panel
      NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
    }

    init(design: LibraryDesign, isCurrent: Bool) {
      self.design = design
      self.isCurrent = isCurrent
      super.init(frame: .zero)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      buildPreview()
      addSubview(preview)
      nameLabel.stringValue = design.displayName
      nameLabel.font = .systemFont(ofSize: 13, weight: .semibold)
      nameLabel.textColor = LibraryPalette.primaryText
      addSubview(nameLabel)
      summaryLabel.stringValue = design.summary
      summaryLabel.font = .systemFont(ofSize: 11.5)
      summaryLabel.textColor = LibraryPalette.subtleText
      summaryLabel.lineBreakMode = .byTruncatingTail
      addSubview(summaryLabel)
      check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
      check.contentTintColor = LibraryPalette.accent
      check.isHidden = !isCurrent
      addSubview(check)
      applyStyle()
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityLabel() -> String? { "\(design.displayName) design, \(design.summary)" }
    override func accessibilityValue() -> Any? { isCurrent ? 1 : 0 }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }

    override func keyDown(with event: NSEvent) {
      if [49, 36, 76].contains(event.keyCode) { onSelect?() } else { super.keyDown(with: event) }
    }

    /// The miniature: canvas, sidebar rail with a selected row, feed rows and a preview card,
    /// all drawn with plain layers in the tile's own design.
    private func buildPreview() {
      let t = LibraryTheme.make(design, light: design.isNaturallyLight)
      let c = t.colors
      preview.wantsLayer = true
      guard let root = preview.layer else { return }
      root.backgroundColor = c.canvas.cgColor
      if t.isGlass {
        // A stand-in desktop under the tint, so the tile reads as glass.
        root.backgroundColor = NSColor.clear.cgColor
        let wall = CAGradientLayer()
        wall.frame = CGRect(x: 0, y: 0, width: 156, height: 92)
        wall.startPoint = CGPoint(x: 0, y: 0)
        wall.endPoint = CGPoint(x: 1, y: 1)
        wall.colors = [0x16324F, 0x5B4377, 0xC9786A, 0xF0BF86].map {
          NSColor(srgbRed: CGFloat(($0 >> 16) & 0xFF) / 255, green: CGFloat(($0 >> 8) & 0xFF) / 255, blue: CGFloat($0 & 0xFF) / 255, alpha: 1).cgColor
        }
        root.addSublayer(wall)
        let tint = CALayer()
        tint.frame = wall.frame
        tint.backgroundColor = c.canvas.cgColor
        root.addSublayer(tint)
      }
      root.cornerRadius = 6
      root.cornerCurve = .continuous
      root.masksToBounds = true
      root.borderWidth = 1
      root.borderColor = (t.isLight ? NSColor.black.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.08)).cgColor
      func box(_ frame: CGRect, _ color: NSColor, radius: CGFloat = 0) {
        let l = CALayer()
        l.frame = frame
        l.backgroundColor = color.cgColor
        l.cornerRadius = radius
        l.cornerCurve = .continuous
        root.addSublayer(l)
      }
      // Fixed 156 x 92 miniature (scaled by the tile's layout).
      box(CGRect(x: 0, y: 0, width: 40, height: 92), c.sidebar)
      box(CGRect(x: 6, y: 18, width: 28, height: 6), c.sidebarSelectedFill, radius: 2)
      for i in 0..<4 { box(CGRect(x: 8, y: 30 + CGFloat(i) * 9, width: 20, height: 3), c.sidebarText.withAlphaComponent(0.35), radius: 1) }
      box(CGRect(x: 48, y: 8, width: 40, height: 5), c.primaryText.withAlphaComponent(0.85), radius: 1)
      box(CGRect(x: 48, y: 20, width: 46, height: 66), c.surface, radius: t.radii.panel / 3)
      box(CGRect(x: 51, y: 24, width: 40, height: 10),
          t.emphasizesSelection ? .selectedContentBackgroundColor : c.selectedFill, radius: 2)
      for i in 0..<4 {
        let y = 27 + CGFloat(i) * 13
        box(CGRect(x: 53, y: y - 1, width: 5, height: 5), c.accent, radius: 1.5)
        box(CGRect(x: 60, y: y, width: 24 - CGFloat(i % 2) * 8, height: 3),
            c.primaryText.withAlphaComponent(0.55), radius: 1)
      }
      box(CGRect(x: 98, y: 20, width: 52, height: 66), t.previewSurface, radius: t.radii.panel / 3)
      for i in 0..<5 { box(CGRect(x: 103, y: 28 + CGFloat(i) * 7, width: 40 - CGFloat(i % 3) * 7, height: 2.5), c.primaryText.withAlphaComponent(0.45), radius: 1) }
      box(CGRect(x: 103, y: 74, width: 16, height: 6), c.accentFill, radius: 1.5)
      box(CGRect(x: 105, y: 76, width: 12, height: 2), c.accent, radius: 1)
    }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let trackingAreaRef { removeTrackingArea(trackingAreaRef) }
      let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
      trackingAreaRef = area
      addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true; applyStyle() }
    override func mouseExited(with event: NSEvent) { isHovered = false; applyStyle() }
    override func mouseDown(with event: NSEvent) {
      OrbitMotion.animateScale(layer, to: 0.98, duration: OrbitMotion.durationPress)
    }
    override func mouseUp(with event: NSEvent) {
      OrbitMotion.animateScale(layer, to: 1.0, duration: OrbitMotion.durationQuick, timing: OrbitMotion.easeSmoothOut)
      if bounds.contains(convert(event.locationInWindow, from: nil)) { onSelect?() }
    }
    override func updateLayer() { applyStyle() }

    private func applyStyle() {
      layer?.cornerRadius = LibraryTokens.radii.panel
      layer?.cornerCurve = .continuous
      layer?.backgroundColor = (isHovered && !isCurrent ? LibraryPalette.hoverFill : NSColor.clear).cgColor
      layer?.borderWidth = isCurrent ? 2 : 1
      layer?.borderColor = (isCurrent ? LibraryPalette.accent : LibraryPalette.border).cgColor
    }

    override func layout() {
      super.layout()
      let w = bounds.width
      let previewW = w - 16
      preview.frame = NSRect(x: 8, y: 8, width: previewW, height: floor(previewW * 92 / 156))
      preview.layer?.sublayerTransform = CATransform3DMakeScale(previewW / 156, previewW / 156, 1)
      let textY = preview.frame.maxY + 10
      nameLabel.frame = NSRect(x: 10, y: textY, width: w - 40, height: 18)
      check.frame = NSRect(x: w - 26, y: textY + 1, width: 16, height: 16)
      summaryLabel.frame = NSRect(x: 10, y: textY + 19, width: w - 20, height: 16)
    }
  }

  private final class CallbackSwitch: NSSwitch {
    var onToggle: ((Bool) -> Void)?
    init(isOn: Bool, onToggle: @escaping (Bool) -> Void) {
      self.onToggle = onToggle
      super.init(frame: .zero)
      controlSize = .small
      state = isOn ? .on : .off
      target = self
      action = #selector(changed)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func changed() { onToggle?(state == .on) }
  }

  /// A one-of-several choice drawn from the design's own tokens, like the section bar. AppKit's
  /// segmented control draws its selected segment as mid gray under white text in dark designs
  /// (about 3:1), which no palette value reaches.
  private final class PillSegmentedControl: NSView {
    private let track = LayerCardView(fill: LibraryPalette.inputFill, border: LibraryPalette.border, cornerRadius: LibraryTokens.radii.control + 2)
    private let pill = LayerCardView(fill: LibraryPalette.sidebarSelectedFill, border: .clear, cornerRadius: LibraryTokens.radii.control)
    private var buttons: [OrbitPillButton] = []
    private let labels: [String]
    private let onSelect: (Int) -> Void
    private(set) var selectedIndex: Int

    override var isFlipped: Bool { true }

    /// One key view for the whole group, like NSSegmentedControl: Tab reaches it with or without
    /// Full Keyboard Access; arrows move the choice, Space and Return confirm the current one.
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
    override func drawFocusRingMask() {
      let r = LibraryTokens.radii.control + 2
      NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
    }

    /// Moves the choice by `step` in visual order (right-to-left layouts flip Left and Right).
    func step(by step: Int) {
      let next = min(max(selectedIndex + step, 0), labels.count - 1)
      choose(next)
    }

    override func keyDown(with event: NSEvent) {
      let rtl = userInterfaceLayoutDirection == .rightToLeft
      switch event.keyCode {
      case 123: step(by: rtl ? 1 : -1) // Left
      case 124: step(by: rtl ? -1 : 1) // Right
      case 126: step(by: -1) // Up
      case 125: step(by: 1) // Down
      case 49, 36, 76: onSelect(selectedIndex) // Space, Return: confirm
      default: super.keyDown(with: event)
      }
    }

    init(labels: [String], selected: Int, onSelect: @escaping (Int) -> Void) {
      self.labels = labels
      self.selectedIndex = selected
      self.onSelect = onSelect
      super.init(frame: .zero)
      addSubview(track)
      track.addSubview(pill)
      for (index, label) in labels.enumerated() {
        let button = OrbitPillButton(
          title: label, fontSize: 12.5, weight: .medium, textColor: LibraryPalette.subtleText, fill: .clear,
          hoverFill: LibraryPalette.hoverFill, border: .clear, hoverBorder: .clear,
          cornerRadius: LibraryTokens.radii.control, horizontalPadding: 12)
        button.onPress = { [weak self] in self?.choose(index) }
        button.ownedByKeyGroup = true
        track.addSubview(button)
        buttons.append(button)
      }
      setAccessibilityElement(true)
      setAccessibilityRole(.radioGroup)
      applySelection()
      fitToContent()
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
      super.layout()
      fitToContent() // follows a change of layout direction
    }

    func fitToContent() {
      var x: CGFloat = 3
      var frames: [NSRect] = []
      for button in buttons {
        let width = ceil(button.fittingWidth)
        frames.append(NSRect(x: x, y: 3, width: width, height: 22))
        x += width + 2
      }
      let total = x + 1
      let rtl = userInterfaceLayoutDirection == .rightToLeft
      for (index, button) in buttons.enumerated() {
        var frame = frames[index]
        if rtl { frame.origin.x = total - frame.maxX } // first option at the trailing edge
        button.frame = frame
        if index == selectedIndex { pill.frame = frame }
      }
      frame.size = NSSize(width: total, height: 28)
      track.frame = bounds
    }

    override nonisolated func accessibilityValue() -> Any? {
      onMainThread(nil as String?) { labels.indices.contains(selectedIndex) ? labels[selectedIndex] : nil }
    }

    private func choose(_ index: Int) {
      guard index != selectedIndex else { return }
      selectedIndex = index
      applySelection()
      fitToContent()
      NSAccessibility.post(element: self, notification: .valueChanged)
      onSelect(index)
    }

    private func applySelection() {
      for (index, button) in buttons.enumerated() {
        let active = index == selectedIndex
        button.setTitleText(labels[index], textColor: active ? LibraryPalette.primaryText : LibraryPalette.subtleText, weight: active ? .semibold : .medium)
        button.setColors(fill: .clear, hoverFill: active ? .clear : LibraryPalette.hoverFill, border: .clear, hoverBorder: .clear)
        button.accessibilitySelection = active
      }
    }
  }

  private final class NumericField: NSTextField, NSTextFieldDelegate {
    var onCommit: ((Int) -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    /// What was typed isn't a whole number, so the field shows this one again.
    var onUnreadable: ((Int) -> Void)?
    /// The saved limit, for a number that deletes clips when it goes down.
    var savedLimit: (() -> Int)?
    /// Set while Orbit quits: a lower limit may be half typed, and the next start would delete by it.
    var isQuitting = false
    private(set) var committed: Int
    override func becomeFirstResponder() -> Bool {
      let ok = super.becomeFirstResponder()
      if ok { onFocusChange?(true) }
      return ok
    }
    init(value: Int, onCommit: @escaping (Int) -> Void) {
      self.onCommit = onCommit
      self.committed = value
      super.init(frame: .zero)
      stringValue = "\(value)"
      isBordered = false
      drawsBackground = false
      focusRingType = .none
      font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
      textColor = LibraryPalette.primaryText
      alignment = .right
      delegate = self
    }
    required init?(coder: NSCoder) { nil }
    func controlTextDidEndEditing(_ obj: Notification) {
      onFocusChange?(false)
      let read = Self.whole(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
      guard let v = read, v != committed, !(isQuitting && v < (savedLimit?() ?? .min)) else {
        stringValue = "\(committed)"
        if read == nil { onUnreadable?(committed) }
        return
      }
      committed = v
      onCommit?(v)
    }
    /// "5,000" or "5.000", as the Mac's region writes it, and the digits of any script.
    private static func whole(_ text: String) -> Int? {
      let reader = NumberFormatter()
      reader.numberStyle = .decimal
      reader.allowsFloats = false // or "5.000" is 5 where a dot starts the decimals
      return Int(text) ?? reader.number(from: text).flatMap { Int(exactly: $0) }
    }
  }

  /// Quit with a number still being typed: it counts, unless it would delete clips. 5 may be the start of 5000.
  static func takeTypedNumber() {
    for window in NSApp.windows {
      guard let field = (window.firstResponder as? NSTextView)?.delegate as? NumericField else { continue }
      field.isQuitting = true
      window.makeFirstResponder(nil)
      field.isQuitting = false
    }
  }

  private final class InputTextField: NSTextField, NSTextFieldDelegate {
    var onSubmit: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool {
      let ok = super.becomeFirstResponder()
      if ok { onFocusChange?(true) }
      return ok
    }
    func controlTextDidEndEditing(_ obj: Notification) { onFocusChange?(false) }
    init(placeholder: String, onSubmit: @escaping () -> Void) {
      self.onSubmit = onSubmit
      super.init(frame: .zero)
      placeholderString = placeholder
      isBordered = false
      drawsBackground = false
      focusRingType = .none
      font = .code(12.5, .regular)
      textColor = LibraryPalette.primaryText
      delegate = self
    }
    required init?(coder: NSCoder) { nil }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
      if commandSelector == #selector(NSResponder.insertNewline(_:)) {
        onSubmit?()
        return true
      }
      return false
    }
  }

  private let settings: AppSettings
  private let onRevealFolder: (URL) -> Void
  /// Kept across a live design switch, which rebuilds this view controller.
  static var lastSelectedTab: Tab = .general
  private var selectedTab: Tab = OrbitSettingsViewController.lastSelectedTab {
    didSet { Self.lastSelectedTab = selectedTab }
  }

  private let titleLabel = NSTextField(labelWithString: "Settings")
  private let subtitleLabel = NSTextField(labelWithString: "Changes apply right away")
  /// Frosted, embedded page only: the title and subtitle sit on a plate in the Settings card
  /// layer, so their text meets the same contrast as the cards instead of riding on the bare tint.
  private let headerPlate = LayerCardView(fill: LibraryPalette.settingsCard, border: LibraryPalette.border, cornerRadius: LibraryTokens.radii.control + 2)
  private let tabBar = LayerCardView(fill: LibraryPalette.settingsCard, border: LibraryPalette.border, cornerRadius: LibraryTokens.radii.control + 2)
  private let tabActivePill = LayerCardView(fill: LibraryPalette.sidebarSelectedFill, border: .clear, cornerRadius: LibraryTokens.radii.control)
  private var tabButtons: [Tab: OrbitPillButton] = [:]
  /// Frosted only: the bar's own blur of the desktop under its translucent card fill, so the bar
  /// reads as a separate glass layer above the page. Absent in every other design, and in
  /// Frosted's opaque fallback (Reduce Transparency, Increase Contrast).
  private let tabGlass = NSVisualEffectView()
  private let openInWindowButton = OrbitPillButton(
    title: "Open in Window",
    symbol: "arrow.up.forward.app",
    fontSize: 12.5,
    weight: .medium,
    textColor: LibraryPalette.subtleText,
    fill: .clear,
    hoverFill: LibraryPalette.hoverFill,
    border: .clear,
    hoverBorder: .clear,
    cornerRadius: LibraryTokens.radii.control,
    iconSize: 12.5,
    horizontalPadding: 14
  )
  private var hasPositionedTabPill = false
  private var lastRenderedContentWidth: CGFloat = 0
  private let scrollView = NSScrollView()
  private let documentView = FlippedView()

  private let directPaste: DirectPasteAccess
  private let t3Code: T3CodeSetup
  private weak var t3CodeRow: NSView?
  private lazy var agentConnect = AgentConnect.connection.map { AgentConnect($0) { [weak self] in self?.rebuildTabContent() } }
  private weak var directPasteStatusLabel: NSTextField?
  private weak var captureStatusLabel: NSTextField?
  private weak var capturePauseButton: NSPopUpButton?
  private weak var ignoreNextCopyButton: NSButton?
  private static let recorderLabel = "Open history shortcut", collectLabel = "Collect shortcut"

  init(
    settings: AppSettings,
    onRevealFolder: @escaping (URL) -> Void,
    directPaste: DirectPasteAccess = DirectPasteAccess(),
    t3Code: T3CodeSetup = .shared
  ) {
    self.settings = settings
    self.onRevealFolder = onRevealFolder
    self.directPaste = directPaste
    self.t3Code = t3Code
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { nil }

  override func loadView() {
    let root = FlippedView(frame: NSRect(x: 0, y: 0, width: 820, height: 640))
    // ⌘1…⌘5 pick a section here and in the toolbar window; the Library's page answers only while
    // Settings is the section shown.
    root.onCommandNumber = { [weak self] n in
      guard let self, !self.view.isHidden, let tab = Tab(rawValue: n - 1) else { return false }
      self.selectTab(tab)
      return true
    }
    root.wantsLayer = true
    root.layerContentsRedrawPolicy = .never
    view = root

    if LibraryTheme.current.design == .frosted && !usesWindowToolbar { root.addSubview(headerPlate) }
    let palette = StudyPalette.current()
    LibraryFrame.heading(titleLabel, "Settings", palette.ink)
    root.addSubview(titleLabel)

    Study.set(subtitleLabel, "Changes apply right away", 12, 400, palette.muted)
    root.addSubview(subtitleLabel)

    if LibraryTheme.current.isGlass {
      tabGlass.material = .hudWindow
      tabGlass.blendingMode = .behindWindow
      tabGlass.state = .active
      tabGlass.wantsLayer = true
      tabGlass.layer?.cornerRadius = LibraryTokens.radii.control + 2
      tabGlass.layer?.cornerCurve = .continuous
      tabGlass.layer?.masksToBounds = true
      root.addSubview(tabGlass)
    }
    root.addSubview(tabBar)
    tabBar.setAccessibilityElement(true)
    tabBar.setAccessibilityRole(.tabGroup)
    tabBar.setAccessibilityLabel("Settings sections")
    tabBar.addSubview(tabActivePill)
    for tab in Tab.allCases {
      let btn = OrbitPillButton(
        title: tab.title,
        symbol: tab.symbol,
        fontSize: 12.5,
        weight: .medium,
        textColor: LibraryPalette.subtleText,
        fill: .clear,
        hoverFill: LibraryPalette.hoverFill,
        border: .clear,
        hoverBorder: .clear,
        cornerRadius: LibraryTokens.radii.control,
        iconSize: 12.5,
        horizontalPadding: 14
      )
      btn.onPress = { [weak self] in self?.selectTab(tab) }
      btn.ownedByKeyGroup = true
      tabBar.addSubview(btn)
      tabButtons[tab] = btn
    }
    openInWindowButton.toolTip = "Open these settings in their own window"
    openInWindowButton.onPress = { [weak self] in
      guard let self else { return }
      self.onOpenInWindow?(self.selectedTab)
    }
    openInWindowButton.isHidden = !showsOpenInWindow
    tabBar.addSubview(openInWindowButton)
    tabBar.onKeyStep = { [weak self] step in
      guard let self, let next = Tab(rawValue: self.selectedTab.rawValue + step) else { return }
      self.selectTab(next)
    }

    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true
    scrollView.borderType = .noBorder
    LibraryTokens.styleOverlayScroller(scrollView)
    documentView.wantsLayer = true
    scrollView.documentView = documentView
    root.addSubview(scrollView)

    NotificationCenter.default.addObserver(
      self, selector: #selector(appDidBecomeActive(_:)),
      name: NSApplication.didBecomeActiveNotification, object: nil
    )
    NotificationCenter.default.addObserver(
      self, selector: #selector(captureStatusDidChange(_:)),
      name: AppSettings.captureStatusDidChange, object: nil
    )
    NotificationCenter.default.addObserver(
      self, selector: #selector(t3CodeDidChange(_:)),
      name: T3CodeSetup.didChange, object: t3Code
    )
    if usesWindowToolbar {
      titleLabel.isHidden = true
      subtitleLabel.isHidden = true
      tabBar.isHidden = true
      tabGlass.isHidden = true
    }
    refresh()
  }

  @objc private func appDidBecomeActive(_ notification: Notification) {
    let previousLogin = settings.values.launchAtLogin
    let previousNotice = settings.loginNotice
    settings.refreshLoginPreference()
    if selectedTab == .general,
       settings.values.launchAtLogin != previousLogin || settings.loginNotice != previousNotice {
      rebuildTabContent(keepingFocus: false)
    }
    refreshDirectPasteStatus()
    refreshCaptureStatus()
    if selectedTab == .general { t3Code.refresh() }
  }

  /// Fills only its own row, so a shortcut being recorded or a number being typed survives.
  @objc private func t3CodeDidChange(_ notification: Notification) {
    if let t3CodeRow { fillT3CodeRow(t3CodeRow) }
  }

  @objc private func captureStatusDidChange(_ notification: Notification) {
    guard let source = notification.object as? AppSettings, source === settings else { return }
    refreshCaptureStatus()
  }

  func refreshCaptureStatus() {
    let controller = settings.capturePause
    let status: String
    switch controller?.state {
    case .active?: status = "Capture active"
    case .pausedIndefinitely?: status = "Paused until resumed"
    case .pausedUntil(let end)?:
      status = "Paused until " + DateFormatter.localizedString(from: end, dateStyle: .none, timeStyle: .short)
    case nil: status = "Capture unavailable"
    }
    captureStatusLabel?.stringValue = status
    captureStatusLabel?.setAccessibilityValue(status)
    capturePauseButton?.isEnabled = controller != nil
    capturePauseButton?.selectItem(at: 0)
    ignoreNextCopyButton?.isEnabled = controller != nil
    let ignoring = controller?.isIgnoringNextCopy == true
    ignoreNextCopyButton?.state = ignoring ? .on : .off
    ignoreNextCopyButton?.setAccessibilityValue(NSNumber(value: ignoring))
  }

  @objc private func changeCapturePause(_ sender: NSPopUpButton) {
    guard let controller = settings.capturePause,
      let value = sender.selectedItem?.representedObject as? String else { return }
    if value == "resume" { controller.resume() }
    else if let duration = PauseDuration(rawValue: value) { controller.pause(duration) }
    settings.notifyCaptureStatus()
    refreshCaptureStatus()
  }

  @objc private func changeIgnoreNextCopy(_ sender: NSButton) {
    guard let controller = settings.capturePause else { return }
    controller.setIgnoreNextCopy(sender.state == .on)
    settings.notifyCaptureStatus()
    refreshCaptureStatus()
  }

  /// Updates only the status label, so a shortcut being recorded or a number being typed survives.
  func refreshDirectPasteStatus() {
    guard selectedTab == .general, let label = directPasteStatusLabel else { return }
    setDirectPasteStatus(label, trusted: directPaste.isTrusted())
  }

  private func directPasteStatusText(trusted: Bool) -> String {
    trusted ? "On. Soltro pastes for you." : "Off. Soltro copies, and you press ⌘V."
  }

  private func setDirectPasteStatus(_ label: NSTextField, trusted: Bool) {
    label.stringValue = directPasteStatusText(trusted: trusted)
    label.setAccessibilityLabel("Accessibility permission: " + label.stringValue)
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    layoutChrome(animatedPill: false)
    let contentWidth = min(max(320, scrollView.bounds.width - 14), 760)
    if abs(contentWidth - lastRenderedContentWidth) > 1 {
      rebuildTabContent(keepingFocus: false)
    }
  }

  /// What the page was built from, as far as it can change while another section is open.
  private struct Shown: Equatable {
    let tab: Tab, values: AppSettings.Values, rules: [String: RegexRuleStatus], notices: [String?], switches: [Bool]
  }
  private var shown: Shown?
  private func current() -> Shown {
    let hub = OrbitWorkspace.shared
    return Shown(tab: selectedTab, values: settings.values, rules: settings.regexStatuses,
                 notices: [settings.loginNotice, settings.shortcutNotice, settings.collectShortcutNotice, settings.storageNotice,
                           t3Code.note.map { "\($0)" }],
                 switches: [settings.hoverOnNotchedDisplay, settings.hoverOnUnnotchedDisplay, t3Code.isOn, hub.showsRunningAgents,
                            hub.showsAgentProjects, hub.agentPrivacy, hub.showsSystemPage, pinsFillBudget])
  }
  private var visit = 0
  private var agentFolders: [String]?

  /// The section opens again. The page is still built, so it shows at once. macOS and the store are
  /// asked after the first frame, and the cards are built again only if something changed.
  func reopen() {
    guard shown != nil, selectedTab != .appearance else { return refresh() }
    visit += 1
    let now = visit
    if shown != current() { rebuildTabContent() }
    refreshCaptureStatus()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
      guard let self, visit == now, !view.isHidden else { return }
      settings.refreshRuleStatuses()
      settings.refreshLoginPreference()
      if shown != current() || selectedTab == .general && agentFolders != agentConnect?.folders { rebuildTabContent() }
      else if selectedTab == .history { askWhetherPinsFillBudget() } // building the page asks too
      else if selectedTab == .exports, settings.values.imageExportDirectory == nil { askForImageFolder() }
      refreshDirectPasteStatus()
      if selectedTab == .general { t3Code.refresh() }
    }
  }

  func refresh() {
    settings.refreshRuleStatuses()
    settings.refreshLoginPreference()
    updateTabStyles()
    layoutChrome(animatedPill: false)
    rebuildTabContent()
    if selectedTab == .general { t3Code.refresh() }
  }

  private func selectTab(_ tab: Tab) {
    guard selectedTab != tab else { return }
    let direction: CGFloat = tab.rawValue > selectedTab.rawValue ? 10 : -10
    selectedTab = tab
    onTabChange?(tab)
    updateTabStyles()
    layoutChrome(animatedPill: true)
    rebuildTabContent()
    OrbitMotion.animateEntrance(
      documentView.layer,
      fromOffsetX: direction,
      fromOpacity: 0,
      duration: 0.20,
      timing: OrbitMotion.easeSmoothOut
    )
  }

  private func updateTabStyles() {
    for tab in Tab.allCases {
      guard let btn = tabButtons[tab] else { continue }
      let active = tab == selectedTab
      btn.setTitleText(
        tab.title,
        symbol: tab.symbol,
        textColor: active ? LibraryPalette.primaryText : LibraryPalette.subtleText,
        weight: active ? .semibold : .medium
      )
      btn.setColors(
        fill: .clear,
        hoverFill: active ? .clear : LibraryPalette.hoverFill,
        border: .clear,
        hoverBorder: .clear
      )
      btn.accessibilitySelection = active
    }
  }

  private func layoutChrome(animatedPill: Bool) {
    let w = max(320, view.bounds.width)
    let h = max(240, view.bounds.height)
    // At the same height as the other pages' heading, note and filters.
    let left = LibraryFrame.headingX - LibraryFrame.margin, top = LibraryFrame.settingsTop
    Study.place(titleLabel, x: left, midY: LibraryFrame.headingY - top, width: w)
    Study.place(subtitleLabel, x: left, midY: LibraryFrame.noteY - top, width: w)
    if headerPlate.superview != nil {
      let textW = max(ceil(titleLabel.attributedStringValue.size().width), ceil(subtitleLabel.attributedStringValue.size().width))
      headerPlate.frame = NSRect(x: -12, y: -8, width: min(w + 12, textW + 36), height: 62)
    }

    if usesWindowToolbar {
      scrollView.frame = NSRect(x: 0, y: 8, width: w, height: max(0, h - 8))
      return
    }
    let tabBarY = LibraryFrame.filterY - top
    let tabBarH: CGFloat = 36
    // In a narrow page every button gives up the same part of its side margins, so none touch.
    let widths = Tab.allCases.compactMap { tabButtons[$0] }.map { max(88, ceil($0.fittingWidth)) }
    let openW = showsOpenInWindow ? ceil(openInWindowButton.fittingWidth) + 12 : 0
    let missing = widths.reduce(4) { $0 + $1 + 4 } + openW - w
    let squeeze = min(16, max(0, ceil(missing / CGFloat(widths.count + (showsOpenInWindow ? 1 : 0)))))
    var tx: CGFloat = 4
    var activeFrame: NSRect = .zero
    var tabFrames: [(OrbitPillButton, NSRect)] = []
    for tab in Tab.allCases {
      guard let btn = tabButtons[tab] else { continue }
      let bw = max(88, ceil(btn.fittingWidth)) - squeeze
      let frame = NSRect(x: tx, y: 4, width: bw, height: 28)
      tabFrames.append((btn, frame))
      if tab == selectedTab { activeFrame = frame }
      tx += bw + 4
    }
    // The bar spans the cards' width; "Open in Window" sits at its trailing edge.
    var barW = min(w, tx)
    if showsOpenInWindow {
      let bw = ceil(openInWindowButton.fittingWidth) - squeeze
      barW = min(w, max(min(max(320, w - 14), 760), tx + bw + 4))
      openInWindowButton.frame = NSRect(x: barW - bw - 4, y: 4, width: bw, height: 28)
    }
    // Right-to-left: the first tab sits at the trailing (right) edge and "Open in Window" at the leading one.
    let rtl = view.userInterfaceLayoutDirection == .rightToLeft
    func placed(_ r: NSRect) -> NSRect {
      var r = r
      if rtl { r.origin.x = barW - r.maxX }
      return r
    }
    for (btn, frame) in tabFrames { btn.frame = placed(frame) }
    activeFrame = placed(activeFrame)
    if showsOpenInWindow { openInWindowButton.frame = placed(openInWindowButton.frame) }
    tabBar.frame = NSRect(x: 0, y: tabBarY, width: barW, height: tabBarH)
    tabGlass.frame = tabBar.frame

    if animatedPill && hasPositionedTabPill && !OrbitMotion.reduceMotion {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = OrbitMotion.durationFast
        ctx.timingFunction = OrbitMotion.easeSmoothOut
        tabActivePill.animator().frame = activeFrame
      }
    } else {
      tabActivePill.frame = activeFrame
      hasPositionedTabPill = true
    }

    let scrollY = tabBarY + tabBarH + 16
    scrollView.frame = NSRect(x: 0, y: scrollY, width: w, height: max(0, h - scrollY))
  }

  /// With `keepingFocus`, for a change made on this page, focus stays in the text field that has it.
  private func rebuildTabContent(keepingFocus: Bool = true) {
    // Focus on the shortcut recorder means it is recording, and it reports a new shortcut before it
    // lets go of focus. Giving focus to its replacement would start recording again.
    let focusedLabel = keepingFocus ? focusedControlLabel().flatMap { [Self.recorderLabel, Self.collectLabel].contains($0) ? nil : $0 } : nil
    documentView.subviews.forEach { $0.removeFromSuperview() }
    defer {
      shown = current()
      if selectedTab == .general { agentFolders = agentConnect?.folders }
    }
    let contentWidth = min(max(320, scrollView.bounds.width - 14), 760)
    lastRenderedContentWidth = contentWidth
    var y: CGFloat = 0

    func addCard(title: String, subtitle: String, rows: [NSView]) {
      let card = LayerCardView(fill: LibraryPalette.settingsCard, border: LibraryPalette.border)
      let pad: CGFloat = 16
      let innerW = contentWidth - pad * 2
      var cy: CGFloat = pad

      let heading = NSTextField(labelWithString: title)
      heading.font = .systemFont(ofSize: 13, weight: .semibold)
      heading.textColor = LibraryPalette.primaryText
      heading.frame = NSRect(x: pad, y: cy, width: innerW, height: 18)
      card.addSubview(heading)
      cy += 20

      let sub = wrappedLabel(subtitle, size: 11.5, color: LibraryPalette.subtleText, width: innerW)
      sub.frame = NSRect(x: pad, y: cy, width: innerW, height: max(16, sub.frame.height))
      card.addSubview(sub)
      cy += sub.frame.height + 8

      for (index, row) in rows.enumerated() {
        row.frame = NSRect(x: pad, y: cy, width: innerW, height: row.frame.height)
        card.addSubview(row)
        cy += row.frame.height
        if index + 1 < rows.count {
          cy += 8
          let line = makeHairline()
          line.frame = NSRect(x: pad, y: cy, width: innerW, height: 1)
          card.addSubview(line)
          cy += 9
        }
      }
      cy += pad
      card.frame = NSRect(x: 0, y: y, width: contentWidth, height: cy)
      documentView.addSubview(card)
      y += cy + 12
    }

    let innerW = contentWidth - 36
    switch selectedTab {
    case .general:
      var kbRows: [NSView] = []
      // Host RecorderCocoa inside a standard non-flipped wrapper with Auto Layout so
      // NSSearchFieldCell renders the recorded key glyphs cleanly without overlap.
      func addRecorder(_ title: String, _ label: String, for name: KeyboardShortcuts.Name, notice: String?,
                       _ recorded: @escaping (KeyboardShortcuts.Shortcut?) -> Void) {
        let recorderHost = NSView(frame: NSRect(x: 0, y: 0, width: 164, height: 26))
        let recorder = KeyboardShortcuts.RecorderCocoa(for: name) { [weak self] shortcut in
          recorded(shortcut)
          self?.rebuildTabContent()
        }
        recorder.setAccessibilityLabel(label)
        recorder.translatesAutoresizingMaskIntoConstraints = false
        recorderHost.addSubview(recorder)
        NSLayoutConstraint.activate([
          recorder.leadingAnchor.constraint(equalTo: recorderHost.leadingAnchor),
          recorder.trailingAnchor.constraint(equalTo: recorderHost.trailingAnchor),
          recorder.centerYAnchor.constraint(equalTo: recorderHost.centerYAnchor),
        ])
        kbRows.append(makeControlRow(title: title, control: recorderHost, width: innerW))
        if let notice { kbRows.append(makeNoticeRow(notice, width: innerW)) }
      }
      addRecorder("Open history", Self.recorderLabel, for: settings.shortcutName, notice: settings.shortcutNotice) { [weak settings] in
        settings?.handleRecordedShortcut($0)
      }
      addRecorder("Collect copies into the queue", Self.collectLabel, for: Hotkey.collect, notice: settings.collectShortcutNotice) { [weak settings] in
        settings?.handleCollectShortcut($0)
      }
      kbRows.append(makeToggleRow("Paste as plain text by default", isOn: settings.values.plainTextDefault, width: innerW) { [weak self] on in
        self?.settings.values.plainTextDefault = on
      })
      addCard(title: "Keyboard", subtitle: "Global shortcut and default paste formatting", rows: kbRows)

      addCard(title: "Direct Paste", subtitle: "Optional. Soltro can press ⌘V for you.", rows: [
        makeTextRow("Soltro uses the Accessibility permission to press ⌘V for you, to check your keys for ⌘V while Paste with ⌘V is on, to zoom an open preview with the trackpad, and to bring an agent’s app to the front. That is all it uses the permission for. Capture, history and search work without it.", width: innerW),
        makeTextRow("Without it, press Return or click a clip to copy it, then press ⌘V yourself.", width: innerW),
        makeDirectPasteStatusRow(width: innerW),
      ])

      let workspace = OrbitWorkspace.shared
      addCard(title: "Notch Hover", subtitle: "Open the notch panels by resting the pointer at the top edge", rows: [
        makeToggleRow("Open on hover on displays with a notch", isOn: settings.hoverOnNotchedDisplay, width: innerW) { [weak self] on in
          self?.settings.hoverOnNotchedDisplay = on
        },
        makeToggleRow("Open on hover on displays without a notch", isOn: settings.hoverOnUnnotchedDisplay, width: innerW) { [weak self] on in
          self?.settings.hoverOnUnnotchedDisplay = on
        },
        makeNumberRow("Hover dwell (ms)", value: settings.values.hoverDwellMilliseconds, width: innerW) { [weak self] val in
          self?.settings.values.hoverDwellMilliseconds = val
          self?.rebuildTabContent()
        },
        makeToggleRow("System page in the notch", isOn: workspace.showsSystemPage, width: innerW) { on in
          workspace.showsSystemPage = on
        },
        makeTextRow("Shows CPU, GPU, RAM with the three apps that use most of it, and disks. Measures only while the page is open.", width: innerW),
      ])

      var agentRows: [NSView] = [
        makeToggleRow("Show running agents automatically", isOn: workspace.showsRunningAgents, width: innerW) { on in
          workspace.showsRunningAgents = on
        },
        makeToggleRow("Show T3 Code threads", isOn: t3Code.isOn, width: innerW) { [weak self] on in
          self?.t3Code.isOn = on
          self?.rebuildTabContent()
        },
      ]
      if t3Code.isOn { agentRows += T3CodeSetup.explanation.map { makeTextRow($0, width: innerW) } }
      if t3Code.note != nil { agentRows.append(makeT3CodeRow(width: innerW)) }
      if let agentConnect {
        agentRows += agentConnect.rows(width: innerW, line: { self.makeControlRow(title: $0, control: $1, width: innerW) },
                                       text: { self.makeTextRow($0, width: innerW) })
      }
      agentRows.append(makeToggleRow("Show project folder names", isOn: workspace.showsAgentProjects, width: innerW) { on in
        workspace.showsAgentProjects = on
      })
      agentRows.append(makeToggleRow("Privacy mode", isOn: workspace.agentPrivacy, width: innerW) { on in
        workspace.agentPrivacy = on
      })
      agentRows.append(makeTextRow("Hides the titles, folders, commands and activity of your sessions. In a permission request, the detail stays covered until you click Show.", width: innerW))
      addCard(title: "Agents", subtitle: "Find supported agents running locally on this Mac", rows: agentRows)

      var startupRows: [NSView] = [
        makeToggleRow("Launch at login", isOn: settings.values.launchAtLogin, width: innerW) { [weak self] on in
          self?.settings.setLaunchAtLogin(on)
          self?.rebuildTabContent()
        },
      ]
      if let notice = settings.loginNotice {
        startupRows.append(makeNoticeRow(notice, width: innerW))
      }
      startupRows.append(makeToggleRow("Keep in Dock", isOn: settings.values.keepInDock, width: innerW) { [weak self] on in
        self?.settings.values.keepInDock = on
      })
      addCard(title: "Startup", subtitle: "Open Soltro when you sign in, and keep its icon in the Dock when the Library is closed", rows: startupRows)

    case .appearance:
      let tileGap: CGFloat = 12
      let designs = LibraryDesign.allCases
      // All tiles in a row only when each keeps room for its one-line summary.
      let columns = innerW >= CGFloat(designs.count) * 128 ? designs.count : 3
      let rows = (designs.count + columns - 1) / columns
      let tileW = floor((innerW - tileGap * CGFloat(columns - 1)) / CGFloat(columns))
      let tileH = floor((tileW - 16) * 92 / 156) + 8 + 10 + 44
      let tiles = FlippedView(frame: NSRect(x: 0, y: 0, width: innerW, height: CGFloat(rows) * tileH + CGFloat(rows - 1) * tileGap))
      let current = LibraryTheme.current.design
      // A named group for VoiceOver only: it takes no focus and no keys, each tile is its own stop.
      tiles.setAccessibilityElement(true)
      tiles.setAccessibilityRole(.radioGroup)
      tiles.setAccessibilityLabel("Design")
      tiles.setAccessibilityValue(current.displayName)
      for (index, design) in designs.enumerated() {
        let tile = DesignTileView(design: design, isCurrent: design == current)
        tile.frame = NSRect(x: CGFloat(index % columns) * (tileW + tileGap), y: CGFloat(index / columns) * (tileH + tileGap), width: tileW, height: tileH)
        tile.onSelect = { LibraryTheme.select(design) }
        tiles.addSubview(tile)
      }
      let matchRow = makeToggleRow("Match system light and dark", isOn: LibraryDesign.matchesSystem(), width: innerW) { on in
        LibraryTheme.setMatchesSystem(on)
      }
      let pairsRow = makeTextRow("Paper always stays light. The others follow macOS: Graphite turns into Paper in light mode, and Slate, Harbor, Frosted and macOS use their own light and dark versions.", width: innerW)
      addCard(title: "Design", subtitle: "How the Library and Settings look. Switches right away.", rows: [tiles, matchRow, pairsRow])

      addCard(title: "Soltro Icon", subtitle: "Changes the Dock, About and the Library. Finder always shows Dusk.", rows: [
        LogoColourPicker(width: innerW),
        makeToggleRow("Colour in the menu bar", isOn: LogoColour.showsInMenuBar, width: innerW) { on in
          LogoColour.showsInMenuBar = on
        },
      ])

      let modes = HoverPreviewMode.allCases
      let picker = PillSegmentedControl(labels: modes.map(\.title), selected: modes.firstIndex(of: .current) ?? 1) { index in
        HoverPreviewMode.current = modes[index]
      }
      picker.setAccessibilityLabel("Hover preview")
      addCard(
        title: "Hover Preview",
        subtitle: "Gentle previews a clip after the pointer rests on it and ignores rows crossed on the way to the preview",
        rows: [makeControlRow(title: "Preview on hover", control: picker, width: innerW)]
      )

      addCard(title: "Agents", subtitle: "How the Agents pages and the closed notch look. The preview uses sample numbers.",
              rows: [AgentLookSettings(hub: .shared, width: contentWidth - 32)])

    case .history:
      var limitRows: [NSView] = [
        makeNumberRow("Clips to keep, without pinned (100 to 100,000)", value: settings.values.historyLimit, width: innerW, savedLimit: { [settings] in settings.values.historyLimit }) { [weak self] val in
          self?.settings.values.historyLimit = val
          self?.rebuildTabContent()
        },
        makeNumberRow("Space on disk in MB (100 or more)", value: settings.values.diskBudgetMB, width: innerW, savedLimit: { [settings] in settings.values.diskBudgetMB }) { [weak self] val in
          self?.settings.values.diskBudgetMB = val
          self?.rebuildTabContent()
        },
        makeToggleRow("Expire older unpinned items", isOn: settings.values.expireAfterDays != nil, width: innerW) { [weak self] on in
          guard on else {
            self?.settings.values.expireAfterDays = nil
            self?.rebuildTabContent()
            return
          }
          self?.askForExpiry()
        },
      ]
      if let days = settings.values.expireAfterDays {
        limitRows.append(makeNumberRow("Keep items for (days)", value: days, width: innerW, savedLimit: { [settings] in settings.values.expireAfterDays ?? .max }) { [weak self] val in
          self?.settings.values.expireAfterDays = val
          self?.rebuildTabContent()
        })
      }
      if pinsFillBudget {
        limitRows.append(makeNoticeRow("Pinned clips fill the allowed space on disk. They always stay, and other clips get a tenth of that space beside them. To keep more, allow more space or unpin clips.", width: innerW))
      }
      askWhetherPinsFillBudget()
      if settings.values.limitsOnHold {
        limitRows.insert(makeWarningRow("Soltro couldn’t read its saved settings. No limit deletes clips until you check the limits below and choose Use These Limits. Check the app list in Filters too.", width: innerW), at: 0)
        let use = OrbitPillButton(title: "Use These Limits", fontSize: 12, weight: .medium, cornerRadius: LibraryTokens.radii.control)
        use.frame.size = NSSize(width: 130, height: 26)
        use.clickKeepsFocus = true
        use.onPress = { [weak self] in self?.useLimits() }
        limitRows.append(makeControlRow(title: "", control: use, width: innerW))
      }
      addCard(title: "Retention Limits", subtitle: "Pinned clips always stay. Clips on shelves go with the limits unless pinned.", rows: limitRows)

      addCard(title: "Deleting History", subtitle: "Commands in Soltro’s menu bar menu", rows: [
        makeTextRow("Delete Last Hour deletes clips last copied in the hour before you confirm. An older clip copied again in that hour is deleted entirely. Pinned clips stay.", width: innerW),
        makeTextRow("Clear History deletes every unpinned clip. Clear All also deletes pinned clips.", width: innerW),
        makeTextRow("Shelves and the queue lose these clips too. The current clipboard, original files and exports stay.", width: innerW),
      ])

      var privacyRows: [NSView] = [
        makeToggleRow("Clear all history when quitting", isOn: settings.values.clearOnQuit, width: innerW) { [weak self] on in
          self?.settings.values.clearOnQuit = on
        },
        makeTextRow("When this is on, a normal quit deletes all of Soltro’s history, including pinned clips. The choice is fixed when you first ask to quit. A change made while Soltro is quitting applies to the next quit.", width: innerW),
        makeToggleRow("Exclude clipboard history from Time Machine", isOn: settings.values.excludeFromBackup, width: innerW) { [weak self] on in
          self?.settings.values.excludeFromBackup = on
          self?.rebuildTabContent()
        },
      ]
      if let notice = settings.storageNotice {
        privacyRows.append(makeNoticeRow(notice, width: innerW))
      }
      addCard(title: "Privacy", subtitle: "Control how clipboard history is persisted on disk", rows: privacyRows)

    case .exports:
      let imageFolder = answeredImageFolder ?? settings.resolvedImageExportDirectory
      shownImageFolder = imageFolder
      addCard(
        title: "Quick Save Destinations",
        subtitle: "Texts go to a Soltro folder that Spotlight and Time Machine skip. Images go straight to the folder you choose.",
        rows: [
          makeExportRow(
            title: "Secure text (.txt) folder",
            detail: "Only your account can open them",
            url: settings.resolvedSecureTextExportDirectory,
            hasCustomOverride: settings.values.secureTextExportDirectory != nil,
            width: innerW,
            onReset: { [weak self] in
              self?.settings.values.secureTextExportDirectory = nil
              self?.rebuildTabContent()
            },
            onChoose: { [weak self] in self?.chooseExportDirectory(isImages: false) }
          ),
          makeExportRow(
            title: "Saved images folder",
            detail: "Defaults to your macOS Screenshots location or Desktop",
            url: imageFolder,
            hasCustomOverride: settings.values.imageExportDirectory != nil,
            width: innerW,
            onReset: { [weak self] in
              self?.settings.values.imageExportDirectory = nil
              self?.rebuildTabContent()
            },
            onChoose: { [weak self] in self?.chooseExportDirectory(isImages: true) }
          ),
        ]
      )

    case .filters:
      let status = NSTextField(labelWithString: "")
      status.font = .systemFont(ofSize: 13)
      status.textColor = LibraryPalette.primaryText
      status.lineBreakMode = .byTruncatingTail
      status.frame.size = NSSize(width: max(0, innerW - 62), height: 18)
      status.identifier = NSUserInterfaceItemIdentifier("privacy.status")
      status.setAccessibilityLabel("Capture status")
      captureStatusLabel = status
      let pause = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: min(164, innerW), height: 26), pullsDown: true)
      pause.addItem(withTitle: "Pause Capture")
      pause.addItem(withTitle: "Resume Capture")
      pause.lastItem?.representedObject = "resume"
      for duration in PauseDuration.allCases {
        pause.addItem(withTitle: duration.menuTitle)
        pause.lastItem?.representedObject = duration.rawValue
      }
      pause.identifier = NSUserInterfaceItemIdentifier("privacy.pause")
      pause.setAccessibilityLabel("Pause Capture")
      pause.target = self
      pause.action = #selector(changeCapturePause(_:))
      capturePauseButton = pause
      let ignore = NSButton(checkboxWithTitle: "Ignore Next Copy", target: self, action: #selector(changeIgnoreNextCopy(_:)))
      ignore.sizeToFit()
      ignore.frame.size.width = min(ignore.frame.width, innerW)
      ignore.identifier = NSUserInterfaceItemIdentifier("privacy.ignoreNext")
      ignore.setAccessibilityLabel("Ignore Next Copy")
      ignoreNextCopyButton = ignore
      addCard(title: "Capture & Privacy", subtitle: "Manage copies and notch drops", rows: [
        makeControlRow(title: "Status", control: status, width: innerW),
        makeControlRow(title: "Capture", control: pause, width: innerW),
        makeControlRow(title: "", control: ignore, width: innerW),
        makeTextRow("Ignore Next Copy skips the next eligible copy or notch drop.", width: innerW),
      ])
      refreshCaptureStatus()
      var appRows: [NSView] = [
        makeToggleRow("Ignore all apps except those listed", isOn: settings.values.ignoreAllAppsExceptListed, width: innerW) { [weak self] on in
          self?.toggleAllowListMode(on)
        },
      ]
      if settings.values.ignoreAllAppsExceptListed {
        appRows.append(
          makeWarningRow(
            "Soltro captures only from the apps below. Copies from every other app are skipped.",
            width: innerW
          )
        )
      }
      appRows.append(
        makeFilterBlock(
          placeholder: "App bundle identifier",
          fieldLabel: settings.values.ignoreAllAppsExceptListed ? "Allowed app bundle identifier" : "Ignored app bundle identifier",
          addLabel: settings.values.ignoreAllAppsExceptListed ? "Add allowed app" : "Add ignored app",
          entries: settings.values.ignoredApps,
          statuses: [:],
          width: innerW,
          onAdd: { [weak self] entry in
            guard let self, !self.settings.values.ignoredApps.contains(entry) else { return }
            self.settings.values.ignoredApps.append(entry)
            self.rebuildTabContent()
          },
          onRemove: { [weak self] idx in
            guard let self, self.settings.values.ignoredApps.indices.contains(idx) else { return }
            guard !self.settings.values.ignoreAllAppsExceptListed || self.settings.values.ignoredApps.count > 1 else {
              return self.refuseToRemoveLastApp()
            }
            self.settings.values.ignoredApps.remove(at: idx)
            self.rebuildTabContent()
          }
        )
      )
      let chooseAppRow = FlippedView(frame: NSRect(x: 0, y: 0, width: innerW, height: 28))
      let chooseTitle = settings.values.ignoreAllAppsExceptListed ? "Choose Allowed Applications" : "Choose App…"
      let chooseBtn = OrbitPillButton(title: chooseTitle, fontSize: 12, weight: .medium, cornerRadius: LibraryTokens.radii.control)
      let chooseWidth: CGFloat = settings.values.ignoreAllAppsExceptListed ? min(210, innerW) : 110
      chooseBtn.frame = NSRect(x: innerW - chooseWidth, y: 0, width: chooseWidth, height: 26)
      chooseBtn.onPress = { [weak self] in self?.chooseIgnoredApps() }
      chooseAppRow.addSubview(chooseBtn)
      appRows.append(chooseAppRow)
      addCard(title: settings.values.ignoreAllAppsExceptListed ? "Allowed Applications" : "Ignored Applications", subtitle: "Skip sensitive apps or capture only from an allowlist", rows: appRows)

      addCard(title: "Ignored Pasteboard Types", subtitle: "Kinds of clipboard data that Soltro skips", rows: [
        makeFilterBlock(
          placeholder: "Pasteboard type",
          fieldLabel: "Ignored pasteboard type",
          addLabel: "Add ignored pasteboard type",
          entries: settings.values.ignoredTypes,
          statuses: [:],
          width: innerW,
          onAdd: { [weak self] entry in
            guard let self, !self.settings.values.ignoredTypes.contains(entry) else { return }
            self.settings.values.ignoredTypes.append(entry)
            self.rebuildTabContent()
          },
          onRemove: { [weak self] idx in
            guard let self, self.settings.values.ignoredTypes.indices.contains(idx) else { return }
            self.settings.values.ignoredTypes.remove(at: idx)
            self.rebuildTabContent()
          }
        ),
      ])

      addCard(title: "Regex Rules", subtitle: "Skips a copy if a rule matches in the first 64 KB of its plain text, or if checking takes too long. Copies with only formatted text aren’t checked.", rows: [
        makeFilterBlock(
          placeholder: "Regular expression",
          fieldLabel: "Ignore regex rule",
          addLabel: "Add ignore regex rule",
          entries: settings.values.regexRules,
          statuses: settings.regexStatuses,
          trimWhitespace: false,
          width: innerW,
          onAdd: { [weak self] entry in
            guard let self, !self.settings.values.regexRules.contains(entry) else { return }
            self.settings.values.regexRules.append(entry)
            self.settings.refreshRuleStatuses()
            self.rebuildTabContent()
          },
          onRemove: { [weak self] idx in
            guard let self, self.settings.values.regexRules.indices.contains(idx) else { return }
            self.settings.values.regexRules.remove(at: idx)
            self.settings.refreshRuleStatuses()
            self.rebuildTabContent()
          }
        ),
      ])
    }

    documentView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: max(y + 12, scrollView.bounds.height))
    if let focusedLabel, let window = view.window {
      restoreFocus(matchingLabel: focusedLabel, in: window)
    }
  }

  /// The focused text field or Design tile. Any other control gives up focus when the page is built
  /// again, so a second Space or Return can't flip a switch back or reopen a folder panel.
  private func focusedControlLabel() -> String? {
    guard let window = view.window,
          let responder = window.firstResponder as? NSView,
          responder.isDescendant(of: documentView)
    else { return nil }
    if let editor = responder as? NSTextView,
       let field = editor.delegate as? NSTextField,
       field.isDescendant(of: documentView) {
      return field.accessibilityLabel()
    }
    if let field = responder.superview?.superview as? NSTextField, field.isDescendant(of: documentView) {
      return field.accessibilityLabel()
    }
    return responder is DesignTileView ? responder.accessibilityLabel() : nil
  }

  /// What someone was doing here, carried to the controller that replaces this one when the look
  /// changes. Fields are matched by accessibility label.
  struct EntryState {
    fileprivate let tab: Tab
    fileprivate let scroll: NSPoint
    /// Text typed and not yet saved or added.
    fileprivate var typed: [String: String] = [:]
    fileprivate var focusedLabel: String?
    /// The cursor or selection, when the focus is in a text field.
    fileprivate var selection: NSRange?
  }

  /// Reads the entry state and ends editing without saving it: taking a number field out of the
  /// window would otherwise save a half-typed number. With `textFocusOnly`, focus on any other
  /// control isn't kept.
  func takeEntryState(textFocusOnly: Bool = false) -> EntryState {
    var state = EntryState(tab: selectedTab, scroll: scrollView.contentView.bounds.origin)
    let focused = focusedControlLabel()
    for field in textFields(in: documentView) {
      let editor = field.currentEditor()
      if let editor { state.selection = editor.selectedRange }
      let text = editor?.string ?? field.stringValue
      let unsaved = if let number = field as? NumericField { editor != nil && text != "\(number.committed)" }
        else { field is InputTextField && !text.isEmpty }
      if unsaved, let label = field.accessibilityLabel() { state.typed[label] = text }
      // The shortcut recorder stops recording when its editing ends normally, so leave that one.
      if editor != nil, field is NumericField || field is InputTextField { field.abortEditing() }
    }
    if state.selection != nil || !textFocusOnly { state.focusedLabel = focused }
    return state
  }

  func restore(_ state: EntryState, in window: NSWindow) {
    selectTab(state.tab)
    for field in textFields(in: documentView) {
      if let label = field.accessibilityLabel(), let typed = state.typed[label] { field.stringValue = typed }
    }
    let clip = scrollView.contentView
    clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: state.scroll, size: clip.bounds.size)).origin)
    scrollView.reflectScrolledClipView(clip)
    guard let label = state.focusedLabel else { return }
    restoreFocus(matchingLabel: label, in: window)
    if let selection = state.selection, let editor = window.firstResponder as? NSTextView,
       NSMaxRange(selection) <= (editor.string as NSString).length {
      editor.setSelectedRange(selection)
    }
  }

  private func textFields(in root: NSView) -> [NSTextField] {
    root.subviews.flatMap { view in
      ((view as? NSTextField).map { $0.isEditable ? [$0] : [] } ?? []) + textFields(in: view)
    }
  }

  /// Restores keyboard focus after a Settings card rebuild or theme swap by matching the
  /// focused control's accessibility label within `documentView`.
  func restoreFocus(matchingLabel label: String, in window: NSWindow) {
    func find(in root: NSView) -> NSView? {
      if root.acceptsFirstResponder, !root.isHiddenOrHasHiddenAncestor, root.accessibilityLabel() == label {
        return root
      }
      for child in root.subviews {
        if let found = find(in: child) { return found }
      }
      return nil
    }
    if let target = find(in: documentView) {
      window.makeFirstResponder(target)
    }
  }

  private func makeHairline() -> NSView {
    let v = NSView()
    v.wantsLayer = true
    v.layerContentsRedrawPolicy = .never
    v.layer?.backgroundColor = LibraryPalette.border.cgColor
    return v
  }

  private func makeControlRow(title: String, control: NSView, width: CGFloat) -> NSView {
    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
    let cw = control.frame.width
    let ch = control.frame.height
    if !title.isEmpty {
      let label = NSTextField(labelWithString: title)
      label.font = .systemFont(ofSize: 13)
      label.textColor = LibraryPalette.primaryText
      label.frame = NSRect(x: 0, y: 5, width: max(0, width - cw - 12), height: 18)
      row.addSubview(label)
    }
    control.frame = NSRect(x: width - cw, y: floor((28 - ch) / 2), width: cw, height: ch)
    row.addSubview(control)
    return row
  }

  private func makeToggleRow(_ title: String, isOn: Bool, width: CGFloat, onToggle: @escaping (Bool) -> Void) -> NSView {
    let toggle = CallbackSwitch(isOn: isOn, onToggle: onToggle)
    toggle.setAccessibilityLabel(title)
    toggle.sizeToFit()
    return makeControlRow(title: title, control: toggle, width: width)
  }

  private func makeNumberRow(_ title: String, value: Int, width: CGFloat, savedLimit: (() -> Int)? = nil, onCommit: @escaping (Int) -> Void) -> NSView {
    let box = LayerCardView(fill: LibraryPalette.inputFill, border: LibraryPalette.border, cornerRadius: LibraryTokens.radii.control)
    box.frame = NSRect(x: 0, y: 0, width: 92, height: 26)
    let field = NumericField(value: value, onCommit: onCommit)
    field.savedLimit = savedLimit
    field.setAccessibilityLabel(title)
    field.frame = NSRect(x: 8, y: 4, width: 76, height: 18)
    box.addSubview(field)
    let row = makeControlRow(title: title, control: box, width: width)
    let name = row.subviews.first as? NSTextField, note = NSTextField(labelWithString: "")
    note.font = .systemFont(ofSize: 11.5, weight: .medium)
    note.textColor = LibraryPalette.warning
    field.onFocusChange = { [weak box] focused in
      box?.isFocused = focused
      if focused { note.isHidden = true; name?.isHidden = false }
    }
    field.onUnreadable = { [weak row] kept in
      note.stringValue = "Can’t read that. Still \(kept)."
      note.sizeToFit()
      note.setFrameOrigin(NSPoint(x: width - 92 - 10 - note.frame.width, y: 6))
      note.isHidden = false
      row?.addSubview(note) // only now: an empty label has a size too, and lay on the row's name
      name?.isHidden = (name?.intrinsicContentSize.width ?? 0) + 8 > note.frame.minX // a narrow window
      NSAccessibility.post(element: row?.window ?? NSApp as Any, notification: .announcementRequested, userInfo: [
        .announcement: note.stringValue, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
      ])
    }
    return row
  }

  /// Turning Expire on can delete clips, so the person sees the number of days, and of clips, first.
  private func askForExpiry() {
    let window = view.window, settings = settings
    rebuildTabContent() // off until the answer
    guard let window else { return }
    ExpirySheet.ask(on: window, onHold: settings.values.limitsOnHold, count: { await settings.countExpired(after: $0) }) { [weak self] days in
      guard let days else { return }
      settings.values.expireAfterDays = days
      self?.rebuildTabContent()
    }
  }

  /// Ends the hold on the limits. If clips go then, the person sees how many, and can still say no.
  private func useLimits() {
    limitsTask?.cancel()
    guard enterTypedNumber() else { return }
    limitsTask = Task { [weak self, settings] in
      let counted = settings.values, effect = await settings.effectOfLimits()
      guard !Task.isCancelled, let self, settings.values.limitsOnHold else { return }
      guard settings.values == counted else { return useLimits() } // a limit changed meanwhile
      if effect != ClipStore.LimitsEffect() {
        guard let window = view.window, window.attachedSheet == nil,
              await askOnSheet(limitsQuestion(effect), window) == .alertSecondButtonReturn else { return }
      }
      settings.values.limitsOnHold = false
      rebuildTabContent()
    }
  }

  /// Enters a number that is still being typed. False if the field didn't take it.
  private func enterTypedNumber() -> Bool {
    guard let window = view.window, let editor = window.firstResponder as? NSTextView,
          let field = editor.delegate as? NumericField, field.isDescendant(of: documentView) else { return true }
    let typed = editor.string.trimmingCharacters(in: .whitespacesAndNewlines), reader = NumberFormatter()
    reader.numberStyle = .decimal
    reader.allowsFloats = false
    window.makeFirstResponder(nil)
    return (Int(typed) ?? reader.number(from: typed).flatMap { Int(exactly: $0) }) == field.committed
  }

  private func limitsQuestion(_ effect: ClipStore.LimitsEffect?) -> NSAlert {
    var lines: [String] = []
    if let effect {
      if effect.clips > 0 {
        lines.append(effect.clips == 1 ? "1 clip is over these limits and is deleted now."
          : "\(effect.clips.formatted()) clips are over these limits and are deleted now.")
      }
      if effect.isOverBudget { lines.append("\(effect.clips > 0 ? "More of the" : "The") oldest clips may go too, until the history fits its space on disk.") }
      if effect.waiting > 0 { lines.append("Clips that are too old go later, once Soltro can trust the Mac’s clock.") }
    } else {
      lines.append("Soltro couldn’t count the clips over these limits. Older clips may be deleted.")
    }
    lines.append("Pinned clips stay.")
    let alert = NSAlert()
    alert.messageText = "Use these limits?"
    alert.informativeText = lines.joined(separator: " ")
    alert.alertStyle = .warning
    let cancel = alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Use These Limits")
    // A button has one key. Return is Cancel's, so an unseen button presses Cancel on Escape.
    cancel.keyEquivalent = "\r"
    let escape = NSButton(title: "", target: cancel, action: #selector(NSButton.performClick(_:)))
    (escape.keyEquivalent, escape.isBordered, escape.refusesFirstResponder, escape.frame) = ("\u{1b}", false, true, .zero)
    escape.setAccessibilityElement(false)
    alert.accessoryView = escape
    alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
    return alert
  }

  /// Shows or takes away the line about the pins when the answer is there. While a number is being typed
  /// the page stays as it is: entering the number builds it again.
  private func askWhetherPinsFillBudget() {
    pinsTask?.cancel()
    pinsTask = Task { [weak self, settings] in
      let fill = await settings.pinsFillBudget()
      guard !Task.isCancelled, let self, fill != pinsFillBudget else { return }
      pinsFillBudget = fill
      guard selectedTab == .history, !(view.window?.firstResponder is NSText) else { return }
      rebuildTabContent()
    }
  }

  /// Without a folder of one's own, pictures go where macOS puts screenshots, and that can change meanwhile.
  /// macOS is asked in the background: the folder can be on a disk that is slow to answer.
  private func askForImageFolder() {
    imageFolderTask?.cancel()
    imageFolderTask = Task { [weak self] in
      let folder = await Task.detached(priority: .userInitiated) { ClipboardExporter.defaultImageDirectory() }.value
      guard !Task.isCancelled, let self, selectedTab == .exports, settings.values.imageExportDirectory == nil, folder != shownImageFolder else { return }
      answeredImageFolder = folder
      rebuildTabContent()
      answeredImageFolder = nil
    }
  }

  /// Allowlist mode has a list of its own: the only apps captured. One stray click on a plain switch
  /// could silently stop all capture, so turning it on asks first and names the apps. While none is
  /// listed, the person chooses them first: Orbit would capture nothing.
  private func toggleAllowListMode(_ enable: Bool) {
    defer { rebuildTabContent() }
    guard enable else {
      settings.values.saveOnlyFromListed(false)
      return
    }
    var next = settings.values
    next.saveOnlyFromListed(true)
    if next.ignoredApps.isEmpty { next.ignoredApps = pickApps("Choose Allowed Applications") }
    guard !next.ignoredApps.isEmpty else { return }
    let alert = NSAlert()
    alert.messageText = "Capture only from the listed apps?"
    alert.informativeText = "Soltro will skip every copy except those made in:\n\n"
      + next.ignoredApps.joined(separator: "\n")
      + "\n\nYour list of ignored apps is kept for when you turn this off."
    alert.alertStyle = .warning
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Capture Only These Apps")
    alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
    if askAllowlist(alert) == .alertSecondButtonReturn { settings.values = next }
  }

  /// Orbit would save nothing any more. It doesn't turn the switch off by itself either: that would save
  /// copies from the apps that were kept out.
  private func refuseToRemoveLastApp() {
    let alert = NSAlert()
    alert.messageText = "Add another app first"
    alert.informativeText = "With no apps listed, Soltro would capture nothing. You can also turn off “Ignore all apps except those listed”."
    alert.addButton(withTitle: "OK")
    alert.window.preventsApplicationTerminationWhenModal = false // or Quit would wait for an answer
    showRefusal(alert)
  }

  private func makeWarningRow(_ text: String, width: CGFloat) -> NSView {
    let amber = LibraryPalette.warning
    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 20))
    let icon = NSImageView()
    let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(config)
    icon.contentTintColor = amber
    icon.frame = NSRect(x: 0, y: 2, width: 14, height: 14)
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: 11.5, weight: .medium)
    label.textColor = amber
    let labelWidth = max(0, width - 20)
    let measured = label.sizeThatFits(NSSize(width: labelWidth, height: .greatestFiniteMagnitude))
    let rowHeight = max(18, ceil(measured.height) + 2)
    label.frame = NSRect(x: 20, y: 1, width: labelWidth, height: rowHeight - 2)
    row.frame.size.height = rowHeight
    row.addSubview(icon)
    row.addSubview(label)
    return row
  }

  private func makeNoticeRow(_ text: String, width: CGFloat) -> NSView {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: 11.5)
    label.textColor = LibraryPalette.accent
    let measured = label.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude))
    label.frame = NSRect(x: 0, y: 0, width: width, height: max(18, ceil(measured.height)))
    return label
  }

  private func wrappedLabel(_ text: String, size: CGFloat, color: NSColor, width: CGFloat) -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: size)
    label.textColor = color
    let measured = label.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude))
    label.frame = NSRect(x: 0, y: 0, width: width, height: ceil(measured.height))
    return label
  }

  private func makeTextRow(_ text: String, width: CGFloat) -> NSView {
    let label = wrappedLabel(text, size: 12, color: LibraryPalette.subtleText, width: width)
    let row = FlippedView(frame: label.frame)
    row.addSubview(label)
    return row
  }

  private func makeDirectPasteStatusRow(width: CGFloat) -> NSView {
    let button = OrbitPillButton(
      title: AccessibilityPasteHint.settingsButtonTitle,
      fontSize: 12,
      weight: .semibold,
      textColor: LibraryPalette.accent,
      fill: LibraryPalette.accentFill,
      hoverFill: LibraryPalette.accentFillHover
    )
    button.toolTip = "Opens System Settings"
    button.onPress = { [weak self] in
      self?.directPaste.openSettings(AccessibilityPasteHint.accessibilitySettingsURL)
    }
    let buttonW = ceil(button.fittingWidth)
    let below = width - buttonW - 12 < 190
    let textW = below ? width : width - buttonW - 12

    let title = NSTextField(labelWithString: "Accessibility permission")
    title.font = .systemFont(ofSize: 13, weight: .medium)
    title.textColor = LibraryPalette.primaryText
    title.frame = NSRect(x: 0, y: 0, width: textW, height: 18)

    // Sized for the taller of the two texts, so a later update never clips.
    let trusted = directPaste.isTrusted()
    let status = wrappedLabel(directPasteStatusText(trusted: !trusted), size: 12, color: LibraryPalette.subtleText, width: textW)
    let otherHeight = status.frame.height
    setDirectPasteStatus(status, trusted: trusted)
    let height = ceil(status.sizeThatFits(NSSize(width: textW, height: .greatestFiniteMagnitude)).height)
    status.frame = NSRect(x: 0, y: 20, width: textW, height: max(height, otherHeight))
    directPasteStatusLabel = status

    let hint = wrappedLabel("Change it in System Settings under Privacy & Security, then Accessibility.", size: 11, color: LibraryPalette.mutedText, width: textW)
    hint.frame.origin.y = status.frame.maxY + 4

    let textH = hint.frame.maxY
    button.frame = below
      ? NSRect(x: 0, y: textH + 8, width: buttonW, height: 26)
      : NSRect(x: width - buttonW, y: floor((textH - 26) / 2), width: buttonW, height: 26)

    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: below ? button.frame.maxY : textH))
    [title, status, hint, button].forEach { row.addSubview($0) }
    return row
  }

  /// Sized for the longest note, so a later one never clips or moves the page.
  private func makeT3CodeRow(width: CGFloat) -> NSView {
    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
    row.frame.size.height = T3CodeSetup.longest.map { note in
      fillT3CodeRow(row, note)
      return row.subviews.map(\.frame.maxY).max() ?? 0
    }.max() ?? 0
    fillT3CodeRow(row)
    t3CodeRow = row
    return row
  }

  private func fillT3CodeRow(_ row: NSView, _ sample: T3CodeSetup.Note? = nil) {
    row.subviews.forEach { $0.removeFromSuperview() }
    guard let note = sample ?? t3Code.note else { return }
    let button = note.action.map { action in
      let button = OrbitPillButton(
        title: action.rawValue,
        fontSize: 12,
        weight: .semibold,
        textColor: LibraryPalette.accent,
        fill: LibraryPalette.accentFill,
        hoverFill: LibraryPalette.accentFillHover
      )
      button.accessibilityName = "T3 Code: " + action.rawValue
      button.onPress = { [weak self] in self?.t3Code.act(action) }
      return button
    }
    let width = row.frame.width, buttonW = button.map { ceil($0.fittingWidth) } ?? 0
    let below = width - buttonW - 12 < 190
    let textW = below || button == nil ? width : width - buttonW - 12
    let status = wrappedLabel(note.text, size: 12, color: LibraryPalette.primaryText, width: textW)
    status.setAccessibilityLabel("T3 Code: " + note.text)
    row.addSubview(status)
    guard let button else { return }
    button.frame = below
      ? NSRect(x: 0, y: status.frame.maxY + 8, width: buttonW, height: 26)
      : NSRect(x: width - buttonW, y: 0, width: buttonW, height: 26)
    row.addSubview(button)
  }

  private func makeExportRow(
    title: String,
    detail: String,
    url: URL,
    hasCustomOverride: Bool,
    width: CGFloat,
    onReset: @escaping () -> Void,
    onChoose: @escaping () -> Void
  ) -> NSView {
    let row = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 56))
    let chooseBtn = OrbitPillButton(
      title: "Choose…",
      fontSize: 12,
      weight: .semibold,
      textColor: LibraryPalette.accent,
      fill: LibraryPalette.accentFill,
      hoverFill: LibraryPalette.accentFillHover
    )
    let revealBtn = OrbitPillButton(
      title: "Reveal",
      fontSize: 12,
      weight: .medium,
      textColor: LibraryPalette.subtleText,
      fill: LibraryPalette.cardElevated
    )
    chooseBtn.accessibilityName = "Choose \(title)"
    revealBtn.accessibilityName = "Reveal \(title)"
    chooseBtn.onPress = onChoose
    revealBtn.onPress = { [weak self] in self?.onRevealFolder(url) }

    var bx = width
    chooseBtn.frame = NSRect(x: bx - 78, y: 15, width: 78, height: 26)
    bx -= 84

    var resetBtn: OrbitPillButton?
    if hasCustomOverride {
      let btn = OrbitPillButton(
        title: "Reset",
        fontSize: 12,
        weight: .medium,
        textColor: LibraryPalette.subtleText,
        fill: LibraryPalette.cardElevated
      )
      btn.accessibilityName = "Reset \(title)"
      btn.onPress = onReset
      btn.frame = NSRect(x: bx - 58, y: 15, width: 58, height: 26)
      bx -= 64
      resetBtn = btn
    }

    revealBtn.frame = NSRect(x: bx - 62, y: 15, width: 62, height: 26)
    bx -= 70

    let textW = max(120, bx)
    let titleLabel = NSTextField(labelWithString: title)
    titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
    titleLabel.textColor = LibraryPalette.primaryText
    titleLabel.frame = NSRect(x: 0, y: 0, width: textW, height: 18)

    let pathLabel = NSTextField(labelWithString: (url.path as NSString).abbreviatingWithTildeInPath)
    pathLabel.font = .code(12, .regular)
    pathLabel.textColor = LibraryPalette.accent
    pathLabel.lineBreakMode = .byTruncatingMiddle
    pathLabel.frame = NSRect(x: 0, y: 20, width: textW, height: 17)

    let detailLabel = NSTextField(labelWithString: detail)
    detailLabel.font = .systemFont(ofSize: 11)
    detailLabel.textColor = LibraryPalette.mutedText
    detailLabel.lineBreakMode = .byTruncatingTail
    detailLabel.frame = NSRect(x: 0, y: 39, width: textW, height: 15)

    // Add in visual left-to-right reading order so VoiceOver announces the folder before its actions.
    row.addSubview(titleLabel)
    row.addSubview(pathLabel)
    row.addSubview(detailLabel)
    row.addSubview(revealBtn)
    if let resetBtn { row.addSubview(resetBtn) }
    row.addSubview(chooseBtn)
    return row
  }

  private func makeFilterBlock(
    placeholder: String,
    fieldLabel: String,
    addLabel: String,
    entries: [String],
    statuses: [String: RegexRuleStatus],
    trimWhitespace: Bool = true,
    width: CGFloat,
    onAdd: @escaping (String) -> Void,
    onRemove: @escaping (Int) -> Void
  ) -> NSView {
    let container = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
    var cy: CGFloat = 0

    if entries.isEmpty {
      let empty = NSTextField(labelWithString: "No rules added yet")
      empty.font = .systemFont(ofSize: 12)
      empty.textColor = LibraryPalette.mutedText
      empty.frame = NSRect(x: 0, y: cy, width: width, height: 18)
      container.addSubview(empty)
      cy += 24
    } else {
      for (idx, entry) in entries.enumerated() {
        let pill = LayerCardView(fill: LibraryPalette.inputFill, border: LibraryPalette.border, cornerRadius: LibraryTokens.radii.control)
        pill.frame = NSRect(x: 0, y: cy, width: width, height: 30)

        let removeBtn = OrbitPillButton(
          title: "",
          symbol: "minus.circle",
          textColor: LibraryPalette.subtleText,
          fill: .clear,
          border: .clear,
          cornerRadius: 4,
          iconSize: 13,
          horizontalPadding: 0
        )
        removeBtn.accessibilityName = "Remove \(entry)"
        removeBtn.toolTip = "Remove \(entry)"
        removeBtn.frame = NSRect(x: width - 30, y: 3, width: 24, height: 24)
        removeBtn.onPress = { onRemove(idx) }

        var rightX = width - 36
        var statusLabel: NSTextField?
        if let status = statuses[entry] {
          let badgeText: String
          let badgeColor: NSColor
          switch status {
          case .ok: badgeText = "Active"; badgeColor = LibraryPalette.success
          case .invalid: badgeText = "Invalid"; badgeColor = LibraryPalette.warning
          case .tooSlow: badgeText = "Too slow"; badgeColor = LibraryPalette.warning
          }
          let label = NSTextField(labelWithString: badgeText)
          label.font = .systemFont(ofSize: 11, weight: .medium)
          label.textColor = badgeColor
          label.alignment = .right
          label.frame = NSRect(x: rightX - 64, y: 7, width: 60, height: 16)
          statusLabel = label
          rightX -= 70
        }

        let entryLabel = NSTextField(labelWithString: entry)
        entryLabel.font = .code(12, .regular)
        entryLabel.textColor = LibraryPalette.primaryText
        entryLabel.lineBreakMode = .byTruncatingMiddle
        entryLabel.frame = NSRect(x: 10, y: 7, width: max(80, rightX - 14), height: 16)

        // Add in visual left-to-right reading order: entry, optional status, then Remove button.
        pill.addSubview(entryLabel)
        if let statusLabel { pill.addSubview(statusLabel) }
        pill.addSubview(removeBtn)

        container.addSubview(pill)
        cy += 36
      }
    }

    let inputBox = LayerCardView(fill: LibraryPalette.inputFill, border: LibraryPalette.border, cornerRadius: LibraryTokens.radii.control)
    inputBox.frame = NSRect(x: 0, y: cy, width: max(120, width - 72), height: 30)
    var fieldRef: InputTextField?
    let commit = {
      guard let raw = fieldRef?.stringValue else { return }
      let trimmed = trimWhitespace ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : raw
      guard !trimmed.isEmpty else { return }
      fieldRef?.stringValue = ""
      onAdd(trimmed)
    }
    let field = InputTextField(placeholder: placeholder, onSubmit: commit)
    field.setAccessibilityLabel(fieldLabel)
    fieldRef = field
    field.onFocusChange = { [weak inputBox] focused in inputBox?.isFocused = focused }
    field.frame = NSRect(x: 10, y: 6, width: max(100, inputBox.frame.width - 20), height: 18)
    inputBox.addSubview(field)
    container.addSubview(inputBox)

    let addBtn = OrbitPillButton(title: "Add", fontSize: 12, weight: .medium, cornerRadius: LibraryTokens.radii.control)
    addBtn.accessibilityName = addLabel
    addBtn.frame = NSRect(x: width - 64, y: cy, width: 64, height: 30)
    addBtn.onPress = commit
    container.addSubview(addBtn)

    cy += 32
    container.frame = NSRect(x: 0, y: 0, width: width, height: cy)
    return container
  }

  private func chooseIgnoredApps() {
    settings.addIgnoredApps(pickApps(
      settings.values.ignoreAllAppsExceptListed ? "Choose Allowed Applications" : "Choose Applications to Ignore"))
    rebuildTabContent()
  }

  private func runAppPicker(title: String) -> [String] {
    let panel = NSOpenPanel()
    panel.title = title
    panel.prompt = "Add"
    panel.allowedContentTypes = [.application]
    panel.allowsMultipleSelection = true
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
    guard panel.runModal() == .OK else { return [] }
    return panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
  }

  private func chooseExportDirectory(isImages: Bool) {
    let panel = NSOpenPanel()
    panel.title = isImages ? "Choose Saved Images Folder" : "Choose Secure Text Export Folder"
    panel.prompt = "Select"
    panel.allowsMultipleSelection = false
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    panel.directoryURL = isImages ? settings.resolvedImageExportDirectory : settings.resolvedSecureTextExportDirectory
    guard panel.runModal() == .OK, let url = panel.url else { return }
    if isImages {
      settings.values.imageExportDirectory = url.path
    } else {
      settings.values.secureTextExportDirectory = url.path
    }
    rebuildTabContent()
  }
}
