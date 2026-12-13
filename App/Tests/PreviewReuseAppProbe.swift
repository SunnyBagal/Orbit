import AppKit
import ClipCore
import Metal
import QuartzCore

/// The side preview reuses one content controller for every item. When a short clip followed a
/// longer one that also fits the card, the longer clip's lines stayed drawn under the short
/// text, with the short clip's footer below. After a scrolled clip, another long one could also
/// start 10 pt down.
///
/// Two kinds of check, on synthetic content only:
/// - state: the text, scroll position, document height and footer belong to the current item;
/// - pixels: the reused card's body looks like that of a fresh card that only ever showed that
///   item. The text view's string is right even while stale lines show, so the state checks
///   can't catch that.
///
/// Pixels come from `CARenderer`, which composites what the layers currently hold.
/// `CALayer.render(in:)` and `cacheDisplay` redraw the view and hide the bug; the first check
/// proves the capture doesn't. The host windows are never ordered on screen, and no pasteboard
/// or store is used. Only pass/fail lines and counts are printed.
@main
@MainActor
enum PreviewReuseAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let checks: [(name: String, run: () throws -> Void)] = [
      ("capture shows retained pixels", verifyCapture),
      ("text, scroll and footer follow the current item", verifyState),
      ("a long text after a scrolled one starts at the top", verifyScrollReset),
      ("the first unavailable message is drawn", verifyUnavailable),
      ("a reused card looks like a fresh one", verifyPixels),
    ]
    var failed = false
    for check in checks {
      do {
        try check.run()
        print("Preview reuse: \(check.name) passed.")
      } catch {
        failed = true
        print("Preview reuse probe failed: \(check.name): \(error)")
      }
    }
    if failed { exit(1) }
  }

  // MARK: - Synthetic items

  struct Item {
    let text: String
    let bytes: Int
    let copies: Int
    let app: String

    var loaded: PreviewPopover.Loaded {
      PreviewPopover.Loaded(
        contents: .text(text),
        metadata: PreviewPopover.Metadata(
          sourceApp: "org.example.synthetic", dimensions: nil, byteCount: bytes,
          firstCopiedAt: Date(timeIntervalSince1970: 1_000_000 + Double(copies)),
          lastCopiedAt: Date(timeIntervalSince1970: 2_000_000 + Double(bytes)),
          numberOfCopies: copies),
        app: nil)
    }
  }

  static let short = Item(text: "Synthetic short item", bytes: 20, copies: 1, app: "Synthetic App A")

  static func long(lines: Int) -> Item {
    Item(text: (0..<lines).map { "Synthetic long line \($0)" }.joined(separator: "\n"),
         bytes: 1000 + lines, copies: 7, app: "Synthetic App B")
  }

  static let wrapped = Item(text: String(repeating: "Synthetic wrapping words for the card. ", count: 8),
                            bytes: 2000, copies: 3, app: "Synthetic App C")
  static let unbroken = Item(text: String(repeating: "x", count: 400), bytes: 400, copies: 4, app: "Synthetic App D")

  static func image() throws -> PreviewPopover.Loaded {
    guard let context = CGContext(data: nil, width: 40, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
      throw Failure(description: "No bitmap context")
    }
    context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
    guard let image = context.makeImage() else { throw Failure(description: "No synthetic image") }
    return PreviewPopover.Loaded(
      contents: .image(image),
      metadata: PreviewPopover.Metadata(
        sourceApp: nil, dimensions: CGSize(width: 40, height: 30), imageFormat: "PNG", byteCount: 512,
        firstCopiedAt: Date(timeIntervalSince1970: 10), lastCopiedAt: Date(timeIntervalSince1970: 20),
        numberOfCopies: 2))
  }

  // MARK: - Host

  /// One controller in a window that is never ordered on screen.
  @MainActor
  final class Host {
    let controller = PreviewContentController()
    private let window: NSWindow

    init(_ size: NSSize) {
      window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
                        styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let container = NSView(frame: NSRect(origin: .zero, size: size))
      controller.view.frame = container.bounds
      container.addSubview(controller.view)
      window.contentView = container
    }

    var card: NSView { controller.view }
    var scroll: NSScrollView { controller.textScrollView }

    /// Read again each time: the controller may replace its text view.
    func textView() throws -> NSTextView {
      guard let view = scroll.documentView as? NSTextView else { throw Failure(description: "No text view") }
      return view
    }

    func show(_ item: Item) throws {
      controller.show(item.loaded, app: .init(name: item.app, icon: nil), scale: 2)
      try settle()
    }

    func show(_ loaded: PreviewPopover.Loaded) throws {
      controller.show(loaded, app: nil, scale: 2)
      try settle()
    }

    /// Layout and display, with a run-loop turn: AppKit finishes drawing a reused text view there.
    func settle() throws {
      for _ in 0..<2 {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
      }
      try require(!window.isVisible, "The probe's window was ordered on screen")
    }

    func resize(width: CGFloat) throws {
      card.setFrameSize(NSSize(width: width, height: card.frame.height))
      card.needsLayout = true
      try settle()
    }

    func scroll(to fraction: CGFloat) throws {
      let view = try textView()
      if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
      let clip = scroll.contentView
      var bounds = clip.bounds
      bounds.origin.y = (view.frame.height - bounds.height) * fraction
      clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
      scroll.reflectScrolledClipView(clip)
      try settle()
    }
  }

  // MARK: - Capture

  private static let gpu: (device: any MTLDevice, queue: any MTLCommandQueue)? = {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
    return (device, queue)
  }()

  struct Capture: Equatable {
    let width: Int
    let height: Int
    let bytes: [UInt8]

    /// Where the text is drawn, in card coordinates: not the footer, and not the scroller,
    /// whose knob fades on its own schedule.
    var body: NSRect

    /// Text and other light marks on the dark body. Row 0 is the card's bottom edge, as in an
    /// unflipped view; `verifyCapture` checks that.
    func ink() -> [Bool] {
      let columns = Int(body.minX)..<Int(body.maxX), rows = Int(body.minY)..<Int(body.maxY)
      return bytes.withUnsafeBufferPointer { bytes in
        (0..<(width * height)).map {
          columns.contains($0 % width) && rows.contains($0 / width) && bytes[$0 * 4 + 1] > 96
        }
      }
    }

    var inkCount: Int { ink().lazy.filter { $0 }.count }

    /// Some text on a mostly empty body: neither blank nor filled.
    var showsText: Bool { inkCount > 100 && CGFloat(inkCount) < body.width * body.height / 2 }
  }

  static func capture(_ host: Host) throws -> Capture {
    let view = host.card
    guard let gpu, let layer = view.layer else { throw Failure(description: "No Metal device or layer to capture with") }
    let width = Int(view.bounds.width), height = Int(view.bounds.height)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .shared
    guard let texture = gpu.device.makeTexture(descriptor: descriptor) else {
      throw Failure(description: "No capture texture")
    }
    let renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: gpu.queue])
    renderer.layer = layer
    renderer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
    CATransaction.flush()
    renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
    renderer.addUpdate(renderer.bounds)
    renderer.render()
    renderer.endFrame()
    // The renderer's work is already queued; this empty buffer finishes after it.
    guard let fence = gpu.queue.makeCommandBuffer() else { throw Failure(description: "No command buffer") }
    fence.commit()
    fence.waitUntilCompleted()
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    var body = host.scroll.frame
    body.size.width -= 20
    return Capture(width: width, height: height, bytes: bytes, body: body)
  }

  /// Marks in `a` with none in `b` within one pixel, so a subpixel shift doesn't count.
  static func extraInk(_ a: Capture, notIn b: Capture) -> Int {
    guard a != b else { return 0 }
    let first = a.ink(), second = b.ink()
    var count = 0
    for y in 0..<a.height {
      for x in 0..<a.width where first[y * a.width + x] {
        var near = false
        for dy in max(0, y - 1)...min(a.height - 1, y + 1) where !near {
          for dx in max(0, x - 1)...min(a.width - 1, x + 1) where second[dy * a.width + dx] { near = true }
        }
        if !near { count += 1 }
      }
    }
    return count
  }

  private final class SwatchView: NSView {
    var isLight = false
    override func draw(_ dirtyRect: NSRect) {
      (isLight ? NSColor.white : .black).setFill()
      bounds.fill()
    }
  }

  // MARK: - Checks

  /// A view changed without being invalidated must still look the old way in a capture.
  static func verifyCapture() throws {
    let host = Host(NSSize(width: 380, height: 420))
    try host.show(short)
    let swatch = SwatchView(frame: NSRect(x: 100, y: 200, width: 40, height: 40))
    host.card.addSubview(swatch)
    try host.settle()
    let before = try capture(host)
    swatch.isLight = true
    try require(try capture(host) == before, "The capture redraws views, so it can't show stale pixels")
    swatch.needsDisplay = true
    try host.settle()
    let after = try capture(host), old = before.ink()
    let changed = after.ink().enumerated().filter { $0.element && !old[$0.offset] }.map(\.offset)
    try require(changed.count == 1600 && changed.allSatisfy {
      swatch.frame.contains(NSPoint(x: CGFloat($0 % after.width) + 0.5, y: CGFloat($0 / after.width) + 0.5))
    }, "The capture misses a real redraw or puts it in the wrong place")
  }

  static func verifyState() throws {
    let host = Host(NSSize(width: 380, height: 420))
    for item in [short, long(lines: 8), short, long(lines: 200), short] { try showAndCheck(item, in: host) }

    try host.show(long(lines: 200))
    try host.scroll(to: 1)
    try require(host.scroll.contentView.bounds.origin.y > 100, "The long text did not scroll")
    try showAndCheck(short, in: host)

    try host.show(try image())
    try require(host.scroll.isHidden && (try host.textView()).string.isEmpty, "Text stayed behind an image")
    try showAndCheck(short, in: host)

    try host.show(long(lines: 8))
    try host.show(PreviewPopover.Loaded(contents: .unavailable, metadata: nil))
    try require(host.scroll.isHidden && (try host.textView()).string.isEmpty && host.controller.footerView.isHidden,
                "Text or metadata stayed behind an unavailable item")
    try showAndCheck(short, in: host)

    for width in [CGFloat(248), 380] {
      try host.resize(width: width)
      for item in [unbroken, short, wrapped, short] { try showAndCheck(item, in: host) }
    }
  }

  private static func showAndCheck(_ item: Item, in host: Host) throws {
    try host.show(item)
    let view = try host.textView()
    try require(view.string == item.text, "The text view holds another item's text")
    try require(!host.scroll.isHiddenOrHasHiddenAncestor, "The text is hidden")
    try require(abs(host.scroll.contentView.bounds.origin.y) <= 0.5, "The text does not start at the top")
    guard let layout = view.layoutManager, let container = view.textContainer else {
      throw Failure(description: "The text view is not TextKit 1")
    }
    // TextKit lays a long text out lazily; finish it before comparing heights.
    layout.ensureLayout(for: container)
    let height = view.frame.height
    let needed = layout.usedRect(for: container).height + 2 * view.textContainerInset.height
    try require(height >= needed - 1 && height <= max(needed, host.scroll.contentView.bounds.height) + 1,
                "The document height (\(Int(height))) does not fit the current text (\(Int(needed)), "
                + "viewport \(Int(host.scroll.contentView.bounds.height)), copies \(item.copies), width \(Int(host.card.frame.width)))")
    let values = host.controller.footerView.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
    let size = ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file)
    try require(!host.controller.footerView.isHidden && values.count == 10 && values[1] == item.app &&
                values[3] == size && values[9] == "\(item.copies)", "The footer describes another item")
  }

  static func verifyScrollReset() throws {
    for width in [CGFloat(380), 248] {
      let size = NSSize(width: width, height: 420), next = long(lines: 56)
      let only = Host(size)
      try only.show(next)
      let fresh = try capture(only)
      try require(fresh.showsText, "The fresh long text has no text in its body")
      for fraction in [CGFloat(0.5), 1] {
        let host = Host(size)
        try host.show(long(lines: 68))
        try host.scroll(to: fraction)
        try require(host.scroll.contentView.bounds.origin.y > 100, "The long text did not scroll")
        try showAndCheck(next, in: host)
        let result = try capture(host)
        try require(extraInk(result, notIn: fresh) == 0 && extraInk(fresh, notIn: result) == 0,
                    "A long text after a scrolled one looks different from a fresh one")
      }
    }
  }

  /// The first unavailable item after a text one must show its message, not a blank card.
  static func verifyUnavailable() throws {
    let metadata = PreviewPopover.Metadata(
      sourceApp: nil, dimensions: nil, byteCount: 512,
      firstCopiedAt: Date(timeIntervalSince1970: 10), lastCopiedAt: Date(timeIntervalSince1970: 20),
      numberOfCopies: 2)
    for width in [CGFloat(380), 248] {
      for facts in [nil, metadata] {
        let size = NSSize(width: width, height: 420)
        let context = "at width \(Int(width)) \(facts == nil ? "without" : "with") metadata"
        let unavailable = PreviewPopover.Loaded(contents: .unavailable, metadata: facts)

        let only = Host(size)
        try only.show(unavailable)
        let reference = try capture(only)
        try require(reference.showsText, "The fresh message is not drawn \(context)")

        let host = Host(size)
        try host.show(short)
        try host.show(long(lines: 8))
        try host.show(unavailable)
        let result = try capture(host)
        try require(extraInk(result, notIn: reference) == 0 && extraInk(reference, notIn: result) == 0,
                    "The reused card's message differs from a fresh one \(context)")
        let labels = host.card.subviews.compactMap { $0 as? NSTextField }
        guard let label = labels.first(where: { $0.stringValue == "Preview unavailable" }) else {
          throw Failure(description: "No message label \(context)")
        }
        try require(!label.isHidden && label.frame.width >= label.fittingSize.width - 0.5 &&
                    host.card.bounds.contains(label.frame), "The message label is hidden or clipped \(context)")
        try require(host.scroll.isHidden && (try host.textView()).string.isEmpty,
                    "Text stayed behind the message \(context)")

        try host.show(short)
        let shortOnly = Host(size)
        try shortOnly.show(short)
        let after = try capture(host), fresh = try capture(shortOnly)
        try require(label.isHidden, "The message label stayed visible \(context)")
        try require(extraInk(after, notIn: fresh) == 0 && extraInk(fresh, notIn: after) == 0,
                    "A short text after the message looks different from a fresh one \(context)")
      }
    }
  }

  static func verifyPixels() throws {
    var stale: [String] = []
    // The footer takes about 120 pt, so these line counts cover clips that fit and clips that scroll.
    for size in [NSSize(width: 380, height: 420), NSSize(width: 380, height: 720), NSSize(width: 248, height: 360)] {
      let reference = Host(size)
      try reference.show(short)
      let fresh = try capture(reference)
      // A blank reference would make every comparison below meaningless.
      try require(fresh.showsText, "The fresh short text has no text in its body")

      /// Shows the short item, `steps`, then the short item again. `last` is the item `steps`
      /// end on: it must be fully drawn first, or there would be nothing to leave behind.
      func check(_ name: String, last: Item? = nil, _ steps: (Host) throws -> Void) throws {
        let label = "\(name) at \(Int(size.width))×\(Int(size.height))"
        let host = Host(size)
        try host.show(short)
        try steps(host)
        let between = try capture(host)
        try require(extraInk(between, notIn: fresh) > 100, "\(label) drew nothing to leave behind")
        if let last {
          let only = Host(size)
          try only.show(last)
          let lastFresh = try capture(only)
          try require(lastFresh.showsText && lastFresh.inkCount > fresh.inkCount && extraInk(lastFresh, notIn: between) == 0,
                      "\(label) was not fully drawn")
        }
        try host.show(short)
        let result = try capture(host)
        let extra = extraInk(result, notIn: fresh), missing = extraInk(fresh, notIn: result)
        if extra > 0 || missing > 0 { stale.append("\(label): \(extra) extra, \(missing) missing") }
      }

      for lines in [2, 5, 8, 12, 17, 18, 40, 200] {
        try check("\(lines) lines", last: long(lines: lines)) { try $0.show(long(lines: lines)) }
      }
      try check("wrapped text", last: wrapped) { try $0.show(wrapped) }
      try check("unbroken text", last: unbroken) { try $0.show(unbroken) }
      try check("a longer, then a shorter clip", last: long(lines: 5)) {
        try $0.show(long(lines: 9))
        try $0.show(long(lines: 5))
      }
      try check("scrolled text") {
        try $0.show(long(lines: 200))
        try $0.scroll(to: 1)
      }
      try check("text, then an image") {
        try $0.show(long(lines: 8))
        try $0.show(try image())
      }
      let unavailable = PreviewPopover.Loaded(contents: .unavailable, metadata: nil)
      try check("text, then unavailable") {
        try $0.show(long(lines: 8))
        try $0.show(unavailable)
      }
      let cleared = Host(size), message = Host(size)
      try cleared.show(long(lines: 8))
      try require(try capture(cleared).inkCount > fresh.inkCount, "The long text was not drawn")
      try cleared.show(unavailable)
      try message.show(unavailable)
      let left = extraInk(try capture(cleared), notIn: try capture(message))
      if left > 0 { stale.append("unavailable over text at \(Int(size.width))×\(Int(size.height)): \(left) extra") }
    }
    try require(stale.isEmpty, "marks from a previous item (pixels) after " + stale.joined(separator: "; "))
  }

  private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(description: message) }
  }
}
