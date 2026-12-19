import AppKit
import ClipCore
import QuartzCore

/// The black notch shape behind the panels: its curve against points traced from the owner's
/// reference recording, its springs, and the shell window's life. Windows stay off screen.
/// `--render <file.png>` draws the open and half-open shapes for a look, ordering no window.
@main
@MainActor
enum NotchShellAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
    if !ok { throw Failure(description: message()) }
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--render" {
        try render(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        return
      }
      try verifyCurve()
      print("Notch curve: the bottom corners and top flares match the reference within 0.6 and 0.8 pt, mirrored, straight between.")
      try verifySprings()
      print("Notch springs: opening overshoots slightly and settles, closing never overshoots.")
      try await verifyWindow()
      print("Notch shell: off-screen open, interrupted close, reopen and final close passed.")
    } catch {
      print("NotchShellAppProbe failed: \(error)")
      exit(1)
    }
  }

  /// Off every display, so nothing shows.
  static let geometry = NotchGeometry(screenFrame: NSRect(x: -6000, y: 0, width: 1800, height: 1169),
                                      menuBarHeight: 38, notchWidth: 220)

  /// Edge points traced from the recording (1.85 px/pt), as distances from the corner.
  static let bottomCorner: [(dx: CGFloat, dy: CGFloat)] = [(2, 63), (4, 57), (6, 51), (11, 39), (15, 33), (20, 25), (26, 20), (38, 11), (50, 6), (62, 3)]
  static let topFlare: [(dx: CGFloat, dy: CGFloat)] = [(36, 4), (25, 10), (18, 16), (13, 22), (9, 28), (6, 34), (4, 40), (2, 46)]

  static func verifyCurve() throws {
    let outline = NotchOutline.open(geometry)
    let path = outline.path, body = outline.body
    try require(body.maxY == geometry.screenFrame.maxY && body.width == 880, "The shape does not reach the top of the screen")
    for (dx, dy) in bottomCorner {
      let x = dx / 1.85, y = dy / 1.85
      for side in [(body.minX + x, 1.0), (body.maxX - x, -1.0)] as [(CGFloat, CGFloat)] {
        let edge = edgeX(path, y: body.minY + y, near: side.0, inward: side.1)
        try require(abs(edge - side.0) < 0.6 || abs(edgeY(path, x: side.0, near: body.minY + y) - (body.minY + y)) < 0.6,
                    "The bottom corner is off the reference at (\(dx), \(dy)) px")
      }
    }
    for (dx, dy) in topFlare {
      let x = dx / 1.85, y = body.maxY - dy / 1.85
      for side in [body.minX - x, body.maxX + x] {
        try require(nearEdge(path, CGPoint(x: side, y: y), within: 0.8), "The top flare is off the reference at (\(dx), \(dy)) px")
      }
    }
    try require(path.contains(CGPoint(x: body.minX + 0.5, y: body.midY)) && !path.contains(CGPoint(x: body.minX - 0.5, y: body.midY)),
                "The sides are not straight")
    // Every outline has the same elements, or Core Animation could not interpolate them.
    let closed = NotchOutline.closed(geometry, hasNotch: true), flat = NotchOutline.closed(geometry, hasNotch: false)
    try require(elements(path) == elements(closed.path) && elements(path) == elements(flat.path), "Outlines differ in structure")
    try require(closed.path.boundingBox == geometry.notchRect, "The closed shape is not the notch")
    try require(flat.path.boundingBox.height == 0, "Without a notch the closed shape must vanish")
  }

  private static func elements(_ path: CGPath) -> [Int32] {
    var out: [Int32] = []
    path.applyWithBlock { out.append($0.pointee.type.rawValue) }
    return out
  }
  private static func nearEdge(_ path: CGPath, _ p: CGPoint, within d: CGFloat) -> Bool {
    let around = (0..<16).map { i -> Bool in
      let a = CGFloat(i) * .pi / 8
      return path.contains(CGPoint(x: p.x + d * cos(a), y: p.y + d * sin(a)))
    }
    return around.contains(true) && around.contains(false)
  }
  private static func edgeX(_ path: CGPath, y: CGFloat, near x: CGFloat, inward: CGFloat) -> CGFloat {
    stride(from: -4, through: 4, by: 0.05).map { x + $0 * inward }.first { path.contains(CGPoint(x: $0, y: y)) } ?? .infinity
  }
  private static func edgeY(_ path: CGPath, x: CGFloat, near y: CGFloat) -> CGFloat {
    stride(from: -4, through: 4, by: 0.05).map { y + $0 }.first { path.contains(CGPoint(x: x, y: $0)) } ?? .infinity
  }

  /// The damped spring's overshoot and peak time, from its constants.
  static func verifySprings() throws {
    func ratio(_ m: NotchMotion) -> Double { Double(m.damping) / (2 * Double(m.stiffness).squareRoot()) }
    let zeta = ratio(.open), omega = Double(NotchMotion.open.stiffness).squareRoot()
    let overshoot = exp(-.pi * zeta / (1 - zeta * zeta).squareRoot())
    let peak = .pi / (omega * (1 - zeta * zeta).squareRoot())
    try require((0.005...0.03).contains(overshoot) && (0.32...0.42).contains(peak),
                "Opening peaks \(overshoot) past its size at \(peak) s; the reference is about 0.016 at 0.37 s")
    try require(ratio(.close) > 0.99, "Closing bounces")
  }

  static func verifyWindow() async throws {
    let shell = NotchShell()
    shell.open(in: geometry, hasNotch: true, animated: true)
    guard let window = shell.shellWindow else { throw Failure(description: "No shell window") }
    try require(window.isVisible && !window.canBecomeKey, "The shell is hidden or can take focus")
    try require(window.frame == NotchShell.frame(for: geometry) && window.frame.maxY == geometry.screenFrame.maxY,
                "The shell does not cover the menu-bar strip")
    try require(window.frame.width != 440, "The shell could be mistaken for a 440 pt panel")
    let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    func order() -> [Int] {
      (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [])
        .compactMap { $0[kCGWindowNumber as String] as? Int }
        .filter { $0 == window.windowNumber || $0 == panel.windowNumber }
    }
    // A click on the strip raises the shell among its equals; it must stay behind the panels.
    window.orderFrontRegardless()
    try await Task.sleep(for: .milliseconds(100))
    try require(panel.level > window.level && order() == [panel.windowNumber, window.windowNumber],
                "Raising the shell covered the panels")
    let open = NotchOutline.open(geometry).offsetBy(dx: -window.frame.minX, dy: -window.frame.minY).path
    try require(shell.outlinePath?.boundingBox == open.boundingBox, "The open shape has the wrong size")
    shell.fill = NSColor(PanelBackgroundStyle.orbit.color)
    try require((window.contentView?.layer?.sublayers?.first as? CAShapeLayer)?.fillColor == NSColor(PanelBackgroundStyle.orbit.color).cgColor,
                "The menu-bar strip and flares don't follow the panel background")
    // A close interrupted by an open must not hide the window when its animation would have ended.
    shell.close(animated: true)
    try require(window.isVisible, "Closing should animate")
    shell.open(in: geometry, hasNotch: true, animated: true)
    try await Task.sleep(for: .milliseconds(1_000))
    try require(window.isVisible && shell.outlinePath?.boundingBox == open.boundingBox, "An interrupted close hid the open shape")
    shell.close(animated: true)
    let deadline = ContinuousClock.now + .seconds(3)
    while window.isVisible {
      try require(ContinuousClock.now < deadline, "The closed shell stayed on screen")
      try await Task.sleep(for: .milliseconds(20))
    }
    // Reduce Motion: no animation either way.
    shell.open(in: geometry, hasNotch: false, animated: false)
    try require(shell.isVisible, "The shell did not open without animation")
    shell.close(animated: false)
    try require(!shell.isVisible, "The shell did not close at once without animation")
  }

  static func render(to url: URL) throws {
    let size = CGSize(width: 1100, height: 860)
    guard let context = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw Failure(description: "No bitmap") }
    context.scaleBy(x: 2, y: 2)
    context.setFillColor(CGColor(srgbRed: 0.87, green: 0.52, blue: 0.35, alpha: 1))
    context.fill(CGRect(origin: .zero, size: size))
    let body = NotchOutline.open(geometry)
    context.addPath(body.offsetBy(dx: size.width / 2 - body.body.midX, dy: size.height - body.body.maxY).path)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fillPath()
    guard let image = context.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw Failure(description: "No image") }
    try data.write(to: url)
  }
}
