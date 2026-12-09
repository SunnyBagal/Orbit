import AppKit
import ClipCore
import ImageIO
import UniformTypeIdentifiers

/// The side preview: a non-activating card beside the flush panels (issue 216).
///
/// It opens on Space / ⌘Y / right-click Preview, or after a short hover dwell on a text row,
/// and then retargets in place as the hovered row or the selection changes. One load runs at a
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
    var byteCount: Int
    var firstCopiedAt: Date
    var lastCopiedAt: Date
    var numberOfCopies: Int
  }

  struct Loaded: Sendable {
    var contents: Contents
    var metadata: Metadata?
  }

  private final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
  }

  static let cardSize = NSSize(width: 380, height: 360)

  private let panel = PreviewPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: true)
  private let store: ClipStore
  private(set) var target: ItemID?
  private var loadTask: Task<Void, Never>?
  private var controller: PreviewContentController?
  /// App names and icons looked up while this preview is open; dropped on close.
  private var apps: [String: PreviewContentController.AppInfo] = [:]
  private(set) var placement: PanelPresentationHelpers.PreviewPlacement?
  var isOpen: Bool { target != nil }
  var hostedController: NSViewController? { controller }
  /// The preview window's frame while open (card plus the gap to the panels), `nil` when closed.
  var onRegionChange: ((NSRect?) -> Void)?
  /// The pointer crossed the preview window's edge (screen coordinates).
  var onHoverBoundary: ((NSPoint) -> Void)?

  init(store: ClipStore) {
    self.store = store
    panel.title = "Preview"
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.hidesOnDeactivate = false
    panel.level = .statusBar
    panel.isMovable = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary,
                                .ignoresCycle]
  }

  /// Space, ⌘Y and the context menu: the same item again closes the preview.
  func toggle(_ id: ItemID, beside textPanel: NSWindow, imagePanel: NSRect) {
    if target == id { close() } else { show(id, beside: textPanel, imagePanel: imagePanel) }
  }

  /// Opens the preview, or retargets an open one in place without closing it.
  func show(_ id: ItemID, beside textPanel: NSWindow, imagePanel: NSRect) {
    guard textPanel.isVisible else { return }
    if isOpen {
      retarget(id)
      return
    }
    let screen = (textPanel.screen ?? NSScreen.main)?.visibleFrame ?? textPanel.frame
    let placement = PanelPresentationHelpers.previewPlacement(
      textPanel: textPanel.frame, imagePanel: imagePanel, visibleFrame: screen, size: Self.cardSize)
    self.placement = placement
    let controller = PreviewContentController()
    self.controller = controller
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
    textPanel.addChildWindow(panel, ordered: .above)
    panel.orderFrontRegardless()
    panel.invalidateShadow()
    onRegionChange?(placement.window)
    retarget(id)
  }

  /// Loads `id` into the open preview. The previous content stays until the new one arrives.
  func retarget(_ id: ItemID) {
    guard controller != nil, target != id else { return }
    target = id
    loadTask?.cancel()
    let scale = panel.parent?.backingScaleFactor ?? 2
    let pixels = NSSize(width: Self.cardSize.width * scale, height: Self.cardSize.height * scale)
    let store = self.store
    loadTask = Task.detached(priority: .userInitiated) { [weak self] in
      guard !Task.isCancelled else { return }
      let loaded = Self.load(store: store, id: id, pixels: pixels)
      guard !Task.isCancelled else { return }
      await self?.finish(loaded, for: id)
    }
  }

  private func finish(_ loaded: Loaded, for id: ItemID) {
    guard target == id, let controller else { return }
    loadTask = nil
    let app = loaded.metadata?.sourceApp.map(appInfo(for:))
    controller.show(loaded, app: app, scale: panel.parent?.backingScaleFactor ?? 2)
  }

  func close() {
    let wasOpen = isOpen
    target = nil
    placement = nil
    loadTask?.cancel()
    loadTask = nil
    apps.removeAll()
    panel.parent?.removeChildWindow(panel)
    panel.orderOut(nil)
    panel.contentView = nil
    controller = nil
    if wasOpen { onRegionChange?(nil) }
  }

  private func appInfo(for bundleID: String) -> PreviewContentController.AppInfo {
    if let known = apps[bundleID] { return known }
    let info: PreviewContentController.AppInfo
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      let name = (FileManager.default.displayName(atPath: url.path) as NSString).deletingPathExtension
      let icon = NSWorkspace.shared.icon(forFile: url.path)
      icon.size = NSSize(width: 14, height: 14)
      info = .init(name: name.isEmpty ? bundleID : name, icon: icon)
    } else {
      info = .init(name: bundleID, icon: nil)
    }
    apps[bundleID] = info
    return info
  }

  nonisolated static func load(store: ClipStore, id: ItemID, pixels: NSSize) -> Loaded {
    autoreleasepool {
      guard let summary = try? store.summary(id), let representations = try? store.representations(id),
            !Task.isCancelled else { return Loaded(contents: .unavailable, metadata: nil) }
      var metadata = Metadata(
        sourceApp: summary.sourceApp, dimensions: nil,
        byteCount: representations.reduce(0) { $0 + $1.data.count },
        firstCopiedAt: summary.firstCopiedAt, lastCopiedAt: summary.lastCopiedAt,
        numberOfCopies: summary.numberOfCopies)
      if summary.panel == .images {
        guard let original = representations.first(where: { UTType($0.type)?.conforms(to: .image) == true }),
              let decoded = downsample(original.data, to: pixels) else {
          return Loaded(contents: .unavailable, metadata: metadata)
        }
        metadata.dimensions = decoded.original
        return Loaded(contents: .image(decoded.image), metadata: metadata)
      }
      let text = TextExtraction.previewText(from: representations, fallbackTitle: summary.title)
      return Loaded(contents: .text(text), metadata: metadata)
    }
  }

  /// The image scaled to fit `pixels`, and its original oriented size in pixels.
  private nonisolated static func downsample(_ data: Data, to pixels: NSSize)
    -> (image: CGImage, original: CGSize?)? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, uncached) else { return nil }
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
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxSize)),
    ] as CFDictionary
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
    return (image: image, original: original)
  }
}

/// Opens the preview after the pointer rests on one row, then follows the pointer.
@MainActor
final class PreviewHoverDwell {
  private let dwell: TimeInterval
  private let isOpen: () -> Bool
  private let show: (ItemID) -> Void
  private var timer: Timer?
  private(set) var hovered: ItemID?

  init(dwell: TimeInterval = 0.6, isOpen: @escaping () -> Bool, show: @escaping (ItemID) -> Void) {
    self.dwell = dwell
    self.isOpen = isOpen
    self.show = show
  }

  /// The row under the pointer changed (`nil`: a heading, or off the list).
  func hover(_ id: ItemID?) {
    guard id != hovered else { return }
    hovered = id
    timer?.invalidate()
    timer = nil
    guard let id else { return }
    if isOpen() {
      show(id)
      return
    }
    let timer = Timer(timeInterval: dwell, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.hovered == id else { return }
        self.timer = nil
        self.show(id)
      }
    }
    self.timer = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  func cancel() {
    timer?.invalidate()
    timer = nil
    hovered = nil
  }
}

/// The card: frosted material, scrollable body, a divider and the metadata footer.
@MainActor
final class PreviewContentController: NSViewController {
  struct AppInfo {
    let name: String
    let icon: NSImage?
  }

  private let card = NSVisualEffectView()
  private let textScroll = NSTextView.scrollableTextView()
  private let imageView = NSImageView()
  private let message = NSTextField(labelWithString: "")
  private let spinner = NSProgressIndicator()
  private let divider = NSBox()
  private let footer = NSGridView()
  private(set) var isEmpty = true
  private(set) var footerLabels: [String] = []
  private var textView: NSTextView? { textScroll.documentView as? NSTextView }

  override func loadView() {
    card.frame = NSRect(origin: .zero, size: PreviewPopover.cardSize)
    card.material = .popover
    card.blendingMode = .behindWindow
    card.state = .active
    card.wantsLayer = true
    card.layer?.cornerRadius = 14
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    card.layer?.borderWidth = 1
    card.layer?.borderColor = NSColor.separatorColor.cgColor
    card.setAccessibilityLabel("Preview")
    view = card

    textScroll.drawsBackground = false
    textScroll.hasVerticalScroller = true
    textScroll.autohidesScrollers = true
    if let textView {
      textView.isEditable = false
      textView.isSelectable = false
      textView.drawsBackground = false
      textView.font = .systemFont(ofSize: 13)
      textView.textColor = .labelColor
      textView.textContainerInset = NSSize(width: 8, height: 10)
      textView.layoutManager?.allowsNonContiguousLayout = true
      textView.setAccessibilityLabel("Text preview")
    }
    imageView.imageScaling = .scaleProportionallyDown
    imageView.setAccessibilityLabel("Image preview")
    message.textColor = .secondaryLabelColor
    message.alignment = .center
    spinner.style = .spinning
    spinner.controlSize = .small
    spinner.setAccessibilityLabel("Loading preview")
    divider.boxType = .separator
    footer.rowSpacing = 3
    footer.columnSpacing = 8
    footer.setContentHuggingPriority(.required, for: .vertical)

    for view in [textScroll, imageView, message, spinner, divider, footer] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
      card.addSubview(view)
    }
    let body = NSLayoutGuide()
    card.addLayoutGuide(body)
    NSLayoutConstraint.activate([
      body.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
      body.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 4),
      body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -4),
      body.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -6),
      divider.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
      divider.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
      divider.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),
      footer.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
      footer.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -12),
      footer.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
    ])
    for view in [textScroll, imageView] as [NSView] {
      NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: body.topAnchor),
        view.leadingAnchor.constraint(equalTo: body.leadingAnchor),
        view.trailingAnchor.constraint(equalTo: body.trailingAnchor),
        view.bottomAnchor.constraint(equalTo: body.bottomAnchor),
      ])
    }
    NSLayoutConstraint.activate([
      message.centerXAnchor.constraint(equalTo: body.centerXAnchor),
      message.centerYAnchor.constraint(equalTo: body.centerYAnchor),
      spinner.centerXAnchor.constraint(equalTo: body.centerXAnchor),
      spinner.centerYAnchor.constraint(equalTo: body.centerYAnchor),
    ])
    showLoading()
  }

  private func showLoading() {
    textScroll.isHidden = true
    imageView.isHidden = true
    message.isHidden = true
    divider.isHidden = true
    footer.isHidden = true
    spinner.isHidden = false
    spinner.startAnimation(nil)
  }

  func show(_ loaded: PreviewPopover.Loaded, app: AppInfo?, scale: CGFloat) {
    _ = view
    isEmpty = false
    spinner.stopAnimation(nil)
    spinner.isHidden = true
    textScroll.isHidden = true
    imageView.isHidden = true
    message.isHidden = true
    switch loaded.contents {
    case .text(let text):
      textView?.string = text
      textView?.scrollToBeginningOfDocument(nil)
      textScroll.isHidden = false
      imageView.image = nil
    case .image(let image):
      imageView.image = NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / scale,
                                                             height: CGFloat(image.height) / scale))
      imageView.isHidden = false
      textView?.string = ""
    case .unavailable:
      message.stringValue = "Preview unavailable"
      message.isHidden = false
      textView?.string = ""
      imageView.image = nil
    }
    showFooter(loaded.metadata, app: app)
  }

  private func showFooter(_ metadata: PreviewPopover.Metadata?, app: AppInfo?) {
    while footer.numberOfRows > 0 { footer.removeRow(at: 0) }
    footerLabels = []
    guard let metadata else {
      divider.isHidden = true
      footer.isHidden = true
      return
    }
    let dates = Date.FormatStyle(date: .abbreviated, time: .standard)
    var rows: [(String, NSView)] = []
    let appView: NSView
    if let app {
      let name = Self.value(app.name)
      if let icon = app.icon {
        let image = NSImageView(image: icon)
        image.setContentHuggingPriority(.required, for: .horizontal)
        appView = NSStackView(views: [image, name])
        (appView as? NSStackView)?.spacing = 4
      } else {
        appView = name
      }
    } else {
      appView = Self.value("Unknown")
    }
    rows.append(("Application:", appView))
    if let size = metadata.dimensions {
      rows.append(("Dimensions:", Self.value("\(Int(size.width))×\(Int(size.height))")))
    }
    rows.append(("Size:", Self.value(ByteCountFormatter.string(fromByteCount: Int64(metadata.byteCount),
                                                                countStyle: .file))))
    rows.append(("First copy time:", Self.value(metadata.firstCopiedAt.formatted(dates))))
    rows.append(("Last copy time:", Self.value(metadata.lastCopiedAt.formatted(dates))))
    rows.append(("Number of copies:", Self.value("\(metadata.numberOfCopies)")))
    for (label, value) in rows {
      let title = NSTextField(labelWithString: label)
      title.font = .systemFont(ofSize: 11)
      title.textColor = .secondaryLabelColor
      footer.addRow(with: [title, value])
      footerLabels.append(label)
    }
    divider.isHidden = false
    footer.isHidden = false
  }

  private static func value(_ text: String) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: 11)
    field.textColor = .labelColor
    field.lineBreakMode = .byTruncatingTail
    return field
  }
}
