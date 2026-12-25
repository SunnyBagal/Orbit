import AppKit
import ClipCore
import ImageIO
import os

/// Computes attributes only for the requested rows. Keeping a full layout cache would
/// make the image panel's footprint depend on history size.
final class ImageGridLayout: NSCollectionViewLayout {
  static let columns = 3
  /// The page margin outside, half the gutter at the seam, and the study's 1.17:1 tiles.
  private let leading: CGFloat = TextPanelLayout.outerInset
  private let trailing: CGFloat = TextPanelLayout.inset
  private let gap: CGFloat = 7
  private let headingHeight: CGFloat = 22
  var headings: [Int] = []

  private var width: CGFloat { collectionView?.bounds.width ?? 0 }
  private var count: Int { collectionView?.numberOfItems(inSection: 0) ?? 0 }
  private var side: CGFloat { max(1, (width - leading - trailing - 2 * gap) / 3) }
  private var height: CGFloat { (side / 1.17).rounded() }
  private var across: CGFloat { side + gap }
  private var stride: CGFloat { height + gap }

  override var collectionViewContentSize: NSSize {
    NSSize(width: width, height: count == 0 ? 0 : frame(at: count - 1).maxY + 1)
  }

  func frame(at index: Int) -> NSRect {
    var start = 0
    var top: CGFloat = 0
    for heading in headings {
      if index < heading { break }
      top += CGFloat((heading - start + Self.columns - 1) / Self.columns) * stride
      if index == heading {
        return NSRect(x: leading, y: top, width: max(1, width - leading - trailing), height: headingHeight)
      }
      start = heading + 1
      top += headingHeight + gap
    }
    let offset = index - start
    return NSRect(x: leading + CGFloat(offset % Self.columns) * across,
           y: top + CGFloat(offset / Self.columns) * stride,
           width: side, height: height)
  }

  func items(in rect: NSRect) -> Range<Int> {
    if !headings.isEmpty {
      let first = bound { self.frame(at: $0).maxY > rect.minY }
      return first..<max(first, bound { self.frame(at: $0).minY >= rect.maxY })
    }
    let first = max(0, Int(floor(rect.minY / stride))) * Self.columns
    let stop = max(0, Int(ceil(rect.maxY / stride))) * Self.columns
    return min(first, count)..<min(max(first, stop), count)
  }

  private func bound(where matches: (Int) -> Bool) -> Int {
    var lo = 0
    var hi = count
    while lo < hi {
      let middle = (lo + hi) / 2
      if matches(middle) { hi = middle } else { lo = middle + 1 }
    }
    return lo
  }

  override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
    items(in: rect).compactMap { index in
      let frame = frame(at: index)
      guard frame.intersects(rect) else { return nil }
      let attributes = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: index, section: 0))
      attributes.frame = frame
      return attributes
    }
  }

  override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
    guard indexPath.section == 0, (0..<count).contains(indexPath.item) else { return nil }
    let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
    attributes.frame = frame(at: indexPath.item)
    return attributes
  }

  override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
    newBounds.width != width
  }
}

final class ImageHistoryCollectionView: NSCollectionView {
  var onActivate: ((ItemID, NSEvent.ModifierFlags) -> Void)?
  var onContextMenu: ((ItemID) -> NSMenu?)?
  var onHoverTile: (((path: IndexPath, id: ItemID)?, Bool) -> Void)?
  private var tileTracking: NSTrackingArea?
  private var pressed: (id: ItemID, location: NSPoint, flags: NSEvent.ModifierFlags)?

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tileTracking { removeTrackingArea(tileTracking) }
    let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways,
                                                     .inVisibleRect], owner: self, userInfo: nil)
    tileTracking = area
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
    onHoverTile?(nil, false)
  }

  override func scrollWheel(with event: NSEvent) {
    super.scrollWheel(with: event)
    if let window { reportHover(at: window.mouseLocationOutsideOfEventStream) }
  }

  private func reportHover(at point: NSPoint, selects: Bool = true) {
    guard let onHoverTile else { return }
    let local = convert(point, from: nil)
    if visibleRect.contains(local), let path = indexPathForItem(at: local),
       let id = (item(at: path) as? ImageGridItem)?.itemID {
      onHoverTile((path, id), selects)
    } else {
      onHoverTile(nil, false)
    }
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)),
          let id = (item(at: path) as? ImageGridItem)?.itemID else { return nil }
    return onContextMenu?(id)
  }

  override func mouseDown(with event: NSEvent) {
    let location = event.locationInWindow
    if let path = indexPathForItem(at: convert(location, from: nil)),
       let id = (item(at: path) as? ImageGridItem)?.itemID {
      pressed = (id, location, event.modifierFlags.intersection(.deviceIndependentFlagsMask))
    } else {
      pressed = nil
      super.mouseDown(with: event)
    }
  }

  override func mouseUp(with event: NSEvent) {
    guard let pressed else { super.mouseUp(with: event); return }
    self.pressed = nil
    let dx = event.locationInWindow.x - pressed.location.x
    let dy = event.locationInWindow.y - pressed.location.y
    if dx * dx + dy * dy <= 16 { onActivate?(pressed.id, pressed.flags) }
  }

  func cancelPress() { pressed = nil }
}

private final class ImageGridHeading: NSCollectionViewItem {
  static let identifier = NSUserInterfaceItemIdentifier("image-search-heading")

  override func loadView() {
    let label = NSTextField(labelWithString: "")
    applyPanelLabelScrim(label)
    label.textColor = NSColor(PanelBackgroundPalette.primary)
    label.font = .systemFont(ofSize: 13, weight: .semibold)
    view = label
    textField = label
  }
}

/// One clip's VoiceOver button on an image tile (see `ImageGridItem.pressTarget`). Once the tile
/// shows another clip, or none, it answers nothing and does nothing.
@MainActor
final class ImagePressTarget: ClipPressTarget {
  let itemID: ItemID
  private let label: String
  private let item: MainThreadRef<ImageGridItem>

  fileprivate init(itemID: ItemID, title: String?, item: ImageGridItem) {
    self.itemID = itemID
    label = title.flatMap { $0.isEmpty ? nil : $0 } ?? "Image clip"
    self.item = MainThreadRef(item)
    super.init()
    setAccessibilityRole(.button)
  }

  /// `body` on the tile, only on the main thread and while this is still the tile's element.
  private nonisolated func whenCurrent<T: Sendable>(_ fallback: T, _ body: @MainActor (ImageGridItem) -> T) -> T {
    let item = item, target = ObjectIdentifier(self), id = itemID
    return onMainThread(fallback) {
      guard let item = item.object, item.pressTarget.map(ObjectIdentifier.init) == target, item.itemID == id
      else { return fallback }
      return body(item)
    }
  }

  override func accessibilityLabel() -> String? {
    let label = label
    return whenCurrent(nil) { _ in label }
  }
  override func isAccessibilitySelected() -> Bool { whenCurrent(false) { $0.isSelected } }
  override func accessibilityParent() -> Any? { whenCurrent(nil as ImageGridItem?) { $0 } }
  override func accessibilityFrame() -> NSRect {
    whenCurrent(.zero) { item in
      item.view.window?.convertToScreen(item.view.convert(item.view.bounds, to: nil)) ?? .zero
    }
  }
  override func accessibilityPerformPress() -> Bool {
    let id = itemID
    return whenCurrent(false) { $0.owner?.activateFromAccessibility($0, itemID: id) ?? false }
  }
}

final class ImageGridItem: NSCollectionViewItem {
  static let identifier = NSUserInterfaceItemIdentifier("image-tile")
  /// Single pre-tinted 2x Retina CGImage of the "photo" SF Symbol shared across all tiles,
  /// avoiding per-tile `NSImageView`/`NSImageCell` and CoreSVG allocations during scroll.
  private static let placeholderCGImage: CGImage? = {
    let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
      .applying(.init(paletteColors: [NSColor(PanelBackgroundPalette.primary)]))
    guard let symbol = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?
      .withSymbolConfiguration(config) else { return nil }
    var rect = NSRect(origin: .zero, size: NSSize(width: 36, height: 36))
    return symbol.cgImage(forProposedRect: &rect, context: nil, hints: nil)
  }()

  /// Renders a decoded thumbnail directly via `CALayer.contents` so tiles avoid per-tile
  /// `NSImageView`/`NSImageCell`/`NSControlGestureRecognizer` and RIP backing retention.
  private final class ThumbnailLayerView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      wantsLayer = true
      layerContentsRedrawPolicy = .never
      layer?.contentsGravity = .resizeAspectFill
      layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { nil }
    // AppKit's own answer is the nearest ancestor that is an element: the reused tile view.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
      onMainThread(nil as NSView?) { superview }?.accessibilityHitTest(point)
    }
    func setImage(_ image: NSImage?) {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      if let image {
        let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        layer?.contents = cg ?? image
      } else {
        layer?.contents = nil
      }
      CATransaction.commit()
    }
  }

  private final class TileRootView: NSView {
    var onLayout: (() -> Void)?
    var isSelectedProvider: (() -> Bool)?
    /// The tile's element now, and the one for the first clip this view ever showed.
    var pressTarget: ImagePressTarget? {
      didSet { firstTarget = firstTarget ?? pressTarget }
    }
    private var firstTarget: ImagePressTarget?
    override func layout() {
      super.layout()
      onLayout?()
    }
    override nonisolated func isAccessibilityElement() -> Bool { onMainThread(false) { true } }
    override nonisolated func accessibilityRole() -> NSAccessibility.Role? { onMainThread(nil) { .button } }
    override nonisolated func isAccessibilitySelected() -> Bool { onMainThread(false) { isSelectedProvider?() ?? false } }
    override nonisolated func accessibilityLabel() -> String? {
      onMainThread(nil) {
        if let label = super.accessibilityLabel(), !label.isEmpty { return label }
        return "Image clip"
      }
    }
    // This view is reused for other clips, so AX clients are given `pressTarget` instead (here
    // and in `ImageGridItem.accessibilityChildren`). Pressing the view itself reaches only the
    // first clip it showed, and does nothing once it has shown another.
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
      nonisolated(unsafe) var found: Any? // set and read on the main thread only
      onMainThread(()) { found = pressTarget ?? superview }
      return found
    }
    override nonisolated func accessibilityPerformPress() -> Bool {
      onMainThread(false) { firstTarget?.accessibilityPerformPress() ?? false }
    }
  }

  private let thumbnail = ThumbnailLayerView()
  private let placeholderLayer = CALayer()
  private var lazyBadge: PinSlotBadge?
  private var currentImage: NSImage?
  private(set) var itemID: ItemID?
  fileprivate weak var owner: ImageGridController?

  /// VoiceOver's button for the clip this tile shows now. The item and its view are reused, so a
  /// press through either would reach whichever clip took them. This one is bound to one clip and
  /// replaced on every `show`, so a press through an older one does nothing.
  private(set) var pressTarget: ImagePressTarget? {
    didSet { (view as? TileRootView)?.pressTarget = pressTarget }
  }

  /// AppKit's collection view lists this item as a group, with the reused view as its child. List
  /// the clip's button instead, then the view's own children (the pin badge's text). AppKit
  /// implements this on the item without declaring it, so there is no `override`.
  @objc nonisolated func accessibilityChildren() -> [Any]? {
    nonisolated(unsafe) var children: [Any]? // set and read on the main thread only
    onMainThread(()) { children = (pressTarget.map { [$0] } ?? []) + (view.accessibilityChildren() ?? []) }
    return children
  }
  var hasThumbnail: Bool { currentImage != nil }
  var isShowingPlaceholder: Bool { !placeholderLayer.isHidden }
  var thumbnailImage: NSImage? { currentImage }
  /// Exposed for tests verifying unpinned tiles allocate no `PinSlotBadge` subview.
  var hasAllocatedBadge: Bool { lazyBadge != nil }

  override var isSelected: Bool {
    didSet {
      if isViewLoaded { showRing(); showQueue() }
    }
  }

  private var queueButton: StudyButton?

  /// The add-to-queue button: on the picture the person is on, and on every one that is queued.
  func showQueue() {
    let queued = itemID.map { OrbitWorkspace.shared.data.queue.contains($0.rawValue) } ?? false
    let shows = itemID != nil && (isSelected || queued)
    if shows, queueButton == nil {
      let button = StudyButton.queueToggle(on: queued) { [weak self] in
        if let id = self?.itemID { OrbitWorkspace.shared.toggleQueued(id.rawValue) }
      }
      button.isHiddenFromVoiceOver = true // a held button would act on the next clip; ⌘E queues the selected one
      view.addSubview(button)
      queueButton = button
      view.needsLayout = true
    }
    queueButton?.showQueued(queued)
    queueButton?.isHidden = !shows
  }

  /// A hairline at rest; the pointed-at or selected picture gets the study's 2 pt white ring.
  private func showRing() {
    let ring = isSelected
    view.layer?.borderWidth = ring ? 2 : 1
    view.layer?.borderColor = (ring ? NSColor(PanelBackgroundPalette.selectedBorder) : .white.withAlphaComponent(0.13)).cgColor
  }

  override func loadView() {
    let root = TileRootView(frame: .zero)
    root.wantsLayer = true
    root.layerContentsRedrawPolicy = .never
    root.layer?.backgroundColor = NSColor(PanelBackgroundPalette.imagePlaceholder).cgColor
    root.layer?.cornerRadius = 10
    root.layer?.cornerCurve = .continuous
    root.layer?.masksToBounds = true
    root.onLayout = { [weak self] in self?.layoutSubviews() }
    root.isSelectedProvider = { [weak self] in self?.isSelected ?? false }
    view = root
    showRing()

    root.addSubview(thumbnail)

    placeholderLayer.contents = Self.placeholderCGImage
    placeholderLayer.contentsGravity = .resizeAspect
    placeholderLayer.contentsScale = 2
    root.layer?.addSublayer(placeholderLayer)
  }

  private func layoutSubviews() {
    let bounds = view.bounds
    thumbnail.frame = bounds
    let pSize = NSSize(width: 18, height: 18)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    placeholderLayer.frame = NSRect(
      x: floor((bounds.width - pSize.width) / 2),
      y: floor((bounds.height - pSize.height) / 2),
      width: pSize.width,
      height: pSize.height
    )
    CATransaction.commit()
    queueButton?.frame = NSRect(x: bounds.width - 28, y: bounds.height - 28, width: 22, height: 22)
    if let badge = lazyBadge {
      let badgeW: CGFloat = badge.isHidden ? 0 : PinSlotBadge.badgeSize.width
      let badgeH = PinSlotBadge.badgeSize.height
      badge.frame = NSRect(x: 6, y: max(0, bounds.height - 6 - badgeH), width: badgeW, height: badgeH)
    }
  }

  func show(id: ItemID?, title: String?, badge titleBadge: String? = nil) {
    itemID = id
    view.setAccessibilityLabel(title)
    pressTarget = id.map { ImagePressTarget(itemID: $0, title: title, item: self) }
    if let titleBadge {
      let b = lazyBadge ?? {
        let created = PinSlotBadge()
        view.addSubview(created)
        lazyBadge = created
        return created
      }()
      b.show(titleBadge)
    } else {
      lazyBadge?.show(nil)
    }
    showQueue()
    view.needsLayout = true
    showThumbnail(nil)
  }

  func showThumbnail(_ image: NSImage?) {
    currentImage = image
    thumbnail.setImage(image)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    placeholderLayer.isHidden = image != nil
    CATransaction.commit()
    view.layer?.backgroundColor = NSColor(image == nil ? PanelBackgroundPalette.imagePlaceholder
                                                     : PanelBackgroundPalette.imageTile).cgColor
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    owner = nil
    show(id: nil, title: nil)
  }
}

@MainActor
final class ImageGridController: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
  private(set) var collectionView = ImageHistoryCollectionView()
  let scrollView = NSScrollView()
  private let layout = ImageGridLayout()
  private let emptyLabel = NSTextField(labelWithString: "No images")
  private let store: ClipStore
  private let history: HistoryPanelRows
  private var slots = QuickSlots()
  private var searchRows: [SearchDisplayRow]?
  private var itemCount: Int { searchRows?.count ?? history.count }
  private var selectedIndex: Int?
  private(set) var selectedItemID: ItemID?
  private var selectionActive = false
  private var applyingSnapshot = false
  private var showing = false
  private var refreshScheduled = false
  /// True while the rows on screen are the previous answer of a search that is still running.
  private(set) var isStale = false
  private var labelBeforeStale: String?

  /// Dims the kept rows to 0.55 and labels the list for VoiceOver; `false` restores both.
  /// Nothing happens for an empty list. Opacity only: no animation, so Reduce Motion is the same.
  func setStale(_ stale: Bool) {
    guard stale != isStale else { return }
    if stale {
      guard itemCount > 0 else { return }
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

  /// Empty-state message currently visible in the images panel, or `nil` when hidden.
  var emptyStateText: String? { emptyLabel.isHidden ? nil : emptyLabel.stringValue }
  var onHoverItem: ((ItemID?, Bool) -> Void)?
  /// Fires after the idle eviction timer clears thumbnails and recycled tiles while closed.
  var onIdleEviction: (() -> Void)?

  private enum ThumbnailDecodeResult: Sendable {
    case decoded(CGImage)
    case pending
    case unavailable
  }

  private let thumbnails = NSCache<NSString, NSImage>()
  private let thumbnailEvictionDelay: TimeInterval
  nonisolated(unsafe) private var evictionTimer: Timer?
  nonisolated(unsafe) private var memoryPressure: DispatchSourceMemoryPressure?
  private var suspendedForPressure = false
  private var decodeInFlight = false
  private var attempted: Set<ItemID> = []
  nonisolated(unsafe) private var pendingThumbnails: [ItemID: Task<Void, Never>] = [:]
  private var thumbnailGeneration = 0
  private let signposter = OSSignposter(subsystem: "com.sunnybagal.orbit", category: "performance")
  private var initialThumbnails: (state: OSSignpostIntervalState, ids: Set<ItemID>)?

  init(store: ClipStore, thumbnailEvictionDelay: TimeInterval = 60) {
    self.store = store
    self.thumbnailEvictionDelay = thumbnailEvictionDelay
    history = HistoryPanelRows(store: store, panel: .images)
    super.init()
    thumbnails.totalCostLimit = 20 * 1_024 * 1_024
    configureCollectionView(collectionView)
    scrollView.documentView = collectionView
    scrollView.setAccessibilityLabel("Image history")
    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = true
    scrollView.autohidesScrollers = true

    applyPanelLabelScrim(emptyLabel)
    emptyLabel.textColor = NSColor(PanelBackgroundPalette.secondary)
    emptyLabel.translatesAutoresizingMaskIntoConstraints = false
    emptyLabel.isHidden = true
    scrollView.addSubview(emptyLabel)
    NSLayoutConstraint.activate([
      emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
      emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
    ])

    scrollView.contentView.postsBoundsChangedNotifications = true
    NotificationCenter.default.addObserver(self, selector: #selector(boundsDidChange),
      name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    pressure.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.handleMemoryPressure() } }
    pressure.activate()
    memoryPressure = pressure
  }

  deinit {
    evictionTimer?.invalidate()
    memoryPressure?.cancel()
    pendingThumbnails.values.forEach { $0.cancel() }
  }

  func reload(pins: PinHistoryProjection = PinHistoryProjection(), slots: QuickSlots = QuickSlots()) {
    self.slots = slots
    if let snapshot = try? history.reload(using: pins) {
      apply(snapshot, offset: 0)
    }
  }

  func reloadAfterCapture(keepSelection: Bool, pins: PinHistoryProjection? = nil, slots: QuickSlots? = nil) {
    guard searchRows == nil else { return }
    if let slots { self.slots = slots }
    let visible = scrollView.contentView.documentVisibleRect
    let first = layout.items(in: visible).lowerBound
    if let snapshot = try? history.reload(
      using: pins ?? history.projection, firstVisible: first, atTop: visible.minY <= 0,
      preserving: keepSelection ? selectedItemID : nil, selectedRowHint: selectedIndex
    ) {
      apply(snapshot, offset: visible.minY <= 0 ? 0 : visible.minY - layout.frame(at: first).minY)
    }
  }

  private func apply(_ snapshot: HistoryPanelRows.Restoration, offset: CGFloat) {
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    searchRows = nil
    layout.headings = history.headings
    selectedIndex = snapshot.selectedRow
    selectedItemID = snapshot.selectedID
    attempted.removeAll()
    cancelPendingThumbnails()
    emptyLabel.stringValue = "No images"
    emptyLabel.isHidden = itemCount > 0
    let targetY = snapshot.firstVisibleRow == 0 && offset == 0 ? 0
      : layout.frame(at: snapshot.firstVisibleRow).minY + offset
    reloadLayout(scrollingTo: targetY)
  }

  func showSearch(_ page: SearchResultPage, loading: Bool = false, slots: QuickSlots? = nil,
                  keeping preferred: ItemID? = nil) {
    applyingSnapshot = true
    defer { applyingSnapshot = false }
    if let slots { self.slots = slots }
    history.reset()
    let rows = page.rows
    searchRows = rows
    layout.headings = rows.indices.filter { rows[$0].match == nil }
    selectedItemID = preferred.flatMap { page.contains($0) ? $0 : nil } ?? page.preferred?.id
    selectedIndex = selectedItemID.flatMap { id in rows.firstIndex { $0.match?.id == id } }
    initialThumbnails = nil
    attempted.removeAll()
    cancelPendingThumbnails()
    emptyLabel.stringValue = "No images"
    emptyLabel.isHidden = loading || !rows.isEmpty
    reloadLayout(scrollingTo: 0)
    if let selectedIndex {
      collectionView.scrollToItems(at: [IndexPath(item: selectedIndex, section: 0)], scrollPosition: .nearestVerticalEdge)
    }
  }

  func updateSlots(_ slots: QuickSlots) {
    self.slots = slots
    let visible = collectionView.indexPathsForVisibleItems()
    collectionView.reloadItems(at: visible)
  }

  private func reloadLayout(scrollingTo targetY: CGFloat) {
    collectionView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: collectionView.frame.height))
    collectionView.reloadData()
    showSelection()
    collectionView.layoutSubtreeIfNeeded()
    let clip = scrollView.contentView
    var bounds = clip.bounds
    bounds.origin.y = targetY
    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
    scrollView.reflectScrolledClipView(clip)
    scheduleVisibleRefresh()
  }

  func panelDidAppear(waitingForHistory: Bool = false) {
    evictionTimer?.invalidate()
    evictionTimer = nil
    suspendedForPressure = false
    showing = true
    guard waitingForHistory || itemCount > 0 else { return }
    collectionView.layoutSubtreeIfNeeded()
    let ids = Set(visibleTiles().compactMap(\.itemID))
    if waitingForHistory || !ids.isEmpty {
      initialThumbnails = (signposter.beginInterval("VisibleThumbnails", id: signposter.makeSignpostID()), ids)
    }
    refreshVisible()
  }

  func panelDidClose() {
    guard showing || itemCount > 0 else { return }
    showing = false
    initialThumbnails = nil
    thumbnailGeneration += 1
    attempted.removeAll()
    cancelPendingThumbnails()
    collectionView.visibleItems().forEach { ($0 as? ImageGridItem)?.show(id: nil, title: nil) }
    collectionView.cancelPress()
    history.reset()
    searchRows = nil
    layout.headings = []
    selectedIndex = nil
    selectedItemID = nil
    emptyLabel.isHidden = true
    collectionView.reloadData()
    collectionView.layoutSubtreeIfNeeded()
    evictionTimer?.invalidate()
    let timer = Timer(timeInterval: thumbnailEvictionDelay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated { self?.evictIdleResources() }
    }
    RunLoop.main.add(timer, forMode: .common)
    evictionTimer = timer
  }

  private func configureCollectionView(_ view: ImageHistoryCollectionView) {
    view.collectionViewLayout = layout
    view.dataSource = self
    view.delegate = self
    view.onHoverTile = { [weak self] hit, selects in
      guard let self, !applyingSnapshot else { return }
      if selects, let hit, selectedIndex != hit.path.item || selectedItemID != hit.id {
        selectedIndex = hit.path.item
        selectedItemID = hit.id
        showSelection()
      }
      onHoverItem?(hit?.id, selects)
    }
    view.isSelectable = true
    view.allowsMultipleSelection = false
    view.backgroundColors = [.clear]
    view.setAccessibilityLabel("Image history")
    view.autoresizingMask = [.width]
    view.register(ImageGridItem.self, forItemWithIdentifier: ImageGridItem.identifier)
    view.register(ImageGridHeading.self, forItemWithIdentifier: ImageGridHeading.identifier)
  }

  /// Drops the thumbnail cache, and while closed replaces the idle collection view so
  /// AppKit's internal reuse pool releases all recycled `ImageGridItem` views.
  private func evictIdleResources() {
    clearThumbnails()
    if !showing {
      let old = collectionView
      let fresh = ImageHistoryCollectionView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
      fresh.onActivate = old.onActivate
      fresh.onContextMenu = old.onContextMenu
      old.onActivate = nil
      old.onContextMenu = nil
      old.onHoverTile = nil
      old.dataSource = nil
      old.delegate = nil
      configureCollectionView(fresh)
      collectionView = fresh
      scrollView.documentView = fresh
    }
    onIdleEviction?()
  }

  func handleMemoryPressure() {
    suspendedForPressure = true
    clearThumbnails()
  }

  /// Drops cached thumbnails, stale selections, and displayed items immediately after Clear History / Clear All.
  func clearAfterHistoryReset() {
    clearThumbnails()
    collectionView.cancelPress()
    history.reset()
    searchRows = nil
    layout.headings = []
    selectedIndex = nil
    selectedItemID = nil
    emptyLabel.stringValue = "No images"
    emptyLabel.isHidden = !showing
    collectionView.reloadData()
  }

  private func clearThumbnails() {
    thumbnailGeneration += 1
    initialThumbnails = nil
    attempted.removeAll()
    cancelPendingThumbnails()
    thumbnails.removeAllObjects()
    visibleTiles().forEach { $0.showThumbnail(nil) }
  }

  func setSelectionActive(_ active: Bool) {
    guard selectionActive != active else { return }
    selectionActive = active
    showSelection()
  }

  func moveSelection(by offset: Int) {
    guard itemCount > 0, offset != 0 else { return }
    var index = min(max(0, (selectedIndex ?? -1) + offset), itemCount - 1)
    while layout.headings.contains(index) { index += offset }
    guard (0..<itemCount).contains(index) else { return }
    let id = searchRows?[index].match?.id ?? history.itemID(at: index)
    guard let id else { return }
    selectedIndex = index
    selectedItemID = id
    showSelection()
    collectionView.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .nearestVerticalEdge)
  }

  /// The chosen tile in words. A tile shows no title, so none is said.
  var spokenSelection: String? {
    guard let selectedIndex, (0..<itemCount).contains(selectedIndex) else { return nil }
    let place = selectedIndex + 1 - layout.headings.count { $0 < selectedIndex }
    return "Image, \(place) of \(itemCount - layout.headings.count)"
  }

  /// The queue changed: tiles already on screen follow.
  func showQueue() { collectionView.visibleItems().forEach { ($0 as? ImageGridItem)?.showQueue() } }

  private func showSelection() {
    collectionView.selectionIndexPaths = selectionActive
      ? Set(selectedIndex.map { [IndexPath(item: $0, section: 0)] } ?? []) : []
  }

  /// VoiceOver press from a tile's current `ImagePressTarget`: activates that clip once, only while
  /// the tile is in the grid and still shows it.
  fileprivate func activateFromAccessibility(_ item: ImageGridItem, itemID id: ItemID) -> Bool {
    guard item.itemID == id, let index = collectionView.indexPath(for: item)?.item, (0..<itemCount).contains(index),
          (searchRows.map { $0[index].match?.id } ?? history.itemID(at: index)) == id else { return false }
    collectionView.onActivate?(id, [])
    return true
  }

  func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
    itemCount
  }

  func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath)
    -> NSCollectionViewItem {
    let row: HistoryPanelRows.Row?
    if let searchRows, searchRows.indices.contains(path.item) {
      switch searchRows[path.item] {
      case .heading(let label): row = HistoryPanelRows.Row(id: nil, title: label)
      case .item(let match): row = HistoryPanelRows.Row(id: match.id, title: match.title)
      }
    } else { row = history.row(at: path.item) }
    if layout.headings.contains(path.item) {
      let heading = collectionView.makeItem(withIdentifier: ImageGridHeading.identifier, for: path)
      heading.textField?.stringValue = row?.title ?? ""
      return heading
    }
    let item = collectionView.makeItem(withIdentifier: ImageGridItem.identifier, for: path) as! ImageGridItem
    item.owner = self
    item.show(id: row?.id, title: row?.title, badge: row?.id.flatMap(slots.badge(for:)))
    if !suspendedForPressure, let id = row?.id {
      item.showThumbnail(thumbnails.object(forKey: id.rawValue as NSString))
    }
    return item
  }

  func collectionView(_ collectionView: NSCollectionView, shouldSelectItemsAt paths: Set<IndexPath>) -> Set<IndexPath> {
    paths.filter { (0..<itemCount).contains($0.item) && !layout.headings.contains($0.item) }
  }

  func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                      forRepresentedObjectAt indexPath: IndexPath) {
    scheduleVisibleRefresh()
  }

  func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                      forRepresentedObjectAt indexPath: IndexPath) {
    (item as? ImageGridItem)?.showThumbnail(nil)
  }

  @objc private func boundsDidChange(_ notification: Notification) {
    guard !applyingSnapshot else { return }
    suspendedForPressure = false
    scheduleVisibleRefresh()
  }

  private func scheduleVisibleRefresh() {
    guard showing, !refreshScheduled else { return }
    refreshScheduled = true
    RunLoop.main.perform(inModes: [.common]) { [weak self] in
      MainActor.assumeIsolated { self?.refreshVisible() }
    }
  }

  private func visibleTiles() -> [ImageGridItem] {
    let visible = scrollView.contentView.documentVisibleRect
    return collectionView.visibleItems().compactMap { $0 as? ImageGridItem }.filter { $0.view.frame.intersects(visible) }
  }

  private func refreshVisible() {
    refreshScheduled = false
    guard showing else { return }
    let visible = layout.items(in: scrollView.contentView.documentVisibleRect)
    if searchRows == nil, history.refreshVisible(visible) {
      collectionView.reloadItems(at: Set(visible.map { IndexPath(item: $0, section: 0) }))
      collectionView.layoutSubtreeIfNeeded()
    }
    guard !suspendedForPressure else { return }
    let tiles = visibleTiles()
    let ids = Set(tiles.compactMap(\.itemID))
    attempted.formIntersection(ids)
    cancelPendingThumbnails(keeping: ids)
    for tile in tiles where !tile.hasThumbnail {
      if let id = tile.itemID, let cached = thumbnails.object(forKey: id.rawValue as NSString) {
        tile.showThumbnail(cached)
      }
    }
    if var initial = initialThumbnails {
      if initial.ids.isEmpty, !ids.isEmpty {
        initial.ids = ids
        initialThumbnails = initial
      }
      if !initial.ids.isSubset(of: ids) {
        initialThumbnails = nil
      } else if !initial.ids.isEmpty, initial.ids.isSubset(of: Set(tiles.filter(\.hasThumbnail).compactMap(\.itemID))) {
        signposter.endInterval("VisibleThumbnails", initial.state)
        initialThumbnails = nil
      }
    }
    guard !decodeInFlight,
          let next = tiles.first(where: { !$0.hasThumbnail && $0.itemID.map { !attempted.contains($0) } == true })?.itemID
    else { return }
    attempted.insert(next)
    decodeInFlight = true
    let generation = thumbnailGeneration
    let store = self.store
    Task { [weak self] in
      let result = await Task.detached(priority: .userInitiated) {
        Self.decodeThumbnail(in: store, id: next)
      }.value
      self?.thumbnailDecoded(result, id: next, generation: generation)
    }
  }

  private func thumbnailDecoded(_ result: ThumbnailDecodeResult, id: ItemID, generation: Int) {
    decodeInFlight = false
    if showing, thumbnailGeneration == generation {
      switch result {
      case .decoded(let image):
        let tiles = visibleTiles().filter { $0.itemID == id }
        if !tiles.isEmpty {
          let preview = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
          thumbnails.setObject(preview, forKey: id.rawValue as NSString, cost: image.width * image.height * 4)
          tiles.forEach { $0.showThumbnail(preview) }
        }
      case .pending:
        startWaitingForThumbnail(id, generation: generation)
      case .unavailable:
        break
      }
    }
    scheduleVisibleRefresh()
  }

  private func startWaitingForThumbnail(_ id: ItemID, generation: Int) {
    guard pendingThumbnails[id] == nil,
          visibleTiles().contains(where: { $0.itemID == id }) else { return }
    let store = self.store
    pendingThumbnails[id] = Task { [weak self] in
      let file = try? await store.waitForThumbnail(id)
      guard !Task.isCancelled else { return }
      self?.thumbnailGenerated(available: file != nil, id: id, generation: generation)
    }
  }

  private func thumbnailGenerated(available: Bool, id: ItemID, generation: Int) {
    pendingThumbnails.removeValue(forKey: id)
    guard showing, thumbnailGeneration == generation, available else { return }
    attempted.remove(id)
    scheduleVisibleRefresh()
  }

  private func cancelPendingThumbnails(keeping visibleIDs: Set<ItemID> = []) {
    for (id, task) in pendingThumbnails where !visibleIDs.contains(id) {
      task.cancel()
      pendingThumbnails.removeValue(forKey: id)
    }
  }

  private nonisolated static func decodeThumbnail(in store: ClipStore, id: ItemID) -> ThumbnailDecodeResult {
    switch (try? store.thumbnailLookup(id)) ?? .unavailable {
    case .ready(let file):
      let image = autoreleasepool { () -> CGImage? in
        // Keep kCGImageSourceShouldCache: true alongside ShouldCacheImmediately so ImageIO decodes
        // into a standard releasable CPU bitmap rather than leaving uncached owned-unmapped
        // CoreAnimation surfaces (~160 KiB/tile) attributed to footprint after close and eviction.
        let options = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
      }
      return image.map(ThumbnailDecodeResult.decoded) ?? .unavailable
    case .pending:
      return .pending
    case .unavailable:
      return .unavailable
    }
  }
}
