import AppKit
import ClipCore

/// Where the focused clip is shown: flat in Clipboard, softly lit on a shelf's card. Opens Quick Look.
final class StudyStage: NSView {
  var palette = StudyPalette.light { didSet { needsDisplay = true } }
  var isFlat = true { didSet { if isFlat != oldValue { needsDisplay = true } } }
  var onClick: (() -> Void)?
  override var isFlipped: Bool { true }
  override func mouseDown(with event: NSEvent) {}
  override func mouseUp(with event: NSEvent) {
    if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
  }
  override func draw(_ dirtyRect: NSRect) {
    let radius: CGFloat = isFlat ? 11 : 13
    let shape = NSBezierPath(roundedRect: isFlat ? bounds : bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
    guard !isFlat else { palette.surface.setFill(); shape.fill(); return }
    Self.light(in: bounds, shape: shape, palette: palette)
    palette.sep.setStroke()
    shape.stroke()
  }

  /// The study's elliptical light: paper at the centre, the quiet surface at the edges.
  static func light(in rect: NSRect, shape: NSBezierPath, palette: StudyPalette) {
    guard let context = NSGraphicsContext.current?.cgContext else { return }
    // Both stops opaque: a gradient between white and a nearly clear navy would pass through gray.
    let edge = palette.surface.over(palette.panel.withAlphaComponent(1))
    context.saveGState()
    shape.addClip()
    context.translateBy(x: rect.midX, y: rect.minY + rect.height * 0.4)
    context.scaleBy(x: rect.width * 0.71, y: rect.height * 0.85)
    if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [palette.paper.cgColor, edge.cgColor] as CFArray, locations: [0, 1]) {
      context.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: .drawsAfterEndLocation)
    }
    context.restoreGState()
  }
}

/// A larger look at one clip over the dimmed Library. Space, Escape or a click outside closes it.
final class QuickLookOverlay: NSView {
  var onClose: (() -> Void)?
  private let card = StudyBox(radius: 19)
  private let stage = StudyStage()
  private let titleLabel = NSTextField(labelWithString: "")
  private let kindLabel = NSTextField(labelWithString: "")
  private let picture = ZoomableImageView()
  private let textScroll: NSScrollView
  private let text = NSTextView(usingTextLayoutManager: false)
  private let close: StudyButton
  private let isImage: Bool
  private var pixels = CGSize.zero
  private var job: Task<Void, Never>?

  init(item: ItemSummary, store: ClipStore, palette: StudyPalette, hint: CGImage?) {
    isImage = item.panel == .images
    textScroll = .study(text)
    close = StudyButton("", glyph: .close, look: .square, palette: palette)
    super.init(frame: .zero)
    wantsLayer = true
    layer?.backgroundColor = NSColor.study(0x0B1325, 0x4A).cgColor
    card.fill = palette.page.withAlphaComponent(1)
    card.stroke = palette.sep
    stage.palette = palette
    stage.isFlat = true
    addSubview(card)
    for v in [stage, titleLabel, kindLabel, close, picture, textScroll] as [NSView] { card.addSubview(v) }
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.usesSingleLineMode = true
    let name = isImage ? "Image" : LibraryCategory.classify(item).displayName
    Study.set(titleLabel, isImage ? item.title : String(item.title.prefix(160)).replacingOccurrences(of: "\n", with: " "), 14, 600, palette.ink, kern: -0.3)
    kindLabel.alignment = .right
    Study.set(kindLabel, name, 12, 400, palette.muted)
    close.glyphSide = 16
    close.setAccessibilityLabel("Close Quick Look")
    close.toolTip = "Close Quick Look"
    close.run = { [weak self] in self?.onClose?() }
    picture.isHidden = !isImage
    textScroll.isHidden = isImage
    text.isEditable = false
    // Its Copy is plain text, given at once. A rich copy is only promised, and reading such a copy of this
    // process in the background while the main thread copies again can stop both for good.
    text.isRichText = false
    text.drawsBackground = false
    text.textContainerInset = NSSize(width: 18, height: 18)
    text.isVerticallyResizable = true
    text.autoresizingMask = [.width]
    text.textContainer?.widthTracksTextView = true
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityModal(true)
    setAccessibilityLabel("Quick Look")
    if let hint, isImage { pixels = CGSize(width: hint.width, height: hint.height); picture.setImage(hint, pixelSize: pixels) }
    let id = item.id, image = isImage, ink = palette.ink, code = LibraryCategory.classify(item) == .code
    job = Task { [weak self] in
      if image {
        let found = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGSize)? in
          autoreleasepool {
            guard let data = try? store.exportableImage(for: id)?.data,
                  let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  PictureLimit.allows(source),
                  let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 1_600
                  ] as CFDictionary) else { return nil }
            return (picture, CGSize(width: picture.width, height: picture.height))
          }
        }.value
        guard !Task.isCancelled, let self, let found else { return }
        pixels = found.1
        self.picture.setImage(found.0, pixelSize: found.1)
        needsLayout = true
      } else {
        let body = await Task.detached(priority: .userInitiated) { (try? store.exportableText(for: id)).map { String($0.prefix(LibraryViewModel.textPreviewLimit)) } }.value
        guard !Task.isCancelled, let self, let body else { return }
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.2
        text.textStorage?.setAttributedString(NSAttributedString(string: body, attributes: [
          .font: code ? NSFont.code(15, .regular) : NSFont.study(body.count < 240 ? 22 : 16, body.count < 240 ? 520 : 400),
          .foregroundColor: ink, .paragraphStyle: style]))
      }
    }
    if !Study.reduceMotion {
      OrbitMotion.animateEntrance(layer, fromOpacity: 0, duration: 0.16, timing: OrbitMotion.easeOut)
    }
  }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { true }
  override func viewWillMove(toWindow newWindow: NSWindow?) { if newWindow == nil { job?.cancel() } }

  override func layout() {
    super.layout()
    let w = min(bounds.width * 0.78, 800), media = min(bounds.height * 0.68, 560)
    card.frame = NSRect(x: ((bounds.width - w) / 2).rounded(), y: ((bounds.height - media - 56) / 2).rounded(), width: w, height: media + 56)
    card.shadow = {
      let shadow = NSShadow()
      shadow.shadowColor = .black.withAlphaComponent(0.4)
      shadow.shadowBlurRadius = 50
      shadow.shadowOffset = NSSize(width: 0, height: -24)
      return shadow
    }()
    close.frame = NSRect(x: 21, y: 14, width: 27, height: 27)
    Study.place(titleLabel, x: 56, midY: 28, width: w - 220)
    Study.place(kindLabel, x: w - 160, midY: 28, width: 142)
    let area = NSRect(x: 20, y: 56, width: w - 40, height: media - 20)
    stage.frame = area
    textScroll.frame = area
    text.setFrameSize(NSSize(width: textScroll.contentSize.width, height: text.frame.height))
    let room = area.insetBy(dx: 10, dy: 10), fit = pixels.width > 0 ? min(room.width / pixels.width, room.height / pixels.height, 4) : 1
    let size = NSSize(width: max(1, pixels.width * fit), height: max(1, pixels.height * fit))
    picture.frame = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
  }

  override func keyDown(with event: NSEvent) {
    switch event.keyCode {
    case 49, 53: onClose?()
    default:
      // Nothing under the overlay may act while it is open.
      if event.modifierFlags.isDisjoint(with: [.command, .control, .option]), let key = PreviewKey(event) { move(key) }
    }
  }
  private func move(_ key: PreviewKey) {
    if isImage { picture.move(key) } else { key.scroll(textScroll) }
  }
  override func cancelOperation(_ sender: Any?) { onClose?() }
  override func mouseDown(with event: NSEvent) {
    if !card.frame.contains(convert(event.locationInWindow, from: nil)) { onClose?() }
  }
  override func scrollWheel(with event: NSEvent) {}
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.contains(.command), event.modifierFlags.isDisjoint(with: [.control, .option]),
       let key = PreviewKey(event), key.zooms { move(key); return true }
    // ⌘-commands for the list behind stay off; the window's own (⌘W, ⌘Q) pass.
    guard let key = event.commandKey, ["c", "a", "f", "z", ","].contains(key) else { return super.performKeyEquivalent(with: event) }
    return super.performKeyEquivalent(with: event) || true
  }
}
