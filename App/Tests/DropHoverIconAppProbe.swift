import AppKit
import ClipCore
import Metal
import QuartzCore

/// The drop card's icon badge is 40 pt wide and grows 1.12× (to 44.8 pt) while a drag hovers.
/// The scale used to be lost whenever layout ran after it was applied: on a hover before the
/// first layout, and on a hover that changed the card's text.
///
/// `DropCardView.iconScale` says 1.12 either way, so this probe measures the badge that is
/// actually drawn, with `CARenderer`. It uses fixed card states in a window that is never ordered
/// on screen: no drag, no pasteboard, no store. Only sizes are printed.
@main
@MainActor
enum DropHoverIconAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let checks: [(name: String, run: () throws -> Void)] = [
      ("hover before the first layout", verifyFirstLayout),
      ("hover on the same kind", verifySameKind),
      ("hover on another kind", verifyOtherKind),
      ("repeated layout", verifyRepeatedLayout),
      ("other states keep the normal size", verifyOtherStates),
      ("the hover animation", verifyAnimation),
    ]
    var failed = false
    for check in checks {
      do {
        try check.run()
        print("Drop hover icon: \(check.name) passed.")
      } catch {
        failed = true
        print("Drop hover icon probe failed: \(check.name): \(error)")
      }
    }
    if failed { exit(1) }
  }

  // MARK: - Host

  /// One card in a window that is never ordered on screen. Nothing is laid out until `settle`.
  @MainActor
  final class Host {
    let card = DropCardView(frame: NSRect(origin: .zero, size: DropToNotchGeometry.cardSize))
    private let window: NSWindow

    init() {
      window = NSWindow(contentRect: card.frame.offsetBy(dx: -10_000, dy: -10_000),
                        styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let container = NSView(frame: card.frame)
      container.addSubview(card)
      window.contentView = container
    }

    func show(_ state: DropCardState, animated: Bool = false) throws {
      card.apply(state: state, animated: animated)
      try settle()
    }

    func settle() throws {
      for _ in 0..<2 {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
      }
      try require(!window.isVisible, "The probe's window was ordered on screen")
    }

    /// The badge's centre in the card. The badge is the view around the icon; the symbol itself
    /// can sit a point off centre.
    func badgeCentre() throws -> NSPoint {
      func find(_ view: NSView) -> NSImageView? {
        (view as? NSImageView) ?? view.subviews.lazy.compactMap(find).first
      }
      guard let badge = find(card)?.superview else { throw Failure(description: "No icon in the card") }
      let frame = badge.convert(badge.bounds, to: card)
      return NSPoint(x: frame.midX, y: frame.midY)
    }
  }

  // MARK: - Measuring

  struct Badge {
    let width: Int
    let height: Int
  }

  private static let gpu: (device: any MTLDevice, queue: any MTLCommandQueue)? = {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
    return (device, queue)
  }()

  /// The badge as drawn `seconds` from now, so a finished animation needs no waiting.
  static func measure(_ host: Host, after seconds: Double = 1) throws -> Badge {
    guard let gpu, let layer = host.card.layer else { throw Failure(description: "No Metal device or layer") }
    let width = Int(host.card.bounds.width), height = Int(host.card.bounds.height)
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
    renderer.beginFrame(atTime: CACurrentMediaTime() + seconds, timeStamp: nil)
    renderer.addUpdate(renderer.bounds)
    renderer.render()
    renderer.endFrame()
    guard let fence = gpu.queue.makeCommandBuffer() else { throw Failure(description: "No command buffer") }
    fence.commit()
    fence.waitUntilCompleted()
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)

    // Row 0 is the card's bottom edge, as in the unflipped card.
    func difference(_ a: (x: Int, y: Int), _ b: (x: Int, y: Int)) -> Int {
      let i = (a.y * width + a.x) * 4, j = (b.y * width + b.x) * 4
      return (0..<3).reduce(0) { $0 + abs(Int(bytes[i + $1]) - Int(bytes[j + $1])) }
    }
    let centre = try host.badgeCentre()
    let x = Int(centre.x), y = Int(centre.y)
    // A scan line through the badge that misses the 2 pt dots of the card's 12 pt grid.
    func clear(_ start: Int) -> Int {
      let inset = Int(DropCardView.innerPadding), step = Int(DropCardView.dotGridSpacing)
      return (start..<start + 4).first { ![step / 2 - 1, step / 2].contains(($0 - inset) % step) } ?? start
    }
    let row = clear(y), column = clear(x)
    // The badge's edge is the sharpest step 14 to 26 pt out: past the symbol, before the title.
    func edge(_ step: (Int) -> Int) throws -> Int {
      let steps = (14...26).map { (distance: $0, change: step($0)) }
      guard let best = steps.max(by: { $0.change < $1.change }), best.change > 12 else {
        throw Failure(description: "No badge edge is drawn")
      }
      return best.distance
    }
    let left = x - (try edge { difference((x - $0 - 1, row), (x - $0, row)) })
    let right = x + (try edge { difference((x + $0, row), (x + $0 - 1, row)) })
    let bottom = y - (try edge { difference((column, y - $0 - 1), (column, y - $0)) })
    let top = y + (try edge { difference((column, y + $0), (column, y + $0 - 1)) })
    let badge = Badge(width: right - left, height: top - bottom)
    try require(abs(CGFloat(left + right) / 2 - centre.x) <= 1 && abs(CGFloat(bottom + top) / 2 - centre.y) <= 1,
                "The \(badge.width)×\(badge.height) badge is drawn off its place")
    return badge
  }

  static func expect(_ host: Host, hovering: Bool, _ context: String) throws {
    let badge = try measure(host)
    let size = DropCardView.iconBoxSize * (hovering ? DropCardView.hoverIconScale : 1)
    try require(abs(CGFloat(badge.width) - size) <= 1.25 && abs(CGFloat(badge.height) - size) <= 1.25,
                "\(context) drew a \(badge.width)×\(badge.height) pt badge, expected \(String(format: "%.1f", size))")
  }

  // MARK: - Checks

  static func verifyFirstLayout() throws {
    for kind in [DropKind.image, .text, .file, .url] {
      let host = Host()
      try host.show(.hovering(kind))
      try expect(host, hovering: true, "\(kind)")
    }
  }

  static func verifySameKind() throws {
    for kind in [DropKind.image, .text, .file, .url] {
      let host = Host()
      try host.show(.reaching(kind))
      try expect(host, hovering: false, "\(kind) before the hover")
      try host.show(.hovering(kind))
      try expect(host, hovering: true, "\(kind)")
    }
  }

  static func verifyOtherKind() throws {
    let host = Host()
    try host.show(.reaching(.image))
    for kind in [DropKind.text, .file, .url, .image] {
      try host.show(.hovering(kind))
      try expect(host, hovering: true, "\(kind) after another kind")
    }
  }

  static func verifyRepeatedLayout() throws {
    func invalidate(_ view: NSView) {
      view.needsLayout = true
      view.subviews.forEach(invalidate)
    }
    let host = Host()
    try host.show(.reaching(.image))
    try host.show(.hovering(.image))
    for pass in 1...3 {
      // Move the card as well, so the pass changes frames instead of only confirming them.
      host.card.setFrameSize(NSSize(width: 280 + (pass % 2 == 0 ? 0 : 20), height: 180))
      invalidate(host.card)
      try host.settle()
      try expect(host, hovering: true, "Layout pass \(pass)")
    }
  }

  static func verifyOtherStates() throws {
    let states: [(String, DropCardState)] = [
      ("Reaching", .reaching(.image)), ("Saved", .dropped(.image, ItemID("synthetic"))),
      ("Too large", .rejected(.tooLarge)), ("Unsupported", .rejected(.unsupported)),
      ("Unsupported hover", .hovering(.unsupported)), ("Idle", .idle),
    ]
    let host = Host()
    for (name, state) in states {
      try host.show(.hovering(.image))
      try expect(host, hovering: true, "Hover before \(name)")
      try host.show(state)
      try expect(host, hovering: false, name)
    }
    try host.show(.hovering(.image))
    try expect(host, hovering: true, "Hover after every other state")
  }

  static func verifyAnimation() throws {
    let host = Host()
    try host.show(.reaching(.image))
    host.card.apply(state: .hovering(.text), animated: true)
    let start = try measure(host, after: 0)
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      try require(start.width < 43, "The badge jumped to \(start.width) pt instead of growing")
    }
    try host.settle()
    try expect(host, hovering: true, "The finished animation")
    host.card.apply(state: .reaching(.text), animated: true)
    try host.settle()
    try expect(host, hovering: false, "The finished return")
  }

  private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw Failure(description: message) }
  }
}
