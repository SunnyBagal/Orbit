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
      try await verifyTravel()
      try await verifyRetarget()
      print("Notch shell: off-screen open, interrupted close, reopen and final close passed.")
    } catch {
      print("NotchShellAppProbe failed: \(error)")
      exit(1)
    }
  }

  /// Off every display, so nothing shows.
  static let geometry = NotchGeometry(screenFrame: NSRect(x: -6000, y: 0, width: 1800, height: 1169),
                                      menuBarHeight: 38, notchWidth: 220)

  /// The approved Classic study's quarter circles, as distances from the corner: a 38 pt bottom
  /// corner and a 19 pt concave curve where the shape leaves the menu bar.
  static func circle(_ radius: CGFloat) -> [(dx: CGFloat, dy: CGFloat)] {
    stride(from: 8.0, through: 82, by: 7.4).map { degrees in
      let a = CGFloat(degrees) * .pi / 180
      return (radius * (1 - cos(a)), radius * (1 - sin(a)))
    }
  }

  static func verifyCurve() throws {
    let outline = NotchOutline.open(geometry)
    let path = outline.path, body = outline.body
    try require(body.maxY == geometry.screenFrame.maxY && body.width == 880, "The shape does not reach the top of the screen")
    for (x, y) in circle(38) {
      for side in [(body.minX + x, 1.0), (body.maxX - x, -1.0)] as [(CGFloat, CGFloat)] {
        let edge = edgeX(path, y: body.minY + y, near: side.0, inward: side.1)
        try require(abs(edge - side.0) < 0.6 || abs(edgeY(path, x: side.0, near: body.minY + y) - (body.minY + y)) < 0.6,
                    "The bottom corner is off the study at (\(x), \(y))")
      }
    }
    for (x, dy) in circle(19) {
      let y = body.maxY - dy
      for side in [body.minX - x, body.maxX + x] {
        try require(nearEdge(path, CGPoint(x: side, y: y), within: 0.8), "The top curve is off the study at (\(x), \(dy))")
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

  /// The study's 265 ms curve: most of the travel early, a hair past its size, then settled.
  static func verifySprings() throws {
    var points = [[Float]](repeating: [0, 0], count: 4)
    for i in 0..<4 { NotchMotion.timing.getControlPoint(at: i, values: &points[i]) }
    try require(NotchMotion.duration == 0.265 && points[1] == [0.21, 0.93] && points[2] == [0.27, 1.02], "The shape's timing is not the study's")
    var first = [Float](repeating: 0, count: 2), second = first
    NotchMotion.closeTiming.getControlPoint(at: 1, values: &first)
    NotchMotion.closeTiming.getControlPoint(at: 2, values: &second)
    try require((0...1).contains(first[1]) && (0...1).contains(second[1]), "Closing bounces")
    func value(_ t: Float, _ axis: Int) -> Float {
      3 * (1 - t) * (1 - t) * t * points[1][axis] + 3 * (1 - t) * t * t * points[2][axis] + t * t * t
    }
    let half = stride(from: Float(0), through: 1, by: 0.001).first { value($0, 0) >= 0.5 }.map { value($0, 1) } ?? 0
    try require(half > 0.9, "Half-way through, the shape has travelled only \(half)")
  }

  /// What is on screen follows the study's curve in time, not only at its ends. The study's own
  /// Watch to Workspace change, measured in the browser, is 995 pt wide at 83 ms and 1060 at 133.
  static func verifyTravel() async throws {
    func sized(_ w: CGFloat, _ h: CGFloat) -> NotchGeometry {
      NotchGeometry(screenFrame: geometry.screenFrame, menuBarHeight: 38, notchWidth: 220, panelSize: NSSize(width: w / 2, height: h))
    }
    var p = [[Float]](repeating: [0, 0], count: 4)
    for i in 0..<4 { NotchMotion.timing.getControlPoint(at: i, values: &p[i]) }
    func eased(_ x: Double) -> Double {
      func b(_ t: Double, _ a: Int) -> Double { 3 * (1 - t) * (1 - t) * t * Double(p[1][a]) + 3 * (1 - t) * t * t * Double(p[2][a]) + t * t * t }
      var lo = 0.0, hi = 1.0
      for _ in 0..<40 { let m = (lo + hi) / 2; if b(m, 0) < x { lo = m } else { hi = m } }
      return b(lo, 1)
    }
    try require(abs(450 + 630 * eased(83.4 / 265) - 995.5) < 25 && abs(450 + 630 * eased(133.3 / 265) - 1060.4) < 12, "The curve is not the one measured in the study")
    let shell = NotchShell()
    shell.open(in: sized(450, 149), hasNotch: true, animated: false)
    try await Task.sleep(for: .milliseconds(60))
    CATransaction.flush()
    let start = CACurrentMediaTime()
    shell.open(in: sized(1080, 195), hasNotch: true, animated: true)
    CATransaction.flush()
    var worst = 0.0, report: [String] = []
    for _ in 0..<14 {
      try await Task.sleep(for: .milliseconds(18))
      let t = CACurrentMediaTime() - start
      let width = Double(shell.presented?.boundingBox.width ?? 0) - 38
      let wanted = 450 + 630 * eased(min(1, t / 0.265))
      // A frame of slack either way: the sample and the render server's clock are not the same.
      let early = 450 + 630 * eased(min(1, max(0, t - 0.02) / 0.265)), late = 450 + 630 * eased(min(1, (t + 0.02) / 0.265))
      worst = max(worst, width < min(early, late) ? min(early, late) - width : width > max(early, late) ? width - max(early, late) : 0)
      report.append("\(Int(t * 1000)) ms \(Int(width))/\(Int(wanted))")
    }
    print("Travel, on screen / study: " + report.joined(separator: ", "))
    try require(worst < 30, "The shape strays \(Int(worst)) pt from the study's motion")
    shell.close(animated: false)
  }

  /// Another destination chosen mid-flight carries on from what is on screen.
  static func verifyRetarget() async throws {
    func sized(_ w: CGFloat, _ h: CGFloat) -> NotchGeometry {
      NotchGeometry(screenFrame: geometry.screenFrame, menuBarHeight: 38, notchWidth: 220, panelSize: NSSize(width: w / 2, height: h))
    }
    let shell = NotchShell()
    shell.open(in: sized(1080, 195), hasNotch: true, animated: false)
    let frame = shell.shellWindow?.frame
    shell.open(in: sized(450, 149), hasNotch: true, animated: true)
    try require(shell.shellWindow?.frame == frame, "A new destination replaced the shape's window frame")
    try await Task.sleep(for: .milliseconds(40))
    let midway = shell.presented?.boundingBox.width ?? 0
    shell.open(in: sized(1080, 195), hasNotch: true, animated: true)
    try await Task.sleep(for: .milliseconds(1))
    let resumed = shell.presented?.boundingBox.width ?? 0
    print("Retarget: from 1118 toward 488, at \(Int(midway)) when turned round, then \(Int(resumed))")
    try require(midway > 480 && midway < 1120 && resumed > 480 && resumed < 1125, "The shape jumped when it was retargeted")
    shell.close(animated: false)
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
      (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? [])
        .compactMap { $0[kCGWindowNumber as String] as? Int }
        .filter { $0 == window.windowNumber || $0 == panel.windowNumber }
    }
    // A click on the strip raises the shell among its equals; it must stay behind the panels.
    window.orderFrontRegardless()
    try await Task.sleep(for: .milliseconds(100))
    try require(orbitRequestedLevel(window) == .statusBar, "The shell did not request status-bar level")
    try require(orbitRequestedLevel(panel) == OrbitPanel.contentLevel, "The panel did not request content level")
    try require(OrbitPanel.contentLevel.rawValue == NSWindow.Level.statusBar.rawValue + 1,
                "Content must sit one level above the shell")
    try require(window.level.rawValue < NSWindow.Level.normal.rawValue, "The guard did not lower the shell")
    try require(panel.level.rawValue < NSWindow.Level.normal.rawValue, "The guard did not lower the panel")
    // The list can leave a window out for a moment. Wait for both to appear, never for the right order.
    let listed = ContinuousClock.now + .seconds(3)
    while order().count < 2, ContinuousClock.now < listed { try await Task.sleep(for: .milliseconds(20)) }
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
    try require(shell.probeMoveTiming === NotchMotion.closeTiming, "Closing does not use its own curve")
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
