import Accelerate
import AppKit
import CoreVideo
import IOSurface
import os
import QuartzCore
import UniformTypeIdentifiers

/// A file-backed preview's display surface. The owner retains the item/file identity,
/// decodes off-main, and supplies only the resolution currently needed by this view.
@MainActor
final class ZoomableImageView: NSView {
  private let scrollView = ImageZoomScrollView()
  private let imageView = ImageZoomDocumentView()
  private var originalSize: CGSize = .zero
  private var decodedSize: CGSize = .zero
  private var hasImage = false
  /// Shows the picture as a surface: for a window that opens and closes often, so Core Animation keeps
  /// no copy of its own behind. The hover preview, reused for every clip, shows it as it came.
  var showsAsSurface = false
  /// The picture on show, for as long as it is, whether the layer holds it or a surface made from it.
  private var picture: CGImage?
  private var followsFit = true
  private var updatingGeometry = false
  private var lastBackingScale: CGFloat = 1
  private var resolutionTask: Task<Void, Never>?
  private var lastRequestedPixels = 0
  /// The displayed bitmap is a larger replacement delivered for zoom, not the
  /// owner's first downsample. Only such a bitmap is retired on return to fit.
  private var holdsZoomDecode = false
  private struct Feedback: Equatable {
    let value: String
    let wanted: Int
    let decoded: Int
  }
  private var feedback: Feedback?

  var cornerRadius: CGFloat = 0 {
    didSet {
      layer?.cornerRadius = max(0, cornerRadius)
      noteFocusRingMaskChanged()
    }
  }

  /// Debounced demand, capped at the original's longest pixel dimension. Same-size
  /// setImage calls preserve the viewport, so the owner can replace a downsample.
  /// Returning to fit can request a smaller copy to retire an original-resolution
  /// zoom image. Honor that maximum as well; no second bitmap is cached here.
  /// Discard stale decode completions in the owner when its selected item changes.
  var onNeedsResolution: ((Int) -> Void)? {
    didSet { lastRequestedPixels = 0; feedback = nil; scheduleFeedback() }
  }

  override var wantsUpdateLayer: Bool { true }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.masksToBounds = true
    focusRingType = .exterior
    scrollView.frame = bounds
    scrollView.borderType = .noBorder
    scrollView.drawsBackground = false
    scrollView.scrollerStyle = .overlay
    scrollView.autohidesScrollers = true
    scrollView.usesPredominantAxisScrolling = false
    scrollView.hasHorizontalScroller = false
    scrollView.hasVerticalScroller = false
    scrollView.allowsMagnification = false
    let clip = CenteredImageClipView()
    clip.drawsBackground = false
    scrollView.contentView = clip
    scrollView.documentView = imageView
    addSubview(scrollView)
    scrollView.onZoom = { [weak self] in self?.zoomChanged() }
    scrollView.onSmartZoom = { [weak self] point in self?.toggleActualSize(at: point) }
    imageView.onClick = { [weak self] in
      guard let self else { return }
      self.window?.makeFirstResponder(self)
    }
    setAccessibilityLabel("Image preview")
    setAccessibilityValue("No image")
    setAccessibilityHelp("Pinch to zoom, scroll or use arrow keys to pan. Command-plus and Command-minus zoom; Command-0 fits the image.")
    setAccessibilityChildren([])
    setAccessibilityCustomActions([
      NSAccessibilityCustomAction(name: "Zoom In", target: self, selector: #selector(accessibilityPerformIncrement)),
      NSAccessibilityCustomAction(name: "Zoom Out", target: self, selector: #selector(accessibilityPerformDecrement)),
      NSAccessibilityCustomAction(name: "Fit Image", target: self, selector: #selector(accessibilityFit)),
      NSAccessibilityCustomAction(name: "Actual Size", target: self, selector: #selector(accessibilityActualSize)),
      NSAccessibilityCustomAction(name: "Pan Left", target: self, selector: #selector(accessibilityPanLeft)),
      NSAccessibilityCustomAction(name: "Pan Right", target: self, selector: #selector(accessibilityPanRight)),
      NSAccessibilityCustomAction(name: "Pan Up", target: self, selector: #selector(accessibilityPanUp)),
      NSAccessibilityCustomAction(name: "Pan Down", target: self, selector: #selector(accessibilityPanDown)),
    ])
  }

  required init?(coder: NSCoder) { nil }
  deinit { resolutionTask?.cancel() }

  /// pixelSize is the original's *oriented* size, independent of the decoded copy.
  /// For a new selection of the same dimensions, call resetToFit() explicitly.
  func setImage(_ image: CGImage?, pixelSize: CGSize) {
    resolutionTask?.cancel()
    feedback = nil
    let valid = pixelSize.width.isFinite && pixelSize.height.isFinite
      && pixelSize.width > 0 && pixelSize.height > 0
      && max(pixelSize.width, pixelSize.height) < CGFloat(Int.max / 16)
    let changedGeometry = !hasImage || originalSize != pixelSize
    // An older high-resolution decode may complete after the user returned to
    // fit and received a small copy. Ask for the fit copy again in that case.
    if followsFit, !changedGeometry, let image,
       CGFloat(max(image.width, image.height)) > max(decodedSize.width, decodedSize.height) {
      lastRequestedPixels = 0
    }
    hasImage = image != nil && valid
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    imageView.layer?.contents = hasImage ? (showsAsSurface ? image?.surface : nil) ?? image : nil
    picture = hasImage ? image : nil
    CATransaction.commit()
    scrollView.allowsMagnification = hasImage
    if hasImage, let image {
      let newLongest = CGFloat(max(image.width, image.height))
      let oldLongest = max(decodedSize.width, decodedSize.height)
      if changedGeometry || newLongest < oldLongest {
        holdsZoomDecode = false
      } else if newLongest > oldLongest {
        holdsZoomDecode = true
      }
      originalSize = pixelSize
      decodedSize = CGSize(width: image.width, height: image.height)
      if changedGeometry {
        followsFit = true
        lastRequestedPixels = 0
        imageView.setFrameSize(pixelSize)
      }
    } else {
      originalSize = .zero
      decodedSize = .zero
      holdsZoomDecode = false
      followsFit = true
      lastRequestedPixels = 0
      imageView.setFrameSize(.zero)
    }
    needsLayout = true
    layoutSubtreeIfNeeded()
    scheduleFeedback()
  }

  /// Also forgets the last request, so a new selection with the same dimensions (or a
  /// decode the owner dropped as stale) can ask for the same pixel size again.
  func resetToFit() {
    followsFit = true
    lastRequestedPixels = 0
    feedback = nil
    needsLayout = true
    layoutSubtreeIfNeeded()
  }

  private var backingScale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1 }
  private var actualMagnification: CGFloat { 1 / backingScale }
  private var center: NSPoint {
    NSPoint(x: scrollView.contentView.bounds.midX, y: scrollView.contentView.bounds.midY)
  }

  override func layout() {
    super.layout()
    updatingGeometry = true
    defer { updatingGeometry = false; scheduleFeedback() }
    if scrollView.frame != bounds {
      scrollView.frame = bounds
      scrollView.tile()
    }
    guard hasImage else {
      scrollView.hasHorizontalScroller = false
      scrollView.hasVerticalScroller = false
      return
    }
    let viewport = scrollView.contentSize
    guard viewport.width > 0, viewport.height > 0 else { return }
    let fit = min(actualMagnification, viewport.width / originalSize.width, viewport.height / originalSize.height)
    let previousZoom = scrollView.magnification * lastBackingScale / backingScale
    if scrollView.maxMagnification != actualMagnification * 8 {
      scrollView.maxMagnification = actualMagnification * 8
    }
    if scrollView.minMagnification != fit { scrollView.minMagnification = fit }
    if followsFit {
      if scrollView.magnification != fit { scrollView.setMagnification(fit, centeredAt: center) }
      let clip = scrollView.contentView
      let origin = NSPoint(x: (originalSize.width - clip.bounds.width) / 2,
                           y: (originalSize.height - clip.bounds.height) / 2)
      if clip.bounds.origin != origin {
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
      }
    } else if lastBackingScale != backingScale {
      scrollView.setMagnification(previousZoom, centeredAt: center)
    } else if scrollView.magnification < fit {
      scrollView.setMagnification(fit, centeredAt: center)
      followsFit = true
    }
    lastBackingScale = backingScale
    updateScrollers()
    noteFocusRingMaskChanged()
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    needsLayout = true
    if window == nil {
      resolutionTask?.cancel()
      resolutionTask = nil
      feedback = nil
    }
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsLayout = true
  }

  private func zoomChanged() {
    guard !updatingGeometry, hasImage else { return }
    followsFit = abs(scrollView.magnification - scrollView.minMagnification)
      <= max(0.000001, scrollView.minMagnification * 0.001)
    updateScrollers()
    scheduleFeedback()
  }

  private func updateScrollers() {
    let viewport = scrollView.contentSize
    let zoom = scrollView.magnification
    let horizontal = !followsFit && originalSize.width * zoom > viewport.width + 0.5
    let vertical = !followsFit && originalSize.height * zoom > viewport.height + 0.5
    if scrollView.hasHorizontalScroller != horizontal { scrollView.hasHorizontalScroller = horizontal }
    if scrollView.hasVerticalScroller != vertical { scrollView.hasVerticalScroller = vertical }
    scrollView.horizontalScrollElasticity = followsFit ? .none : .automatic
    scrollView.verticalScrollElasticity = followsFit ? .none : .automatic
  }

  /// A trackpad pinch that reached the owner rather than this view. `point` is in the window.
  func magnify(by amount: CGFloat, atWindowPoint point: NSPoint) {
    guard hasImage, amount.isFinite else { return }
    let anchor = scrollView.contentView.convert(point, from: nil)
    scrollView.setMagnification(scrollView.magnification * max(0.1, 1 + amount), centeredAt: anchor)
  }

  /// The two-finger double tap, likewise.
  func smartMagnify(atWindowPoint point: NSPoint) {
    toggleActualSize(at: scrollView.contentView.convert(point, from: nil))
  }

  private func toggleActualSize(at point: NSPoint) {
    guard hasImage else { return }
    if followsFit {
      scrollView.setMagnification(actualMagnification, centeredAt: point)
    } else {
      resetToFit()
    }
  }

  private func zoom(by factor: CGFloat) {
    guard hasImage else { return }
    scrollView.setMagnification(scrollView.magnification * factor, centeredAt: center)
  }

  @discardableResult
  private func pan(x: CGFloat, y: CGFloat) -> Bool {
    guard hasImage, !followsFit else { return false }
    let clip = scrollView.contentView
    let target = clip.bounds.offsetBy(dx: x / scrollView.magnification, dy: y / scrollView.magnification)
    clip.scroll(to: clip.constrainBoundsRect(target).origin)
    scrollView.reflectScrolledClipView(clip)
    return true
  }

  /// The same moves for a view that keeps the keyboard itself.
  func move(_ key: PreviewKey) {
    let page = bounds.height * 0.8, far: CGFloat = 1_000_000 // held at the picture's edge
    switch key {
    case .up: pan(x: 0, y: 40)
    case .down: pan(x: 0, y: -40)
    case .left: pan(x: -40, y: 0)
    case .right: pan(x: 40, y: 0)
    case .pageUp: pan(x: 0, y: page)
    case .pageDown: pan(x: 0, y: -page)
    case .top: pan(x: 0, y: far)
    case .bottom: pan(x: 0, y: -far)
    case .zoomIn: zoom(by: 1.25)
    case .zoomOut: zoom(by: 0.8)
    case .fit: resetToFit()
    }
  }

  override var acceptsFirstResponder: Bool { hasImage }
  override var focusRingMaskBounds: NSRect { KeyboardFocusCue.ringBounds(for: self) }
  override func drawFocusRingMask() {
    NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard let focused = window?.firstResponder as? NSView,
          focused === self || focused.isDescendant(of: self) else {
      return super.performKeyEquivalent(with: event)
    }
    return handleKey(event) || super.performKeyEquivalent(with: event)
  }

  override func keyDown(with event: NSEvent) {
    if !handleKey(event) { super.keyDown(with: event) }
  }

  private func handleKey(_ event: NSEvent) -> Bool {
    guard hasImage else { return false }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if flags.contains(.command), flags.isDisjoint(with: [.control, .option]) {
      guard let key = PreviewKey(event), key.zooms else { return false }
      move(key)
      return true
    }
    guard flags.isDisjoint(with: [.command, .control, .option]) else { return false }
    switch event.keyCode {
    case 123: return pan(x: -40, y: 0)
    case 124: return pan(x: 40, y: 0)
    case 125: return pan(x: 0, y: -40)
    case 126: return pan(x: 0, y: 40)
    default: return false
    }
  }

  override nonisolated func isAccessibilityElement() -> Bool { onMainThread(false) { true } }
  override nonisolated func accessibilityRole() -> NSAccessibility.Role? { onMainThread(nil) { .image } }
  override func accessibilityPerformIncrement() -> Bool {
    guard hasImage else { return false }
    zoom(by: 1.25)
    return true
  }
  override func accessibilityPerformDecrement() -> Bool {
    guard hasImage else { return false }
    zoom(by: 0.8)
    return true
  }
  @objc private func accessibilityFit() -> Bool { guard hasImage else { return false }; resetToFit(); return true }
  @objc private func accessibilityActualSize() -> Bool {
    guard hasImage else { return false }
    scrollView.setMagnification(actualMagnification, centeredAt: center)
    return true
  }
  @objc private func accessibilityPanLeft() -> Bool { pan(x: -40, y: 0) }
  @objc private func accessibilityPanRight() -> Bool { pan(x: 40, y: 0) }
  @objc private func accessibilityPanUp() -> Bool { pan(x: 0, y: 40) }
  @objc private func accessibilityPanDown() -> Bool { pan(x: 0, y: -40) }

  private func scheduleFeedback() {
    let value = hasImage ? String(format: "%.0f%%", scrollView.magnification * backingScale * 100) : "No image"
    setAccessibilityValue(value)
    guard hasImage, window != nil, bounds.width > 0, bounds.height > 0 else {
      resolutionTask?.cancel()
      resolutionTask = nil
      feedback = nil
      return
    }
    let longest = max(originalSize.width, originalSize.height)
    let next = Feedback(value: value,
                        wanted: Int(ceil(min(longest, longest * scrollView.magnification * backingScale))),
                        decoded: Int(max(decodedSize.width, decodedSize.height)))
    // Layout notifications with unchanged demand must not restart the debounce.
    guard next != feedback else { return }
    feedback = next
    resolutionTask?.cancel()
    resolutionTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(120))
      guard !Task.isCancelled, let self else { return }
      self.resolutionTask = nil
      NSAccessibility.post(element: self, notification: .valueChanged)
      // Retire a zoom bitmap at fit whether or not the owner capped it below the original;
      // a first downsample (or a small original delivered whole) is never re-decoded.
      let retireZoomDecode = self.followsFit && self.holdsZoomDecode && next.wanted < next.decoded
      guard next.wanted > next.decoded || retireZoomDecode,
            next.wanted != self.lastRequestedPixels, let callback = self.onNeedsResolution else { return }
      self.lastRequestedPixels = next.wanted
      callback(next.wanted)
    }
  }

}

private final class ImageZoomScrollView: NSScrollView {
  var onZoom: (() -> Void)?
  var onSmartZoom: ((NSPoint) -> Void)?

  // AppKit sends preferred-style changes after window attachment. This canvas
  // uses overlay scrollers so their appearance never changes its zoom anchor.
  override var scrollerStyle: NSScroller.Style {
    get { super.scrollerStyle }
    set { super.scrollerStyle = .overlay }
  }

  private func clamped(_ value: CGFloat) -> CGFloat {
    value.isFinite ? min(max(value, minMagnification), maxMagnification) : magnification
  }
  @objc dynamic override var magnification: CGFloat {
    get { super.magnification }
    set { super.magnification = clamped(newValue); onZoom?() }
  }
  @objc dynamic override func setMagnification(_ magnification: CGFloat, centeredAt point: NSPoint) {
    super.setMagnification(clamped(magnification), centeredAt: point)
    onZoom?()
  }
  override func magnify(with event: NSEvent) {
    super.magnify(with: event)
    onZoom?()
  }
  override func smartMagnify(with event: NSEvent) {
    onSmartZoom?(contentView.convert(event.locationInWindow, from: nil))
  }
}

private final class CenteredImageClipView: NSClipView {
  override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
    var result = super.constrainBoundsRect(proposedBounds)
    guard let document = documentView else { return result }
    if document.frame.width < result.width { result.origin.x = document.frame.midX - result.width / 2 }
    if document.frame.height < result.height { result.origin.y = document.frame.midY - result.height / 2 }
    return result
  }
}

private final class ImageZoomDocumentView: NSView {
  var onClick: (() -> Void)?
  override var wantsUpdateLayer: Bool { true }
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    layerContentsRedrawPolicy = .never
    layer?.contentsGravity = .resizeAspect
  }
  required init?(coder: NSCoder) { nil }
  override func mouseDown(with event: NSEvent) { onClick?() }
}

extension CGImageSource {
  /// The first picture, its longest side at most `limit` pixels. ImageIO draws to shrink, and CoreGraphics keeps
  /// megabytes of what it drew after the Library has closed. An ordinary picture is shrunk here without drawing, in
  /// pages that go straight back to the system. Any other kind than PNG, JPEG and TIFF, and a turned, deep or grey
  /// picture, or one whose pixels aren't square, still goes to ImageIO, as does one that would have to be read at more than 4 megapixels.
  /// Nil for a request that was cancelled.
  /// `fresh` opens the same picture again for ImageIO, which no longer corrects a TIFF's uneven pixels once its properties were read.
  nonisolated func shrunk(to limit: Int, fresh: @Sendable () -> CGImageSource? = { nil }) async -> CGImage? {
    // Browsing fast asks for many at once. Two larger ones at a time are enough; a row's small picture never waits.
    let properties = CGImageSourceCopyPropertiesAtIndex(self, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any]
    let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0, height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
    guard width * height > 500_000 else { return autoreleasepool { shrunkNow(to: limit, fresh: fresh) } }
    guard await Self.larger.enter() else { return nil }
    defer { Self.larger.leave() }
    return autoreleasepool { shrunkNow(to: limit, fresh: fresh) }
  }

  private nonisolated static let larger = PictureTurns()

  private nonisolated func shrunkNow(to limit: Int, fresh: () -> CGImageSource?) -> CGImage? {
    guard !Task.isCancelled else { return nil }
    if let made = shrunkWithoutDrawing(to: limit) { return made }
    guard !Task.isCancelled else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(fresh() ?? self, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: limit,
    ] as CFDictionary)
  }

  private nonisolated func shrunkWithoutDrawing(to limit: Int) -> CGImage? {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    let layout = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let type = CGImageSourceGetType(self) as String?, [UTType.png, .jpeg, .tiff].map(\.identifier).contains(type),
          let properties = CGImageSourceCopyPropertiesAtIndex(self, 0, uncached) as? [CFString: Any],
          let sourceWidth = properties[kCGImagePropertyPixelWidth] as? Int,
          let sourceHeight = properties[kCGImagePropertyPixelHeight] as? Int, sourceWidth > 0, sourceHeight > 0,
          properties[kCGImagePropertyDepth] as? Int == 8,
          properties[kCGImagePropertyOrientation] as? Int ?? 1 == 1, Self.squarePixels(properties) else { return nil }
    // ImageIO reads these kinds at a half, a quarter or an eighth, so a large picture is never whole in memory.
    let most = 4_000_000, longest = max(sourceWidth, sourceHeight)
    var factor = 1
    while factor < 8, longest / (factor * 2) >= limit { factor *= 2 }
    func read(_ side: Int) -> Int { (side + factor - 1) / factor }
    guard read(sourceWidth) * read(sourceHeight) <= most else { return nil }
    var options: [CFString: Any] = [kCGImageSourceShouldCache: false]
    if factor > 1 { options[kCGImageSourceSubsampleFactor] = factor }
    guard let full = CGImageSourceCreateImageAtIndex(self, 0, options as CFDictionary),
          // A factor that ImageIO can't use for this file gives the whole picture.
          full.bitsPerComponent == 8, full.width * full.height <= most,
          let space = full.colorSpace, space.model == .rgb, space.supportsOutput,
          var format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space, bitmapInfo: layout),
          var pixels = Self.pages(full.width, full.height) else { return nil }
    // vImage clears `pixels.data` when it can't read the picture; the pages must go back all the same.
    let pixelsStart = pixels.data, pixelsSize = pixels.rowBytes * full.height
    defer { munmap(pixelsStart, pixelsSize) }
    // From the size as it was read, as ImageIO does: a half of an odd side is rounded down.
    let scale = min(1, Double(limit) / Double(max(full.width, full.height)))
    let width = max(1, Int((Double(full.width) * scale).rounded())), height = max(1, Int((Double(full.height) * scale).rounded()))
    guard vImageBuffer_InitWithCGImage(&pixels, &format, nil, full, vImage_Flags(kvImageNoAllocate)) == kvImageNoError,
          !Task.isCancelled else { return nil }
    let solid = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(full.alphaInfo)
    // A file cut off too early to read is no error to vImage: it leaves the pages empty, see-through. ImageIO shows it black.
    if solid, pixels.data.load(fromByteOffset: 3, as: UInt8.self) == 0 { return nil }
    guard var small = Self.pages(width, height), let smallStart = small.data else { return nil }
    let smallSize = small.rowBytes * height
    var unclipped = small  // the same pages: clipped where they are
    guard vImageScale_ARGB8888(&pixels, &small, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError,
          // Sharpening can leave a colour stronger than its alpha, a bright fringe. The bytes are B, G, R, alpha: alpha is last.
          solid || vImageClipToAlpha_RGBA8888(&unclipped, &small, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
          let provider = CGDataProvider(dataInfo: nil, data: smallStart, size: smallSize,
                                        releaseData: { _, data, size in munmap(UnsafeMutableRawPointer(mutating: data), size) }) else {
      munmap(smallStart, smallSize)
      return nil
    }
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: small.rowBytes, space: space,
                   bitmapInfo: layout, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  /// ImageIO corrects the shape of a picture whose pixels are wider or higher; it says so by resolution or by a ratio.
  private nonisolated static func squarePixels(_ properties: [CFString: Any]) -> Bool {
    func same(_ from: [CFString: Any], _ across: CFString, _ down: CFString) -> Bool {
      guard let x = from[across] as? Double, let y = from[down] as? Double, x > 0, y > 0 else { return true }
      return abs(x - y) <= 0.001 * max(x, y)
    }
    let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any] ?? [:]
    return same(properties, kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight)
      && same(properties[kCGImagePropertyJFIFDictionary] as? [CFString: Any] ?? [:], kCGImagePropertyJFIFXDensity, kCGImagePropertyJFIFYDensity)
      && abs((png[kCGImagePropertyPNGPixelsAspectRatio] as? Double ?? 1) - 1) <= 0.001
  }

  /// Fresh pages of the system's, not malloc's, which would keep them for later.
  private nonisolated static func pages(_ width: Int, _ height: Int) -> vImage_Buffer? {
    guard let memory = mmap(nil, width * 4 * height, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), memory != MAP_FAILED else { return nil }
    return vImage_Buffer(data: memory, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
  }
}

/// Two places, given out in the order they were asked for. Waiting holds no thread, and a cancelled request leaves at once.
private final class PictureTurns: Sendable {
  private struct State {
    var free = 2, asked = 0
    var waiting: [(id: Int, go: CheckedContinuation<Bool, Never>)] = []
  }
  private let state = OSAllocatedUnfairLock(initialState: State())

  /// Waits for a place, which `leave` gives back. False, and no place, for a cancelled request.
  func enter() async -> Bool {
    let id = state.withLock { state in
      state.asked += 1
      return state.asked
    }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { go in
        let answer: Bool? = state.withLock { state in
          if Task.isCancelled { return false }
          if state.free > 0 { state.free -= 1; return true }
          state.waiting.append((id, go))
          return nil
        }
        if let answer { go.resume(returning: answer) }
      }
    } onCancel: {
      let go = state.withLock { state in state.waiting.firstIndex { $0.id == id }.map { state.waiting.remove(at: $0).go } }
      go?.resume(returning: false)
    }
  }

  func leave() {
    let next = state.withLock { state -> CheckedContinuation<Bool, Never>? in
      guard state.waiting.isEmpty else { return state.waiting.removeFirst().go }
      state.free += 1
      return nil
    }
    next?.resume(returning: true)
  }
}

extension CGImage {
  /// The same picture as a surface Core Animation shows directly. Given a `CGImage` it makes its own
  /// converted copy, and the system's image caches keep those megabytes after the window has closed.
  /// A surface is never copied and goes away with its layer. Nil when the picture can't be read.
  nonisolated var surface: IOSurface? {
    let layout = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let space = colorSpace.flatMap({ $0.model == .rgb && $0.supportsOutput ? $0 : nil }) ?? CGColorSpace(name: CGColorSpace.sRGB),
          let format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space, bitmapInfo: layout),
          let pixels = try? vImage_Buffer(cgImage: self, format: format) else { return nil }
    defer { pixels.free() }
    guard let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                               .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
    if let profile = space.copyICCData() as Data? { surface.setAttachment(profile, forKey: "IOSurfaceColorSpace") }
    surface.lock(options: [], seed: nil)
    for y in 0..<height {
      memcpy(surface.baseAddress + y * surface.bytesPerRow, pixels.data + y * pixels.rowBytes, width * 4)
    }
    surface.unlock(options: [], seed: nil)
    return surface
  }
}
