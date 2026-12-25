import AppKit
import ClipCore

extension NSColor {
  convenience init(_ color: SRGBColor) {
    self.init(srgbRed: color.r, green: color.g, blue: color.b, alpha: color.a)
  }
}

/// The notch rect and the two panel frames, flush side by side and centred under it.
/// Screens without a notch use a notch-sized area at the top centre.
struct NotchGeometry {
  static let defaultPanelSize = NSSize(width: 440, height: 720)
  static let bottomMargin: CGFloat = 24
  static let minimumPanelHeight: CGFloat = 240

  let screenFrame: NSRect
  let notchRect: NSRect
  let leftPanelRect: NSRect
  let rightPanelRect: NSRect

  @MainActor
  init(screen: NSScreen, panelSize: NSSize = NotchGeometry.defaultPanelSize) {
    let frame = screen.frame
    let menuBarHeight = max(screen.safeAreaInsets.top, frame.maxY - screen.visibleFrame.maxY,
                            NSStatusBar.system.thickness)
    let notchWidth: CGFloat
    if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
      notchWidth = right.minX - left.maxX
    } else {
      notchWidth = 200
    }
    self.init(screenFrame: frame, menuBarHeight: menuBarHeight, notchWidth: notchWidth, panelSize: panelSize)
  }

  init(screenFrame frame: NSRect, menuBarHeight: CGFloat, notchWidth: CGFloat,
       panelSize: NSSize = NotchGeometry.defaultPanelSize) {
    screenFrame = frame
    let top = frame.maxY - menuBarHeight
    let seam = frame.midX.rounded()
    let maxHeight = max(Self.minimumPanelHeight, floor(frame.height - menuBarHeight - Self.bottomMargin))
    let height = min(panelSize.height, maxHeight)
    notchRect = NSRect(x: frame.midX - notchWidth / 2, y: top, width: notchWidth, height: menuBarHeight)
    leftPanelRect = NSRect(x: seam - panelSize.width, y: top - height,
                           width: panelSize.width, height: height)
    rightPanelRect = NSRect(x: seam, y: top - height, width: panelSize.width, height: height)
  }

  /// Both panels, flush, as one rectangle.
  var panelsRect: NSRect { leftPanelRect.union(rightPanelRect) }

  /// The panels and the menu-bar strip above them, up to the top edge of the screen: the body of
  /// the black shape they share with the notch.
  var shellRect: NSRect {
    let panels = panelsRect
    return NSRect(x: panels.minX, y: panels.minY, width: panels.width, height: notchRect.maxY - panels.minY)
  }

  func containsHoverPoint(_ point: NSPoint) -> Bool { notchRect.contains(point) || shellRect.contains(point) }
}

/// The text panel's content: the search bar across the top, the list below it.
struct TextPanelLayout {
  /// The study's 25 pt page margin outside, and half its 20 pt gutter at the seam.
  static let inset: CGFloat = 10
  static let outerInset: CGFloat = 25
  static let topInset: CGFloat = 14
  /// Clears the shape's bottom corner, so the last row isn't cut by the curve.
  static let bottomInset: CGFloat = 25
  static let spacing: CGFloat = 12
  /// Where both halves' content starts, under the search field and the Images heading.
  static let contentTop: CGFloat = topInset + SearchBar.height + spacing

  let searchBar: NSRect
  let list: NSRect

  init(bounds: NSRect) {
    let width = max(0, bounds.width - Self.inset - Self.outerInset)
    searchBar = NSRect(x: bounds.minX + Self.inset, y: bounds.maxY - Self.topInset - SearchBar.height,
                       width: width, height: SearchBar.height)
    let listTop = searchBar.minY - Self.spacing
    list = NSRect(x: bounds.minX + Self.inset, y: bounds.minY + Self.bottomInset,
                  width: width, height: max(0, listTop - bounds.minY - Self.bottomInset))
  }
}

/// A non-activating panel that can still become key (keyboard mode), so the
/// previous app stays frontmost while Orbit takes the keystrokes.
final class OrbitPanel: NSPanel {
  /// Which side of the flush pair a panel is on. Its outer bottom corner is the shape's curve
  /// (`NotchOutline`); every other edge is straight and meets the shape or the other panel.
  enum Edge { case left, right }

  var onResignKey: (() -> Void)?
  var acceptsKeyboard = false
  /// Sees every key-down first while the panel is key; returning `true` consumes it.
  var keyInterceptor: ((NSEvent) -> Bool)?
  override var canBecomeKey: Bool { acceptsKeyboard }
  override var canBecomeMain: Bool { false }
  override func resignKey() {
    super.resignKey()
    onResignKey?()
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, let keyInterceptor, keyInterceptor(event) { return }
    super.sendEvent(event)
  }

  static func make(frame: NSRect, color: NSColor, grain: UInt8, edge: Edge? = nil) -> OrbitPanel {
    let panel = overlay(frame: frame)
    panel.level = contentLevel
    let content = PanelSurface(frame: NSRect(origin: .zero, size: frame.size), fill: color, grain: grain)
    content.wantsLayer = true
    content.layer?.masksToBounds = true
    switch edge {
    case .left?, .right?:
      // Until `reveal` sets the animated one: the shape's body, reaching past the inner edge.
      let mask = CAShapeLayer()
      mask.actions = ["path": NSNull()]
      let body = NSRect(x: edge == .left ? 0 : -frame.width, y: 0, width: frame.width * 2,
                        height: frame.height + NotchOutline.flareExtent)
      mask.path = NotchOutline(body: body).path
      content.layer?.mask = mask
    case nil:
      content.layer?.cornerRadius = PanelGraphite.radii.panel
      content.layer?.cornerCurve = .continuous
    }
    if edge == .right {
      // A hairline where the two panels meet, so the seam reads as one deliberate edge.
      let seam = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: frame.height))
      seam.wantsLayer = true
      seam.layer?.backgroundColor = NSColor(PanelPalette.panelSeam).cgColor
      seam.autoresizingMask = [.height]
      seam.identifier = NSUserInterfaceItemIdentifier("seam")
      content.addSubview(seam)
    }
    panel.contentView = content
    return panel
  }

  static func make(frame: NSRect, background: PanelBackgroundStyle, edge: Edge) -> OrbitPanel {
    let panel = make(frame: frame, color: NSColor(background.color), grain: 0, edge: edge)
    panel.applyBackground(background)
    return panel
  }

  func applyBackground(_ style: PanelBackgroundStyle) {
    (contentView as? PanelSurface)?.fill = NSColor(style.color)
    contentView?.subviews.first { $0.identifier?.rawValue == "seam" }?.layer?.backgroundColor =
      NSColor.white.withAlphaComponent(0.05).cgColor
  }

  static func trackingWindow(frame: NSRect) -> OrbitPanel {
    let panel = overlay(frame: frame, spaces: persistentSpaces)
    panel.contentView = HoverTrackingView(frame: NSRect(origin: .zero, size: frame.size))
    return panel
  }

  /// The window that draws the shared shape behind the panels.
  static func shellWindow(frame: NSRect) -> OrbitPanel {
    let window = overlay(frame: frame)
    window.level = .statusBar
    return window
  }

  /// The panels and the preview sit one level above the shape. At the same level a click on the
  /// shape's strip brought it to the front, where it covered the panels and hid the pointer
  /// leaving them, so they stayed open and black.
  static let contentLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

  /// Windows that are shown for a moment (the two history panels, the preview): they open on
  /// the Space the user is on. With `.canJoinAllSpaces`, a display reconfiguration (sleep,
  /// wake, an external display coming back) can leave the window server pinning a long-lived
  /// window to one Space for good; the panels then "opened" on that Space, out of sight, and
  /// flashed past on every Space switch. `.moveToActiveSpace` brings them back on each show.
  static let transientSpaces: NSWindow.CollectionBehavior = [
    .moveToActiveSpace, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle,
  ]

  /// Windows that stay on screen (the notch hover trigger, the Paused indicator): on every
  /// Space at once. They can still be pinned by the same window-server behavior, so their
  /// owners rebuild them when a Space change finds one off the active Space.
  static let persistentSpaces: NSWindow.CollectionBehavior = [
    .canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle,
  ]

  private static func overlay(frame: NSRect, spaces: NSWindow.CollectionBehavior = transientSpaces) -> OrbitPanel {
    let panel = OrbitPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    panel.isOpaque = false
    panel.hasShadow = false
    panel.backgroundColor = .clear
    panel.level = .statusBar
    panel.collectionBehavior = spaces
    panel.hidesOnDeactivate = false
    panel.isMovable = false
    return panel
  }
}

/// A tiny deterministic tile drawn over an opaque fill, shared by light and dark appearance.
/// The fill is the layer's background colour and the grain a sublayer whose background is a
/// 64 px pattern tile, both composited by the GPU. Nothing is drawn into a panel-sized bitmap:
/// a drawn surface kept a 5 MB layer backing per 440×720 pt panel, plus its IOSurface, for as
/// long as Orbit ran.
private final class PanelSurface: NSView {
  var fill: NSColor { didSet { applyColors() } }
  private let grainLayer = CALayer()
  private let pattern: NSColor?

  init(frame: NSRect, fill: NSColor, grain: UInt8) {
    self.fill = fill
    pattern = grain == 0 ? nil : Self.noiseTile(grain: grain).map { NSColor(patternImage: $0) }
    super.init(frame: frame)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    grainLayer.frame = bounds
    grainLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    layer?.addSublayer(grainLayer)
    applyColors()
  }

  required init?(coder: NSCoder) { nil }

  override var wantsUpdateLayer: Bool { true }

  override func updateLayer() {
    applyColors()
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    applyColors()
  }

  private func applyColors() {
    layer?.backgroundColor = fill.cgColor
    grainLayer.backgroundColor = pattern?.cgColor
    if grainLayer.superlayer == nil { layer?.addSublayer(grainLayer) }
  }

  private static func noiseTile(grain: UInt8) -> NSImage? {
    let side = 64
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    var state: UInt32 = 0x1585B2D3
    for offset in stride(from: 0, to: pixels.count, by: 4) {
      state = state &* 1_664_525 &+ 1_013_904_223
      let alpha = UInt8((state >> 24) % UInt32(grain + 1))
      let channel = state & 0x8000 == 0 ? alpha : 0
      pixels[offset] = channel
      pixels[offset + 1] = channel
      pixels[offset + 2] = channel
      pixels[offset + 3] = alpha
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData),
          let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: side, height: side))
  }
}

final class HistoryCell: NSTableCellView {
  static let sharedShadow: NSShadow = {
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
    shadow.shadowBlurRadius = 2
    shadow.shadowOffset = NSSize(width: 0, height: -1)
    return shadow
  }()

  var itemID: ItemID?
  private let kind = NotchBadge()
  private let appField = NSTextField(labelWithString: "")
  var isHeading = false
  private var lazyBadge: PinSlotBadge?
  private var queueButton: StudyButton?

  /// The add-to-queue button: on the row the person is on, and on every row that is queued.
  func showQueue(selected: Bool) {
    let queued = itemID.map { OrbitWorkspace.shared.data.queue.contains($0.rawValue) } ?? false
    let shows = itemID != nil && (selected || queued)
    if shows, queueButton == nil {
      let button = StudyButton.queueToggle(on: queued) { [weak self] in
        if let id = self?.itemID { OrbitWorkspace.shared.toggleQueued(id.rawValue) }
      }
      button.isHiddenFromVoiceOver = true // a held button would act on the next clip; ⌘E queues the selected one
      addSubview(button)
      queueButton = button
    }
    guard let queueButton else { return }
    queueButton.showQueued(queued)
    if queueButton.isHidden == shows { queueButton.isHidden = !shows; needsLayout = true }
  }

  /// The clip's kind at once from its title, then its app once that has been read.
  func showOrigin(_ category: LibraryCategory?, app: String?) {
    if kind.superview == nil, category != nil {
      addSubview(kind)
      appField.alignment = .right
      appField.lineBreakMode = .byTruncatingTail
      appField.usesSingleLineMode = true
      addSubview(appField)
    }
    kind.isHidden = category == nil
    kind.category = category
    appField.isHidden = app == nil
    if let app { Study.set(appField, app, 12, 400, .study(0xA5A5AC)) }
    needsLayout = true
  }

  /// VoiceOver's press target for the clip this cell shows now. AppKit's table cell element
  /// resolves its row index again at press time, so a press held across a reload would reach
  /// whichever clip moved into that row. This element is bound to one clip and is replaced on
  /// every bind, reuse or reload, so a press through an older one does nothing.
  private(set) var pressTarget: HistoryPressTarget?

  fileprivate func bindPressTarget(_ id: ItemID?, owner: TextListController) {
    pressTarget = id.map { HistoryPressTarget(itemID: $0, cell: self, owner: owner) }
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    pressTarget = nil
  }

  override nonisolated func accessibilityChildren() -> [Any]? {
    nonisolated(unsafe) var children: [Any]? // set and read on the main thread only
    onMainThread(()) {
      children = super.accessibilityChildren()
      if let pressTarget { children = (children ?? []) + [pressTarget] }
    }
    return children
  }
  /// Exposed for tests verifying unpinned rows allocate no `PinSlotBadge` subview.
  var hasAllocatedBadge: Bool { lazyBadge != nil }

  /// Lazily creates the badge view on demand (for probes reading `cell.badge.isHidden`).
  /// Production row binding calls `showBadge(_:)` so unpinned rows never allocate one.
  var badge: PinSlotBadge {
    if let existing = lazyBadge { return existing }
    let created = PinSlotBadge()
    addSubview(created)
    lazyBadge = created
    return created
  }

  func showBadge(_ title: String?) {
    if let title {
      badge.show(title)
    } else {
      lazyBadge?.show(nil)
    }
  }

  override func layout() {
    super.layout()
    let badgeWidth: CGFloat = (lazyBadge?.isHidden ?? true) ? 0 : PinSlotBadge.badgeSize.width
    var right = bounds.width - 9
    if let queueButton, !queueButton.isHidden {
      queueButton.frame = NSRect(x: right - 24, y: ((bounds.height - 24) / 2).rounded(), width: 24, height: 24)
      right -= 32
    }
    kind.frame = NSRect(x: 9, y: ((bounds.height - 29) / 2).rounded(), width: 29, height: 29)
    if let badge = lazyBadge {
      let badgeHeight = PinSlotBadge.badgeSize.height
      badge.frame = NSRect(x: right - badgeWidth, y: floor((bounds.height - badgeHeight) / 2), width: badgeWidth, height: badgeHeight)
      if badgeWidth > 0 { right -= badgeWidth + 8 }
    }
    if appField.superview != nil, !appField.isHidden {
      let width = min(90, ceil(appField.attributedStringValue.size().width) + 5)
      Study.place(appField, x: right - width, midY: bounds.midY, width: width)
      right -= width + 10
    }
    if let field = textField {
      let x: CGFloat = isHeading ? 9 : 48, height = min(bounds.height, max(16, ceil(field.fittingSize.height)))
      field.frame = NSRect(x: x - 2, y: floor((bounds.height - height) / 2), width: max(0, right - x + 2), height: height)
    }
  }
}

/// Runs `body` if this is the main thread; otherwise returns `fallback` without running it.
/// `NSAccessibilityElement` isn't main-actor and nothing promises which thread asks it, so every
/// VoiceOver override that reads a view or runs an action goes through here.
nonisolated func onMainThread<T: Sendable>(_ fallback: T, _ body: @MainActor () -> T) -> T {
  Thread.isMainThread ? MainActor.assumeIsolated(body) : fallback
}

/// A weak reference that only the main thread can read. An accessibility element keeps it in a
/// `let`, so its overrides can pass it to `onMainThread` without touching the object itself.
@MainActor
final class MainThreadRef<Object: AnyObject> {
  private(set) weak var object: Object?
  init(_ object: Object) { self.object = object }
}

/// A VoiceOver button for one clip on a reused row or tile. Older AX clients ask through the
/// attribute API; this answers it the same way as the methods the subclasses override.
@MainActor
class ClipPressTarget: NSAccessibilityElement {
  // AppKit's own version asks the attribute API, which asks this.
  override func isAccessibilitySelected() -> Bool { false }
  override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
    guard onMainThread(false, { true }) else { return nil }
    return switch attribute {
    case .role: accessibilityRole()?.rawValue
    case .description: accessibilityLabel()
    case .selected: isAccessibilitySelected()
    case .parent: accessibilityParent()
    case .enabled: true
    default: super.accessibilityAttributeValue(attribute)
    }
  }
  override func accessibilityActionNames() -> [NSAccessibility.Action] { onMainThread([]) { [.press] } }
  override func accessibilityPerformAction(_ action: NSAccessibility.Action) {
    if action == .press { _ = accessibilityPerformPress() }
  }
}

/// One clip's VoiceOver press target inside a text history row (see `HistoryCell.pressTarget`).
@MainActor
final class HistoryPressTarget: ClipPressTarget {
  let itemID: ItemID
  private let cell: MainThreadRef<HistoryCell>
  private let owner: MainThreadRef<TextListController>

  fileprivate init(itemID: ItemID, cell: HistoryCell, owner: TextListController) {
    self.itemID = itemID
    self.cell = MainThreadRef(cell)
    self.owner = MainThreadRef(owner)
    super.init()
    setAccessibilityRole(.button)
  }

  override func accessibilityLabel() -> String? { onMainThread(nil) { "Use clip" } }
  override func accessibilityParent() -> Any? {
    let cell = cell
    return onMainThread(nil as HistoryCell?) { cell.object }
  }
  override func accessibilityFrame() -> NSRect {
    let cell = cell
    return onMainThread(.zero) {
      guard let cell = cell.object, let window = cell.window else { return .zero }
      return window.convertToScreen(cell.convert(cell.bounds, to: nil))
    }
  }

  override func accessibilityPerformPress() -> Bool {
    let cell = cell, owner = owner, target = ObjectIdentifier(self), id = itemID
    return onMainThread(false) {
      guard let cell = cell.object, let owner = owner.object,
            cell.pressTarget.map(ObjectIdentifier.init) == target, cell.itemID == id else { return false }
      return owner.activateFromAccessibility(cell, itemID: id)
    }
  }
}

/// Captures a click's item ID before AppKit enters its tracking loop.
final class HistoryTableView: NSTableView {
  var onContextMenu: ((ItemID) -> NSMenu?)?
  /// The item row under the pointer changed; `nil` for a heading or off the list.
  var onHoverRow: (((row: Int, id: ItemID)?, Bool) -> Void)?
  fileprivate private(set) var pressedItem: (id: ItemID, flags: NSEvent.ModifierFlags)?
  private var rowTracking: NSTrackingArea?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let rowTracking { removeTrackingArea(rowTracking) }
    // Events arrive only while the pointer moves over the list: no idle cost.
    let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways,
                                                     .inVisibleRect], owner: self, userInfo: nil)
    rowTracking = area
    addTrackingArea(area)
  }

  override func mouseMoved(with event: NSEvent) {
    super.mouseMoved(with: event)
    reportHover(at: event.locationInWindow)
  }

  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    reportHover(at: event.locationInWindow, selects: false)
  }

  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    onHoverRow?(nil, false)
  }

  override func scrollWheel(with event: NSEvent) {
    super.scrollWheel(with: event)
    // Scrolling moves a different row under a still pointer.
    if let window { reportHover(at: window.mouseLocationOutsideOfEventStream) }
  }

  private func reportHover(at point: NSPoint, selects: Bool = true) {
    guard let onHoverRow else { return }
    let local = convert(point, from: nil)
    let row = row(at: local)
    if visibleRect.contains(local), row >= 0,
       let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell, let id = cell.itemID {
      onHoverRow((row, id), selects)
    } else {
      onHoverRow(nil, false)
    }
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    let row = row(at: convert(event.locationInWindow, from: nil))
    guard row >= 0, let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell,
          let id = cell.itemID else { return nil }
    return onContextMenu?(id)
  }

  override func mouseDown(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    let row = row(at: point)
    if row >= 0,
       let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? HistoryCell,
       let id = cell.itemID {
      // AppKit's tracking loop can run a capture refresh before dispatching the action.
      pressedItem = (id, event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    }
    defer { pressedItem = nil }
    super.mouseDown(with: event)
  }

}

/// Fixed-height rows backed by one display window around the viewport.
@MainActor
final class TextListController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
  private(set) var table = HistoryTableView()
  let scrollView = NSScrollView()
  private let history: HistoryPanelRows
  private var slots = QuickSlots()
  private var searchRows: [SearchDisplayRow]?
  private let noMatches = NSTextField(labelWithString: "No text matches")
  private var rowCount: Int { searchRows?.count ?? history.count }
  /// True while the rows on screen are the previous answer of a search that is still running.
  private(set) var isStale = false
  private var labelBeforeStale: String?

  /// Dims the kept rows to 0.55 and labels the list for VoiceOver; `false` restores both.
  /// Nothing happens for an empty list. Opacity only: no animation, so Reduce Motion is the same.
  func setStale(_ stale: Bool) {
    guard stale != isStale else { return }
    if stale {
      guard rowCount > 0 else { return }
      labelBeforeStale = scrollView.accessibilityLabel()
      scrollView.alphaValue = 0.55
      scrollView.setAccessibilityLabel("Search still running")
    } else {
      scrollView.alphaValue = 1
      scrollView.setAccessibilityLabel(labelBeforeStale)
      labelBeforeStale = nil
    }
    isStale = stale
  }

  /// Empty-state message currently visible in the text panel, or `nil` when hidden.
  var emptyStateText: String? { noMatches.isHidden ? nil : noMatches.stringValue }
  private var selectedID: ItemID?
  /// The user chose a row with the keyboard or pointer since the panel opened.
  private(set) var userHasMoved = false
  private var applyingSnapshot = false
  /// Scroll position kept across a release that a successful delete caused.
  private var pendingScrollY: CGFloat?
  private var scrollRefreshScheduled = false
  /// Click on a row: an explicit choice, activated at once.
  var onActivate: ((ItemID, NSEvent.ModifierFlags) -> Void)?
  var onHoverItem: ((ItemID?, Bool) -> Void)?

  private let origins: ClipOrigins
  private let store: ClipStore

  init(store: ClipStore) {
    self.store = store
    history = HistoryPanelRows(store: store, panel: .text)
    origins = ClipOrigins(store: store)
    super.init()
    origins.onResolve = { [weak self] ids in self?.showOrigins(ids) }
    configureTable(table)
    scrollView.documentView = table
    scrollView.setAccessibilityLabel("Text history")
    scrollView.hasVerticalScroller = true
    scrollView.drawsBackground = false
    scrollView.autohidesScrollers = true
    noMatches.isHidden = true
    applyPanelLabelScrim(noMatches)
    noMatches.textColor = NSColor(PanelBackgroundPalette.secondary)
    noMatches.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(noMatches)
    NSLayoutConstraint.activate([
      noMatches.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
      noMatches.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
    ])
    scrollView.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(
      self, selector: #selector(boundsDidChange), name: NSView.boundsDidChangeNotification,
      object: scrollView.contentView
    )
  }

  func reload(pins: PinHistoryProjection = PinHistoryProjection(), slots: QuickSlots = QuickSlots()) {
    userHasMoved = false
    self.slots = slots
    let keptScrollY = pendingScrollY
    pendingScrollY = nil
    guard let snapshot = try? history.reload(using: pins) else {
      releaseWindow()
      return
    }
    apply(snapshot, offset: 0)
    if let keptScrollY, history.count > 0 {
      let clip = scrollView.contentView
      var bounds = clip.bounds
      bounds.origin.y = keptScrollY
      clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
      scrollView.reflectScrolledClipView(clip)
    }
  }

  func reloadAfterCapture(keepSelection: Bool = false, pins: PinHistoryProjection? = nil, slots: QuickSlots? = nil) {
    guard searchRows == nil else { return }
    if let slots { self.slots = slots }
    let visible = scrollView.contentView.documentVisibleRect
    let firstRow = visibleRows()?.lowerBound ?? 0
    let offset = history.count == 0 ? 0 : visible.minY - table.rect(ofRow: firstRow).minY
    guard let snapshot = try? history.reload(
      using: pins ?? history.projection, firstVisible: firstRow, atTop: visible.minY <= 0,
      preserving: userHasMoved || keepSelection ? selectedID : nil, selectedRowHint: table.selectedRow
    ) else {
      return
    }
    apply(snapshot, offset: offset)
  }

  private func apply(_ snapshot: HistoryPanelRows.Restoration, offset: CGFloat) {
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    searchRows = nil
    origins.recheck()
    noMatches.isHidden = true
    selectedID = snapshot.selectedID

    table.allowsEmptySelection = snapshot.selectedRow == nil
    table.reloadData()
    if let row = snapshot.selectedRow {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    } else {
      table.deselectAll(nil)
    }
    table.layoutSubtreeIfNeeded()

    let clip = scrollView.contentView
    var bounds = clip.bounds
    bounds.origin.y = history.count == 0 ? 0 : table.rect(ofRow: snapshot.firstVisibleRow).minY + offset
    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    scrollView.reflectScrolledClipView(clip)
  }

  func showSearch(_ page: SearchResultPage, loading: Bool = false, slots: QuickSlots? = nil,
                  keeping preferred: ItemID? = nil) {
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    if let slots { self.slots = slots }
    pendingScrollY = nil
    history.reset()
    let rows = page.rows
    searchRows = rows
    selectedID = preferred.flatMap { page.contains($0) ? $0 : nil } ?? page.preferred?.id
    noMatches.isHidden = loading || !rows.isEmpty
    table.allowsEmptySelection = selectedID == nil
    table.reloadData()
    if let selectedID, let row = rows.firstIndex(where: { $0.match?.id == selectedID }) {
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
      table.scrollRowToVisible(row)
    } else {
      table.deselectAll(nil)
    }
  }

  /// The queue or the selection changed: rows already on screen follow, without a reload.
  func showQueue() {
    table.enumerateAvailableRowViews { rowView, row in
      (rowView.view(atColumn: 0) as? HistoryCell)?.showQueue(selected: row == self.table.selectedRow)
    }
  }

  func updateSlots(_ slots: QuickSlots) {
    self.slots = slots
    if let visible = visibleRows() {
      table.reloadData(forRowIndexes: IndexSet(integersIn: visible), columnIndexes: IndexSet(integer: 0))
    }
  }

  /// `keepingScroll` keeps the scroll position for the next `reload(pins:)`,
  /// so deleting one row does not jump the list back to the top.
  func releaseWindow(keepingScroll: Bool = false) {
    pendingScrollY = keepingScroll && searchRows == nil ? scrollView.contentView.bounds.origin.y : nil
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    history.reset()
    searchRows = nil
    noMatches.isHidden = true
    selectedID = nil
    table.reloadData()
    table.layoutSubtreeIfNeeded()
  }

  /// Fills in the kind and app of rows already on screen without reloading them.
  private func showOrigins(_ ids: [ItemID]) {
    let ids = Set(ids)
    table.enumerateAvailableRowViews { rowView, _ in
      guard let cell = rowView.view(atColumn: 0) as? HistoryCell, let id = cell.itemID, ids.contains(id), let origin = self.origins.origin(id) else { return }
      cell.showOrigin(origin.category, app: self.slots.badge(for: id) == nil ? origin.app : nil)
    }
  }

  private func configureTable(_ view: HistoryTableView) {
    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
    view.addTableColumn(column)
    view.headerView = nil
    view.rowHeight = 43
    view.usesAutomaticRowHeights = false
    view.allowsMultipleSelection = false  // ⌘/⇧-click keep their meaning (review fix 6)
    view.allowsEmptySelection = false
    view.backgroundColor = .clear
    view.setAccessibilityLabel("Text history")
    view.style = .plain
    view.selectionHighlightStyle = .none
    view.intercellSpacing = NSSize(width: 0, height: 0)
    view.dataSource = self
    view.delegate = self
    view.target = self
    view.action = #selector(clicked)
    view.onHoverRow = { [weak self] hit, selects in
      guard let self, !applyingSnapshot else { return }
      if selects, let hit, table.selectedRow != hit.row {
        table.selectRowIndexes(IndexSet(integer: hit.row), byExtendingSelection: false)
      }
      onHoverItem?(hit?.id, selects)
    }
  }

  /// Replaces the idle table view after prolonged close so AppKit's internal row/cell reuse
  /// pools deallocate cleanly instead of pinning fragmented malloc pages.
  func purgeIdleViews() {
    guard rowCount == 0 else { return }
    let old = table
    let fresh = HistoryTableView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
    fresh.onContextMenu = old.onContextMenu
    old.onContextMenu = nil
    old.onHoverRow = nil
    old.dataSource = nil
    old.delegate = nil
    old.target = nil
    configureTable(fresh)
    table = fresh
    scrollView.documentView = fresh
    // A new column starts 100 pt wide and follows only later resizes of the table, so without
    // this every title after the first idle purge is cut to a few letters.
    fresh.sizeLastColumnToFit()
  }

  func moveSelection(by offset: Int) {
    guard rowCount > 0, offset != 0 else { return }
    var row = min(max(0, table.selectedRow + offset), rowCount - 1)
    while (0..<rowCount).contains(row), isHeading(row) { row += offset }
    guard (0..<rowCount).contains(row) else { return }
    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    table.scrollRowToVisible(row)
  }

  func tableViewSelectionDidChange(_ notification: Notification) {
    showQueue()
    guard !applyingSnapshot, (0..<rowCount).contains(table.selectedRow) else { return }
    userHasMoved = true
    let row = table.selectedRow
    if let searchRows { selectedID = searchRows[row].match?.id }
    else { selectedID = history.itemID(at: row) }
  }

  @objc private func boundsDidChange(_ notification: Notification) {
    guard !applyingSnapshot, searchRows == nil, history.count > 0, !scrollRefreshScheduled else { return }
    scrollRefreshScheduled = true
    // A bounds notification can arrive during table layout. Refresh on the next
    // run-loop turn, including while a scrollbar is tracking.
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      MainActor.assumeIsolated { self?.refreshVisibleWindow() }
    }
  }

  private func visibleRows() -> Range<Int>? {
    let range = table.rows(in: scrollView.contentView.documentVisibleRect)
    guard range.length > 0, (0..<rowCount).contains(range.location) else { return nil }
    return range.location..<min(NSMaxRange(range), rowCount)
  }

  private func refreshVisibleWindow() {
    scrollRefreshScheduled = false
    guard searchRows == nil, let visible = visibleRows(), history.refreshVisible(visible) else { return }
    table.reloadData(forRowIndexes: IndexSet(integersIn: visible), columnIndexes: IndexSet(integer: 0))
  }

  /// Mouse only: a real item captured on mouseDown and a valid clicked row. A bare action (a
  /// click on blank space or a heading) never activates. VoiceOver uses `HistoryPressTarget`.
  @objc private func clicked() {
    guard table.clickedRow >= 0, let pressed = table.pressedItem else { return }
    onActivate?(pressed.id, pressed.flags)
  }

  /// VoiceOver press from a cell's current `HistoryPressTarget`: activates that clip once, only
  /// while the cell still shows it in the current table (not a heading or a replaced table's cell).
  fileprivate func activateFromAccessibility(_ cell: HistoryCell, itemID id: ItemID) -> Bool {
    guard cell.itemID == id, cell.isDescendant(of: table) else { return false }
    let row = table.row(for: cell)
    guard (0..<rowCount).contains(row), !isHeading(row) else { return false }
    let current: ItemID?
    if let searchRows { current = searchRows[row].match?.id } else { current = history.itemID(at: row) }
    guard current == id else { return false }
    onActivate?(id, [])
    return true
  }

  /// The chosen row in words: the kind and title it shows, and its place in the list. Without the title when
  /// the clip is gone or turned out to be secret, which the rows here may not know yet, or when the store can't tell.
  func spokenSelection() async -> String? {
    let row = table.selectedRow
    guard (0..<rowCount).contains(row), !isHeading(row) else { return nil }
    let shown = searchRows.map { $0[row].match.map { ($0.id, $0.title) } } ?? history.row(at: row).flatMap { found in found.id.map { ($0, found.title) } }
    guard let (id, title) = shown else { return nil }
    let kind = origins.origin(id)?.category ?? .suggested(byTitle: title)
    let headings = searchRows.map { rows in rows.indices.filter { rows[$0].match == nil } } ?? history.headings
    let place = row + 1 - headings.count { $0 < row }
    let end = "\(place) of \(rowCount - headings.count)"
    // Off the main thread: a busy store makes the words late, never the keys.
    let isKept = await Task.detached { [store] in (try? store.clipsToForget([store.current(id).rawValue]))?.isEmpty == true }.value
    return isKept ? "\(kind.kindName), \(PanelPresentationHelpers.singleLineRowTitle(title).prefix(160)), \(end)" : "\(kind.kindName), \(end)"
  }

  /// The selected item now. A waiting Return reads it when it runs, not when it was pressed.
  var selectedItemID: ItemID? { selectedID }

  func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

  private func isHeading(_ row: Int) -> Bool {
    if let searchRows { return searchRows.indices.contains(row) && searchRows[row].match == nil }
    return history.headings.contains(row)
  }

  func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { isHeading(row) }

  func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
    (0..<rowCount).contains(row) && !isHeading(row)
  }

  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    let item: HistoryPanelRows.Row
    if let searchRows, searchRows.indices.contains(row) {
      switch searchRows[row] {
      case .heading(let label): item = HistoryPanelRows.Row(id: nil, title: label)
      case .item(let match): item = HistoryPanelRows.Row(id: match.id, title: match.title)
      }
    } else if let row = history.row(at: row) { item = row }
    else { return nil }
    let id = NSUserInterfaceItemIdentifier("row")
    let cell = tableView.makeView(withIdentifier: id, owner: nil) as? HistoryCell ?? {
      let cell = HistoryCell()
      cell.identifier = id
      let field = NSTextField(labelWithString: "")
      field.lineBreakMode = .byTruncatingTail
      field.maximumNumberOfLines = 1
      field.textColor = NSColor(PanelBackgroundPalette.primary)
      field.wantsLayer = true
      field.shadow = HistoryCell.sharedShadow
      field.font = .systemFont(ofSize: 14)
      cell.addSubview(field)
      cell.textField = field
      return cell
    }()
    cell.itemID = item.id
    cell.bindPressTarget(item.id, owner: self)
    cell.showBadge(item.id.flatMap(slots.badge(for:)))
    cell.isHeading = item.id == nil
    cell.showQueue(selected: row == tableView.selectedRow)
    cell.textField?.font = .systemFont(ofSize: 14, weight: item.id == nil ? .semibold : .regular)
    let origin = item.id.flatMap(origins.origin)
    cell.showOrigin(item.id == nil ? nil : origin?.category ?? .suggested(byTitle: item.title),
                    app: item.id.flatMap(slots.badge(for:)) == nil ? origin?.app : nil)
    // One line: collapse CR, LF, and tabs so rows stay fixed-height.
    cell.textField?.stringValue = PanelPresentationHelpers.singleLineRowTitle(item.title)
    cell.needsLayout = true
    return cell
  }
}
