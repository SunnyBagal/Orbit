import AppKit
import QuartzCore

/// Standalone AppKit probe for `LibraryBackdrops.swift`:
/// - Verifies every backdrop (`OrbitBackdropView`, `LightFieldBackdropView`, `DotMatrixBackdropView`)
///   builds, retints across dark & light palettes, pauses cleanly on `setActive(false)`
///   (`layer.speed == 0` and zero running animations), resumes on `setActive(true)`, stays static
///   under Reduce Motion, and deallocates without retain cycles.
/// - Optional `--render-screens <dir>` renders backdrop-only PNGs (zero clipboard data).
/// - Optional `--cpu-demo <orbit|lightField|dotMatrix> <seconds> [--paused]` hosts a backdrop-only
///   window for `top -l 5 -pid <pid> -stats cpu` measurement.
@main
@MainActor
enum LibraryBackdropsAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  final class WeakBox<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
  }

  static func main() async {
    _ = NSApplication.shared

    let args = Array(CommandLine.arguments.dropFirst())
    if args.count == 2, args[0] == "--render-screens" {
      NSApp.setActivationPolicy(.prohibited)
      do {
        try renderScreens(to: URL(fileURLWithPath: args[1], isDirectory: true))
        print("Rendered backdrop PNGs to \(args[1]).")
      } catch {
        print("Backdrop screenshot rendering failed: \(error)")
        exit(1)
      }
      return
    }

    if args.count >= 3, args[0] == "--cpu-demo",
       let style = LibraryBackdropStyle(rawValue: args[1]),
       let duration = Double(args[2]) {
      let paused = args.contains("--paused")
      NSApp.setActivationPolicy(.accessory)
      await runCPUDemo(style: style, duration: duration, paused: paused)
      return
    }

    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verifyAllBackdrops()
      print("LibraryBackdrops probe passed: all 3 backdrops build, retint, pause, resume, honor Reduce Motion, and release cleanly.")
    } catch {
      print("LibraryBackdropsAppProbe failed: \(error)")
      exit(1)
    }
  }

  // MARK: - Functional & Lifecycle Verification

  private static func verifyAllBackdrops() async throws {
    let palettes: [BackdropPalette] = [.liftedSlate, .warmGraphite, .daylightPaper]

    for style in LibraryBackdropStyle.allCases {
      var weakBackdrop: WeakBox<BaseLibraryBackdropView>?

      autoreleasepool {
        let frame = NSRect(x: -10_000, y: -10_000, width: 960, height: 640)
        let window = NSWindow(
          contentRect: frame,
          styleMask: .borderless,
          backing: .buffered,
          defer: false
        )
        let view = style.makeView(frame: NSRect(origin: .zero, size: frame.size), palette: .liftedSlate)
        guard let backdrop = view as? BaseLibraryBackdropView else {
          fatalError("Expected BaseLibraryBackdropView for \(style.rawValue)")
        }
        weakBackdrop = WeakBox(backdrop)

        var reduced = false
        backdrop.reduceMotionProvider = { reduced }
        window.contentView = backdrop
        window.layoutIfNeeded()
        window.displayIfNeeded()

        do {
          // 1. Active with Reduce Motion OFF -> running GPU animations at speed 1.
          try require(backdrop.layer?.speed == 1, "\(style.rawValue): expected layer.speed == 1 while active")
          try require(backdrop.runningAnimationCount() > 0,
                      "\(style.rawValue): expected running Core Animation animations while active")

          // 2. Retinting updates canvas background color immediately without rebuilding view.
          for palette in palettes {
            backdrop.palette = palette
            try require(colorsMatch(backdrop.layer?.backgroundColor, palette.base.cgColor),
                        "\(style.rawValue): layer background did not update for palette retint")
          }

          // 3. setActive(false) freezes in place: the layer clock stops (speed 0) and the
          //    animations stay attached, so nothing snaps back to its rest pose while the
          //    window is still on screen (app inactive) and nothing advances.
          let moving = animatedLayers(in: backdrop.layer!)
          try require(!moving.isEmpty, "\(style.rawValue): no animated layer found")
          CATransaction.flush()
          RunLoop.current.run(until: Date().addingTimeInterval(0.3)) // let the animations run
          backdrop.setActive(false)
          CATransaction.flush()
          try require(backdrop.layer?.speed == 0, "\(style.rawValue): setActive(false) did not set layer.speed = 0")
          try require(backdrop.runningAnimationCount() > 0,
                      "\(style.rawValue): setActive(false) removed the animations (moons/pools snap to rest)")
          let frozen = moving.map(presentationState)
          RunLoop.current.run(until: Date().addingTimeInterval(0.4))
          try require(moving.map(presentationState) == frozen,
                      "\(style.rawValue): paused backdrop kept advancing")

          // 4. setActive(true) resumes from the frozen pose, without restarting.
          backdrop.setActive(true)
          try require(backdrop.layer?.speed == 1, "\(style.rawValue): setActive(true) did not restore layer.speed = 1")
          try require(backdrop.runningAnimationCount() > 0,
                      "\(style.rawValue): setActive(true) left no animations")
          let resumed = moving.map(presentationState)
          try require(zip(resumed, frozen).allSatisfy { $0.isClose(to: $1) },
                      "\(style.rawValue): resume jumped away from the paused pose")

          // 5. Reduce Motion ON -> completely static (zero running animations).
          reduced = true
          backdrop.refreshReduceMotion()
          try require(backdrop.runningAnimationCount() == 0,
                      "\(style.rawValue): Reduce Motion ON left \(backdrop.runningAnimationCount()) running animations")

          // Even calling setActive(true) while Reduce Motion is ON must stay static.
          backdrop.setActive(false)
          backdrop.setActive(true)
          try require(backdrop.runningAnimationCount() == 0,
                      "\(style.rawValue): setActive(true) ignored Reduce Motion")

          // 6. Reduce Motion OFF -> animations restore.
          reduced = false
          backdrop.refreshReduceMotion()
          try require(backdrop.runningAnimationCount() > 0,
                      "\(style.rawValue): Reduce Motion OFF did not restore animations")
        } catch {
          print("Verification error in \(style.rawValue): \(error)")
          exit(1)
        }

        backdrop.setActive(false)
        window.contentView = nil
        window.orderOut(nil)
      }

      try await eventually("\(style.rawValue): backdrop leaked after window teardown", timeout: 2.0) {
        weakBackdrop?.value == nil
      }
      print("  PASS \(style.rawValue): build, retint, pause/resume, Reduce Motion, leak-free teardown.")
    }
  }

  // MARK: - Backdrop-only Screenshot Renderer (Zero Clipboard Data)

  private static func renderScreens(to directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let specs: [(String, LibraryBackdropStyle, BackdropPalette)] = [
      ("backdrop-orbit-lifted-slate.png", .orbit, .liftedSlate),
      ("backdrop-orbit-warm-graphite.png", .orbit, .warmGraphite),
      ("backdrop-orbit-daylight-paper.png", .orbit, .daylightPaper),
      ("backdrop-lightfield-lifted-slate.png", .lightField, .liftedSlate),
      ("backdrop-lightfield-warm-graphite.png", .lightField, .warmGraphite),
      ("backdrop-lightfield-daylight-paper.png", .lightField, .daylightPaper),
      ("backdrop-dotmatrix-lifted-slate.png", .dotMatrix, .liftedSlate),
      ("backdrop-dotmatrix-warm-graphite.png", .dotMatrix, .warmGraphite),
      ("backdrop-dotmatrix-daylight-paper.png", .dotMatrix, .daylightPaper),
    ]

    let size = NSSize(width: 960, height: 640)
    for (filename, style, palette) in specs {
      let window = NSWindow(
        contentRect: NSRect(origin: NSPoint(x: -10_000, y: -10_000), size: size),
        styleMask: .borderless,
        backing: .buffered,
        defer: false
      )
      window.isOpaque = true
      window.backgroundColor = palette.base
      let view = style.makeView(frame: NSRect(origin: .zero, size: size), palette: palette)
      if let base = view as? BaseLibraryBackdropView {
        base.reduceMotionProvider = { true } // Capture exact resting composition deterministically.
      }
      window.contentView = view
      window.layoutIfNeeded()
      window.displayIfNeeded()
      CATransaction.flush()

      guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
        throw Failure(description: "Could not create bitmap rep for \(filename)")
      }
      view.cacheDisplay(in: view.bounds, to: rep)
      window.contentView = nil

      guard let png = rep.representation(using: .png, properties: [:]) else {
        throw Failure(description: "Could not encode PNG for \(filename)")
      }
      try png.write(to: directory.appendingPathComponent(filename))
    }
  }

  private struct PresentationState: Equatable {
    let x: CGFloat, y: CGFloat, opacity: Float
    func isClose(to other: PresentationState) -> Bool {
      abs(x - other.x) < 1 && abs(y - other.y) < 1 && abs(opacity - other.opacity) < 0.01
    }
  }

  private static func animatedLayers(in layer: CALayer) -> [CALayer] {
    var found = (layer.animationKeys()?.isEmpty == false) ? [layer] : []
    for child in layer.sublayers ?? [] { found += animatedLayers(in: child) }
    if let mask = layer.mask { found += animatedLayers(in: mask) }
    return found
  }

  private static func presentationState(_ layer: CALayer) -> PresentationState {
    let p = layer.presentation() ?? layer
    return PresentationState(x: p.position.x, y: p.position.y, opacity: p.opacity)
  }

  // MARK: - Live CPU Measurement Harness (No Clipboard Data)

  private static func runCPUDemo(style: LibraryBackdropStyle, duration: Double, paused: Bool) async {
    let size = NSSize(width: 1024, height: 660)
    let origin = NSScreen.main.map {
      NSPoint(x: $0.visibleFrame.midX - size.width / 2, y: $0.visibleFrame.midY - size.height / 2)
    } ?? NSPoint(x: 120, y: 120)
    let window = NSWindow(
      contentRect: NSRect(origin: origin, size: size),
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.level = .normal
    window.isOpaque = true
    window.backgroundColor = BackdropPalette.liftedSlate.base
    let view = style.makeView(frame: NSRect(origin: .zero, size: size), palette: .liftedSlate)
    if let base = view as? BaseLibraryBackdropView {
      base.reduceMotionProvider = { false }
    }
    window.contentView = view
    window.orderFrontRegardless()
    window.layoutIfNeeded()
    window.displayIfNeeded()
    view.setActive(!paused)

    print("CPU_DEMO_PID=\(ProcessInfo.processInfo.processIdentifier) style=\(style.rawValue) paused=\(paused)")
    fflush(stdout)

    let end = Date().addingTimeInterval(duration)
    while Date() < end {
      try? await Task.sleep(for: .milliseconds(100))
    }
    view.setActive(false)
    window.orderOut(nil)
    window.contentView = nil
  }

  // MARK: - Helpers

  private static func colorsMatch(_ lhs: CGColor?, _ rhs: CGColor) -> Bool {
    guard let lhs,
          let a = NSColor(cgColor: lhs)?.usingColorSpace(.sRGB),
          let b = NSColor(cgColor: rhs)?.usingColorSpace(.sRGB) else { return false }
    return abs(a.redComponent - b.redComponent) < 0.01 &&
      abs(a.greenComponent - b.greenComponent) < 0.01 &&
      abs(a.blueComponent - b.blueComponent) < 0.01 &&
      abs(a.alphaComponent - b.alphaComponent) < 0.01
  }

  private static func eventually(_ message: String, timeout: TimeInterval = 2.0, condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      if Date() >= deadline { throw Failure(description: message) }
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw Failure(description: message) }
  }
}
