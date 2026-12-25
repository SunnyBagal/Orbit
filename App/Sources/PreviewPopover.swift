import AppKit
import ClipCore
import ImageIO
import OSLog
import QuartzCore
import UniformTypeIdentifiers

/// The side preview: a non-activating card beside the flush panels (issue 216).
///
/// It opens on Space / ⌘Y / right-click Preview, or after a short hover dwell on a history item,
/// and then retargets in place as the hovered item or the selection changes. One load runs at a
/// time off the main thread; the latest request wins. Everything it decoded or built is
/// released on close.
@MainActor
final class PreviewPopover {
  enum Contents: Sendable {
    case image(CGImage)
    case text(String)
    case unavailable
  }

  /// Shape-only facts for the footer. Never logged.
  struct Metadata: Sendable, Equatable {
    var sourceApp: String?
    var dimensions: CGSize?
    var imageFormat: String? = nil
    var byteCount: Int
    var firstCopiedAt: Date
    var lastCopiedAt: Date
    var numberOfCopies: Int
  }

  /// The source app's name and a 14 pt icon, resolved off the main thread.
  struct SourceApp: Sendable {
    var name: String
    /// 28×28 px (14 pt @2x), a standalone bitmap: the full-size icon reps are not kept.
    var icon: CGImage?
  }

  struct Loaded: Sendable {
    var contents: Contents
    var metadata: Metadata?
    var app: SourceApp?
  }

  /// Text shown in the card. Laying out 64 KB held the main thread ~33 ms per retarget;
  /// 16 KB is a few hundred lines, enough to check an item before pasting.
  nonisolated static let textLimit = 16 * 1024

  private final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
  }

  static let cardSize = NSSize(width: 380, height: 720)

  static func cardSize(for textPanel: NSRect, visibleFrame: NSRect) -> NSSize {
    let availableHeight = max(240, floor(textPanel.maxY - visibleFrame.minY - 8))
    return NSSize(width: cardSize.width, height: min(cardSize.height, textPanel.height, availableHeight))
  }

  private var panel: PreviewPanel?
  private let store: ClipStore
  private(set) var target: ItemID?
  private var loadTask: Task<Void, Never>?
  private var loadingGateTask: Task<Void, Never>?
  private var pendingLoad: (id: ItemID, pixels: NSSize)?
  /// Trackpad gestures while the preview is open: Orbit's panels never activate the app, so
  /// AppKit doesn't deliver a pinch to them.
  private lazy var gestures = TrackpadGestureTap { [weak self] event in self?.handleGesture(event) ?? false }
  /// One log line per open preview is enough to tell a missing pinch from a misplaced one.
  private var loggedPinch = false
  private let log = Logger(subsystem: "com.sunnybagal.orbit", category: "preview")
  /// A sharper copy of the shown image, decoded for pinch zoom.
  private var zoomTask: Task<Void, Never>?
  private var controller: PreviewContentController?
  private(set) var placement: PanelPresentationHelpers.PreviewPlacement?
  var isOpen: Bool { target != nil }
  /// A load for `target` is still running.
  var isLoading: Bool { isOpen && loadTask != nil }
  var hostedController: NSViewController? { controller }
  /// The preview window's frame while open (card plus the gap to the panels), `nil` when closed.
  var onRegionChange: ((NSRect?) -> Void)?
  /// The pointer crossed the preview window's edge (screen coordinates).
  var onHoverBoundary: ((NSPoint) -> Void)?

  init(store: ClipStore) {
    self.store = store
  }

  private static func makePanel(frame: NSRect) -> PreviewPanel {
    let panel = PreviewPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: true)
    panel.title = "Preview"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    panel.level = OrbitPanel.contentLevel
    panel.isMovable = false
    panel.collectionBehavior = OrbitPanel.transientSpaces
    return panel
  }

  /// Space, ⌘Y and the context menu: the same item again closes the preview.
  func toggle(_ id: ItemID, beside textPanel: NSWindow, imagePanel: NSRect, onLeftOf images: NSWindow? = nil) {
    if target == id { close() } else { show(id, beside: textPanel, imagePanel: imagePanel, onLeftOf: images) }
  }

  /// Opens beside the originating panel, or retargets in place on the same side.
  func show(_ id: ItemID, beside textPanel: NSWindow, imagePanel: NSRect, onLeftOf images: NSWindow? = nil) {
    let origin = images ?? textPanel
    guard origin.isVisible else { return }
    if panel?.parent === origin {
      retarget(id)
      return
    }
    let screen = (origin.screen ?? NSScreen.main)?.visibleFrame ?? origin.frame
    let targetSize = Self.cardSize(for: origin.frame, visibleFrame: screen)
    let placement = PanelPresentationHelpers.previewPlacement(
      textPanel: textPanel.frame, imagePanel: imagePanel, visibleFrame: screen,
      size: targetSize, preferLeft: images != nil)
    close()
    guard images == nil || placement.side == .left else { return }
    self.placement = placement
    let panel = Self.makePanel(frame: placement.window)
    self.panel = panel
    let controller = PreviewContentController()
    self.controller = controller
    controller.onNeedsResolution = { [weak self] pixels in self?.decodeForZoom(longestSide: pixels) }
    let container = NSView(frame: NSRect(origin: .zero, size: placement.window.size))
    let card = controller.view
    card.frame = placement.card.offsetBy(dx: -placement.window.minX, dy: -placement.window.minY)
    container.addSubview(card)
    let tracker = HoverTrackingView(frame: container.bounds)
    tracker.autoresizingMask = [.width, .height]
    tracker.onBoundary = { [weak self] point, _ in self?.onHoverBoundary?(point) }
    container.addSubview(tracker)
    panel.contentView = container
    panel.setFrame(placement.window, display: false)
    origin.addChildWindow(panel, ordered: .above)
    panel.orderFrontRegardless()
    panel.invalidateShadow()
    controller.animateEntrance(from: placement.side)
    loggedPinch = false
    let listening = gestures.start()
    log.notice("preview gestures: listening \(listening, privacy: .public)")
    onRegionChange?(placement.window)
    retarget(id)
  }

  /// Loads `id` into the open preview, hiding previous content while it loads.
  func retarget(_ id: ItemID) {
    guard let controller, target != id else { return }
    target = id
    zoomTask?.cancel()
    // Keep the current card for a short wait. Blank it and show the spinner only if the load is
    // still running then; if `finish` wins, it swaps once and cancels this wait.
    loadingGateTask?.cancel()
    if !controller.isEmpty {
      loadingGateTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(OrbitMotion.durationQuick))
        guard !Task.isCancelled, let self, target == id else { return }
        loadingGateTask = nil
        self.controller?.showLoading()
      }
    }
    loadTask?.cancel()
    let scale = panel?.parent?.backingScaleFactor ?? 2
    let cardSize = placement?.card.size ?? Self.cardSize
    // Decode to the image body, inside the card padding and above the footer.
    let pixels = NSSize(width: max(1, cardSize.width - 8) * scale,
                        height: max(1, cardSize.height - PreviewContentController.imageChromeHeight) * scale)
    pendingLoad = (id, pixels)
    startLoadIfIdle()
  }

  private func startLoadIfIdle() {
    guard loadTask == nil, let request = pendingLoad else { return }
    pendingLoad = nil
    let store = self.store
    // ImageIO cannot be interrupted mid-decode. Serialize loads and retain only the latest request.
    loadTask = Task.detached(priority: .userInitiated) { [weak self] in
      let loaded = Task.isCancelled ? nil : Self.load(store: store, id: request.id, pixels: request.pixels)
      await self?.finish(loaded, for: request.id)
    }
  }

  private func finish(_ loaded: Loaded?, for id: ItemID) {
    loadTask = nil
    defer { startLoadIfIdle() }
    guard !Task.isCancelled, target == id, let loaded, let controller else { return }
    loadingGateTask?.cancel()
    loadingGateTask = nil
    let app = loaded.app.map { app in
      PreviewContentController.AppInfo(
        name: app.name, icon: app.icon.map { NSImage(cgImage: $0, size: NSSize(width: 14, height: 14)) })
    } ?? loaded.metadata?.sourceApp.map { PreviewContentController.AppInfo(name: $0, icon: nil) }
    controller.show(loaded, app: app)
  }

  /// Zooms the image under the pointer; `false` leaves the event to whoever else wants it.
  @discardableResult
  func handleGesture(_ event: NSEvent, pointer: NSPoint = NSEvent.mouseLocation) -> Bool {
    guard let panel, let zoom = controller?.zoomView else { return false }
    let point = panel.convertPoint(fromScreen: pointer)
    let overImage = !zoom.isHidden && zoom.convert(zoom.bounds, to: nil).contains(point)
    if !loggedPinch {
      loggedPinch = true
      log.notice("preview gesture \(event.type.rawValue, privacy: .public): over image \(overImage, privacy: .public)")
    }
    guard overImage else { return false }
    switch event.type {
    case .magnify:
      zoom.magnify(by: event.magnification, atWindowPoint: point)
    case .smartMagnify:
      zoom.smartMagnify(atWindowPoint: point)
    default: return false
    }
    return true
  }

  /// Scrolls the text or moves the picture. False when the key can do nothing with what is shown.
  func move(_ key: PreviewKey) -> Bool {
    guard isOpen, let controller, !controller.isEmpty else { return false }
    if !controller.zoomView.isHidden { controller.zoomView.move(key); return true }
    guard !controller.textScrollView.isHidden, !key.zooms, key != .left, key != .right else { return false }
    key.scroll(controller.textScrollView)
    return true
  }

  /// Pinch zoom asked for more (or, back at fit, less) detail. Off the main thread and capped
  /// like the Library's; a decode for an item no longer shown is dropped.
  private func decodeForZoom(longestSide: Int) {
    zoomTask?.cancel()
    guard let id = target else { return }
    let store = self.store
    let side = CGFloat(max(64, min(longestSide, LibraryViewModel.maxZoomDecodePixels)))
    zoomTask = Task { [weak self] in
      let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
        autoreleasepool {
          guard let source = try? store.previewSource(id), let image = Self.imageSource(source) else { return nil }
          return Self.downsample(image, to: NSSize(width: side, height: side))?.image
        }
      }.value
      guard !Task.isCancelled, let self, target == id, let image else { return }
      controller?.showZoomDetail(image)
    }
  }

  func close() {
    let wasOpen = isOpen
    gestures.stop()
    zoomTask?.cancel()
    zoomTask = nil
    target = nil
    placement = nil
    loadTask?.cancel()
    loadingGateTask?.cancel()
    loadingGateTask = nil
    pendingLoad = nil
    controller?.clearImage()
    if let panel {
      panel.parent?.removeChildWindow(panel)
      panel.orderOut(nil)
      panel.contentView = nil
      panel.close()
    }
    panel = nil
    controller = nil
    if wasOpen { onRegionChange?(nil) }
  }

  /// Name and a small icon for `bundleID`, or `nil` when no app has that ID.
  nonisolated static func sourceApp(_ bundleID: String) -> SourceApp? {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
    let name = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
    let side = 28
    var icon: CGImage?
    let full = NSWorkspace.shared.icon(forFile: url.path)
    var rect = NSRect(x: 0, y: 0, width: side, height: side)
    if let source = full.cgImage(forProposedRect: &rect, context: nil, hints: nil),
       let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
      context.interpolationQuality = .high
      context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
      icon = context.makeImage()
    }
    return SourceApp(name: name.isEmpty ? bundleID : name, icon: icon)
  }

  nonisolated static func load(store: ClipStore, id: ItemID, pixels: NSSize) -> Loaded {
    autoreleasepool {
      // Reads only the formats the preview shows; an image is decoded from its file on disk.
      guard let summary = try? store.summary(id), let source = try? store.previewSource(id),
            !Task.isCancelled else { return Loaded(contents: .unavailable, metadata: nil) }
      var metadata = Metadata(
        sourceApp: summary.sourceApp, dimensions: nil,
        byteCount: source.byteCount,
        firstCopiedAt: summary.firstCopiedAt, lastCopiedAt: summary.lastCopiedAt,
        numberOfCopies: summary.numberOfCopies)
      if summary.panel == .images {
        metadata.imageFormat = "Image"
        let app = summary.sourceApp.flatMap(sourceApp)
        guard let imageSource = imageSource(source) else {
          return Loaded(contents: .unavailable, metadata: metadata, app: app)
        }
        if let type = CGImageSourceGetType(imageSource), let format = UTType(type as String)?.preferredFilenameExtension {
          metadata.imageFormat = format.uppercased()
        }
        guard !Task.isCancelled, let decoded = downsample(imageSource, to: pixels) else {
          return Loaded(contents: .unavailable, metadata: metadata, app: app)
        }
        metadata.dimensions = decoded.original
        return Loaded(contents: .image(decoded.image), metadata: metadata, app: app)
      }
      guard !Task.isCancelled else { return Loaded(contents: .unavailable, metadata: nil) }
      let text = TextExtraction.previewText(from: source.textRepresentations, fallbackTitle: summary.title, limit: textLimit)
      return Loaded(contents: .text(text), metadata: metadata, app: summary.sourceApp.flatMap(sourceApp))
    }
  }

  private nonisolated static func imageSource(_ source: PreviewSource) -> CGImageSource? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    if let url = source.imageURL { return CGImageSourceCreateWithURL(url as CFURL, uncached) }
    if let data = source.imageData { return CGImageSourceCreateWithData(data as CFData, uncached) }
    return nil
  }

  /// The image scaled to fit `pixels`, and its original oriented size in pixels.
  private nonisolated static func downsample(_ source: CGImageSource, to pixels: NSSize)
    -> (image: CGImage, original: CGSize?)? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, uncached) as? [CFString: Any]
    var maxSize = max(pixels.width, pixels.height)
    var original: CGSize?
    if let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
       let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, width > 0, height > 0 {
      let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
      let oriented = (5...8).contains(orientation) ? NSSize(width: height, height: width)
        : NSSize(width: width, height: height)
      original = oriented
      maxSize = min(1, pixels.width / oriented.width, pixels.height / oriented.height)
        * max(oriented.width, oriented.height)
    }
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCache: false,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxSize)),
    ] as CFDictionary
    guard PictureLimit.allows(source), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
    return (image: image, original: original)
  }
}

/// Whether the pointer is on its way to the open preview, judged from its recent movement.
struct PreviewPointerTravel {
  private var last: NSPoint?
  private var drift = NSPoint.zero

  /// Call with each pointer position; smooths over a few events so one jittery one doesn't count.
  mutating func update(_ point: NSPoint, toward placement: PanelPresentationHelpers.PreviewPlacement?) -> Bool {
    if let last {
      drift.x = drift.x * 0.6 + (point.x - last.x) * 0.4
      drift.y = drift.y * 0.6 + (point.y - last.y) * 0.4
    }
    last = point
    guard let placement else { return false }
    let closing = switch placement.side {
    case .left: -drift.x
    case .right: drift.x
    case .overlapping: CGFloat.zero
    }
    // Up to about 63° off the horizontal still counts: the card is as tall as the panel.
    return closing > 0.5 && closing * 2 > abs(drift.y)
  }
}

/// Opens the preview after the pointer rests on one row, then follows the pointer. A pointer that
/// only passes over the rows, however slowly, is not at rest.
@MainActor
final class PreviewHoverDwell {
  /// The rest before the first preview opens.
  static let firstRest: TimeInterval = 0.6
  private let dwell: TimeInterval
  private let retargetDelay: TimeInterval
  private let isOpen: () -> Bool
  private let show: (ItemID) -> Void
  /// At rest: no further than this in the last part of the wait.
  private static let stillness: CGFloat = 3
  private var settle: TimeInterval { min(0.1, dwell / 3) }
  private let wait: Wait
  private let pointer: () -> NSPoint
  private var stopWaiting: (() -> Void)?
  private(set) var hovered: ItemID?
  private let travelDelay: TimeInterval

  /// Runs the work after a time, unless the closure it returns is called first. Probes bring their own clock.
  typealias Wait = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void
  static let timer: Wait = { delay, work in
    let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { work() } }
    RunLoop.main.add(timer, forMode: .common)
    return { timer.invalidate() }
  }

  /// `retargetDelay`: once open, the preview follows a row the pointer stays on this long,
  /// so a fast sweep over many rows loads only where it stops. `travelDelay` replaces it while
  /// the pointer heads for the open preview, so items crossed on the way don't replace it.
  /// Leaving the items keeps the preview: it closes with the panels.
  init(dwell: TimeInterval = PreviewHoverDwell.firstRest, retargetDelay: TimeInterval = 0.08, travelDelay: TimeInterval = 0.4,
       wait: @escaping Wait = PreviewHoverDwell.timer,
       pointer: @escaping () -> NSPoint = { NSEvent.mouseLocation },
       isOpen: @escaping () -> Bool, show: @escaping (ItemID) -> Void) {
    self.dwell = dwell
    self.retargetDelay = retargetDelay
    self.isOpen = isOpen
    self.show = show
    self.travelDelay = travelDelay
    self.wait = wait
    self.pointer = pointer
  }

  /// The row under the pointer changed (`nil`: a heading, or off the list).
  func hover(_ id: ItemID?, towardPreview: Bool = false) {
    guard id != hovered else { return }
    hovered = id
    stopWaiting?()
    stopWaiting = nil
    guard let id else { return }
    if isOpen() {
      after(towardPreview ? travelDelay : retargetDelay, on: id) { $0.show(id) }
    } else {
      after(dwell - settle, on: id) { $0.showOnceStill(id, since: $0.pointer()) }
    }
  }

  private func showOnceStill(_ id: ItemID, since place: NSPoint) {
    after(settle, on: id) {
      let now = $0.pointer()
      if hypot(now.x - place.x, now.y - place.y) <= Self.stillness { $0.show(id) } else { $0.showOnceStill(id, since: now) }
    }
  }

  private func after(_ delay: TimeInterval, on id: ItemID, _ work: @escaping @MainActor (PreviewHoverDwell) -> Void) {
    stopWaiting = wait(delay) { [weak self] in
      guard let self, hovered == id else { return }
      stopWaiting = nil
      work(self)
    }
  }

  func cancel(keepingHover: Bool = false) {
    stopWaiting?()
    stopWaiting = nil
    if !keepingHover { hovered = nil }
  }
}

/// The card: the Graphite surface the notch panels use, a scrollable body, a divider and the
/// metadata footer.
@MainActor
final class PreviewContentController: NSViewController {
  struct AppInfo {
    let name: String
    let icon: NSImage?
  }

  /// Lays its subviews out by frame. The card uses no Auto Layout: an Auto Layout scroll view
  /// once fought the text view over its height and spun the main thread forever.
  private final class CardView: NSView {
    var onLayout: (() -> Void)?
    override func layout() {
      super.layout()
      onLayout?()
    }
  }

  /// Frame-only key/value metadata table. Explicit subview removal and column geometry
  /// avoid AppKit's `NSGridView.removeRow` subview-orphan bug and narrowed-card overlap.
  private final class FooterView: NSView {
    struct RowSpec {
      let label: String
      let value: String
      let icon: NSImage?
    }

    private struct RowViews {
      let label: NSTextField
      let icon: NSImageView?
      let value: NSTextField
    }

    static let rowHeight: CGFloat = 16
    static let rowSpacing: CGFloat = 3
    private static let columnSpacing: CGFloat = 8
    private static let iconSide: CGFloat = 14
    private static let iconSpacing: CGFloat = 4

    private var rows: [RowViews] = []

    var requiredHeight: CGFloat {
      guard !rows.isEmpty else { return 0 }
      return CGFloat(rows.count) * Self.rowHeight + CGFloat(rows.count - 1) * Self.rowSpacing
    }

    func update(_ specs: [RowSpec]) {
      subviews.forEach { $0.removeFromSuperview() }
      rows.removeAll(keepingCapacity: true)
      for spec in specs {
        let label = Self.makeField(spec.label, color: NSColor(PanelBackgroundPalette.secondary))
        let value = Self.makeField(spec.value, color: NSColor(PanelBackgroundPalette.primary))
        let iconView: NSImageView? = spec.icon.map { icon in
          let view = NSImageView(image: icon)
          view.imageScaling = .scaleProportionallyDown
          view.translatesAutoresizingMaskIntoConstraints = true
          view.autoresizingMask = []
          addSubview(view)
          return view
        }
        addSubview(label)
        addSubview(value)
        rows.append(RowViews(label: label, icon: iconView, value: value))
      }
      layoutRows(width: bounds.width)
    }

    override func layout() {
      super.layout()
      layoutRows(width: bounds.width)
    }

    func layoutRows(width: CGFloat) {
      let totalWidth = max(0, width)
      let totalHeight = requiredHeight
      guard !rows.isEmpty else { return }
      let measuredLabelWidth = rows.reduce(CGFloat(0)) { partial, row in
        max(partial, ceil(row.label.fittingSize.width))
      }
      let labelWidth = min(measuredLabelWidth, max(0, floor(totalWidth * 0.55)))
      let baseValueX = labelWidth > 0 ? labelWidth + Self.columnSpacing : 0
      for (index, row) in rows.enumerated() {
        let rowY = totalHeight - Self.rowHeight - CGFloat(index) * (Self.rowHeight + Self.rowSpacing)
        let labelHeight = min(Self.rowHeight, ceil(row.label.fittingSize.height))
        let valueHeight = min(Self.rowHeight, ceil(row.value.fittingSize.height))
        row.label.frame = NSRect(
          x: 0,
          y: rowY + floor((Self.rowHeight - labelHeight) / 2),
          width: labelWidth,
          height: labelHeight
        )
        var valueX = baseValueX
        if let icon = row.icon {
          let iconWidth = min(Self.iconSide, max(0, totalWidth - valueX))
          icon.frame = NSRect(
            x: valueX,
            y: rowY + floor((Self.rowHeight - Self.iconSide) / 2),
            width: iconWidth,
            height: Self.iconSide
          )
          valueX += iconWidth + (iconWidth > 0 ? Self.iconSpacing : 0)
        }
        row.value.frame = NSRect(
          x: valueX,
          y: rowY + floor((Self.rowHeight - valueHeight) / 2),
          width: max(0, totalWidth - valueX),
          height: valueHeight
        )
      }
    }

    private static func makeField(_ text: String, color: NSColor) -> NSTextField {
      let field = NSTextField(labelWithString: text)
      field.font = .systemFont(ofSize: 11)
      field.textColor = color
      field.lineBreakMode = .byTruncatingTail
      field.usesSingleLineMode = true
      field.maximumNumberOfLines = 1
      field.translatesAutoresizingMaskIntoConstraints = true
      field.autoresizingMask = []
      return field
    }
  }

  private let card = CardView()
  private let textScroll = NSScrollView()
  private let textView = NSTextView(usingTextLayoutManager: false)
  /// Pinch to zoom, two-finger scroll to pan, double-tap for actual size.
  private let imageView = ZoomableImageView()
  private var imagePixelSize: CGSize = .zero
  var onNeedsResolution: ((Int) -> Void)?
  /// The zoomable image body (probes zoom it).
  var zoomView: ZoomableImageView { imageView }
  static let cornerRadius: CGFloat = 22
  private static let imageRowCount = 7
  /// Everything in the card that isn't the image: padding, the divider and the image footer.
  static let imageChromeHeight: CGFloat = footerInset + CGFloat(imageRowCount) * FooterView.rowHeight
    + CGFloat(imageRowCount - 1) * FooterView.rowSpacing + 8 + 1 + 6 + 4
  private static let footerInset: CGFloat = 14
  private let message = NSTextField(labelWithString: "Preview unavailable")
  private let spinner = NSProgressIndicator()
  private let divider = NSBox()
  private let footer = FooterView()
  private(set) var isEmpty = true
  private(set) var footerLabels: [String] = []
  /// The text body's scroll view (probes scroll it).
  var textScrollView: NSScrollView { textScroll }
  /// The footer container (probes verify non-overlapping, leak-free rows).
  var footerView: NSView { footer }

  override func loadView() {
    card.frame = NSRect(origin: .zero, size: PreviewPopover.cardSize)
    // Black, like the panels and the drop card, with a faint ink border so it keeps its edge
    // on a dark desktop, and the dark appearance so system controls match.
    card.appearance = NSAppearance(named: .darkAqua)
    card.wantsLayer = true
    card.layer?.backgroundColor = NSColor(DropCardPalette.card).cgColor
    card.layer?.cornerRadius = Self.cornerRadius
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    card.layer?.borderWidth = 1
    card.layer?.borderColor = NSColor(PanelBackgroundPalette.ink.withAlpha(0.10)).cgColor
    card.setAccessibilityLabel("Preview")
    card.onLayout = { [weak self] in self?.layoutCard() }
    view = card

    // A plain TextKit 1 text view with contiguous layout: its height is exact, so it never
    // re-estimates itself while scrolling. The scroller never auto-hides, so the text width
    // can't flip as it appears and disappears.
    textScroll.drawsBackground = false
    textScroll.hasVerticalScroller = true
    textScroll.hasHorizontalScroller = false
    textScroll.autohidesScrollers = false
    textScroll.borderType = .noBorder
    textView.isEditable = false
    textView.isSelectable = false
    textView.drawsBackground = false
    textView.isRichText = false
    textView.font = .systemFont(ofSize: 13)
    textView.textColor = NSColor(PanelBackgroundPalette.primary)
    textView.textContainerInset = NSSize(width: 8, height: 10)
    textView.minSize = .zero
    textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.textContainer?.widthTracksTextView = true
    textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
    textView.layoutManager?.allowsNonContiguousLayout = false
    textView.setAccessibilityLabel("Text preview")
    textScroll.documentView = textView

    imageView.cornerRadius = Self.cornerRadius - 4
    imageView.onNeedsResolution = { [weak self] pixels in self?.onNeedsResolution?(pixels) }
    message.textColor = NSColor(PanelBackgroundPalette.secondary)
    message.alignment = .center
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.setAccessibilityLabel("Loading preview")
    divider.boxType = .separator

    for view in [textScroll, imageView, message, spinner, divider, footer] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = true
      view.autoresizingMask = []
      card.addSubview(view)
    }
    showLoading()
  }

  /// Footer at the bottom, a divider above it, the body filling the rest. Frames only.
  private func layoutCard() {
    let bounds = card.bounds
    var bodyBottom: CGFloat = 4
    if !footer.isHidden {
      let footerWidth = max(0, bounds.width - 2 * Self.footerInset)
      let footerHeight = footer.requiredHeight
      footer.frame = NSRect(x: Self.footerInset, y: Self.footerInset, width: footerWidth, height: footerHeight)
      footer.layoutRows(width: footerWidth)
      divider.frame = NSRect(x: Self.footerInset, y: footer.frame.maxY + 8, width: footerWidth, height: 1)
      bodyBottom = divider.frame.maxY + 6
    }
    let body = NSRect(x: 4, y: bodyBottom, width: max(0, bounds.width - 8),
                      height: max(0, bounds.height - 4 - bodyBottom))
    if textScroll.frame != body { textScroll.frame = body }
    let contentWidth = textScroll.contentSize.width
    if textView.frame.width != contentWidth {
      textView.setFrameSize(NSSize(width: contentWidth, height: textView.frame.height))
      textView.textContainer?.containerSize = NSSize(width: contentWidth, height: CGFloat.greatestFiniteMagnitude)
    }
    if imageView.frame != body { imageView.frame = body }
    message.sizeToFit()
    message.setFrameOrigin(NSPoint(x: (body.midX - message.frame.width / 2).rounded(),
                                   y: (body.midY - message.frame.height / 2).rounded()))
    spinner.frame = NSRect(x: (body.midX - 8).rounded(), y: (body.midY - 8).rounded(), width: 16, height: 16)
  }

  func showLoading() {
    isEmpty = true
    textScroll.isHidden = true
    imageView.isHidden = true
    message.isHidden = true
    divider.isHidden = true
    footer.isHidden = true
    spinner.isHidden = false
    spinner.startAnimation(nil)
  }

  func clearImage() {
    imagePixelSize = .zero
    imageView.setImage(nil, pixelSize: .zero)
  }

  /// Swaps in a sharper (or, back at fit, smaller) copy of the same image; the zoom stays put.
  func showZoomDetail(_ image: CGImage) {
    guard !imageView.isHidden, imagePixelSize != .zero else { return }
    imageView.setImage(image, pixelSize: imagePixelSize)
  }

  /// The card eases in from the panels' side. Reduce Motion: it just appears.
  func animateEntrance(from side: PanelPresentationHelpers.PreviewPlacement.Side) {
    guard !OrbitMotion.reduceMotion, let layer = view.layer else { return }
    let slide = CASpringAnimation(keyPath: "transform.translation.x")
    slide.fromValue = side == .left ? 18 : -18
    slide.toValue = 0
    slide.mass = 1
    slide.stiffness = 200
    slide.damping = 22.7
    slide.duration = min(slide.settlingDuration, 0.8)
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = 1
    fade.duration = 0.18
    fade.timingFunction = OrbitMotion.easeOut
    layer.add(slide, forKey: "preview-slide")
    layer.add(fade, forKey: "preview-fade")
  }

  func show(_ loaded: PreviewPopover.Loaded, app: AppInfo?) {
    _ = view
    isEmpty = false
    spinner.stopAnimation(nil)
    spinner.isHidden = true
    // Size the footer and body first, so the text is laid out once at its final width.
    showFooter(loaded.metadata, app: app)
    layoutCard()
    textScroll.isHidden = true
    imageView.isHidden = true
    message.isHidden = true
    switch loaded.contents {
    case .text(let text):
      textView.string = text
      textScroll.contentView.scroll(to: .zero)
      textScroll.reflectScrolledClipView(textScroll.contentView)
      // Redraw all of it: when the document keeps its height, AppKit can leave the last clip's lines.
      textView.needsDisplay = true
      textScroll.isHidden = false
      clearImage()
    case .image(let image):
      imagePixelSize = loaded.metadata?.dimensions ?? CGSize(width: image.width, height: image.height)
      imageView.setImage(image, pixelSize: imagePixelSize)
      imageView.resetToFit()
      imageView.isHidden = false
      textView.string = ""
    case .unavailable:
      message.isHidden = false
      textView.string = ""
      clearImage()
    }
  }

  private func showFooter(_ metadata: PreviewPopover.Metadata?, app: AppInfo?) {
    footerLabels = []
    guard let metadata else {
      footer.update([])
      divider.isHidden = true
      footer.isHidden = true
      return
    }
    let byteSize = ByteCountFormatter.string(fromByteCount: Int64(metadata.byteCount), countStyle: .file)
    let dates = Date.FormatStyle(date: .abbreviated, time: .standard)
    var specs: [FooterView.RowSpec] = [.init(label: "Application:", value: app?.name ?? "Unknown", icon: app?.icon)]
    if let format = metadata.imageFormat {
      let dimensions = metadata.dimensions.map { "\(Int($0.width))×\(Int($0.height))" } ?? "Unknown"
      specs.append(.init(label: "Dimensions:", value: dimensions, icon: nil))
      specs.append(.init(label: "Format:", value: format, icon: nil))
    }
    specs += [
      .init(label: "Size:", value: byteSize, icon: nil),
      .init(label: "First copy time:", value: metadata.firstCopiedAt.formatted(dates), icon: nil),
      .init(label: "Last copy time:", value: metadata.lastCopiedAt.formatted(dates), icon: nil),
      .init(label: "Number of copies:", value: "\(metadata.numberOfCopies)", icon: nil),
    ]
    footer.update(specs)
    footerLabels = specs.map(\.label)
    divider.isHidden = false
    footer.isHidden = false
  }
}
