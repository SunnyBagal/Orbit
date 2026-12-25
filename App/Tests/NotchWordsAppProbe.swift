import AppKit
import QuartzCore

/// How soon the words in the notch can be read: the entrance every page there shares, its end state,
/// a page that changes while the shape still moves, and Reduce Motion. Windows stay off screen.
@main
@MainActor
enum NotchWordsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
    if !ok { throw Failure(description: message()) }
  }
  static let geometry = NotchGeometry(screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982), menuBarHeight: 38,
                                      notchWidth: 220, panelSize: NSSize(width: 440, height: 600))

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    // Inside the app's own event loop: without it Core Animation sometimes leaves an ended animation on its layer.
    // From a run loop block, so main-queue work still runs in there.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
      MainActor.assumeIsolated { NSApp.run() }
    }
    do {
      while !NSApp.isRunning { try await Task.sleep(for: .milliseconds(10)) }
      try entrance()
      try await pageChange()
      try reduceMotion()
      print("Notch words: soon readable, sharp, whole at the end, also when the page changes on the way and with Reduce Motion.")
    } catch {
      print("Notch words probe failed: \(error)")
      exit(1)
    }
  }

  static func page() -> NSView {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 600))
    view.wantsLayer = true
    return view
  }

  /// Seconds until this animation has gone the given part of its way to `goal`, from its own curve (computed, not seen).
  static func time(_ a: CABasicAnimation, reaches goal: Double) -> Double {
    let from = (a.fromValue as? NSNumber)?.doubleValue ?? 0, to = (a.toValue as? NSNumber)?.doubleValue ?? 0
    var p = [[Float]](repeating: [0, 0], count: 4)
    for i in 0..<4 { a.timingFunction?.getControlPoint(at: i, values: &p[i]) }
    func at(_ t: Double, _ axis: Int) -> Double {
      3 * (1 - t) * (1 - t) * t * Double(p[1][axis]) + 3 * (1 - t) * t * t * Double(p[2][axis]) + t * t * t
    }
    let t = stride(from: 0.0, through: 1, by: 0.0005).first { from + (to - from) * at($0, 1) >= goal } ?? 1
    return at(t, 0) * a.duration
  }

  static func animations(_ view: NSView) -> [String: CABasicAnimation] {
    guard let layer = view.layer else { return [:] }
    return Dictionary(uniqueKeysWithValues: (layer.animationKeys() ?? []).compactMap { key in
      (layer.animation(forKey: key) as? CABasicAnimation).map { (key, $0) }
    })
  }

  static func requireSharp(_ view: NSView) throws {
    try require((view.layer?.filters ?? []).isEmpty && !view.layerUsesCoreImageFilters, "The words are drawn through a filter")
  }

  static func entrance() throws {
    let view = page()
    view.enterNotch(reduceMotion: false)
    let running = animations(view)
    guard let fade = running["notch-enter-opacity"] else { throw Failure(description: "The words do not fade in") }
    let readable = time(fade, reaches: 0.8), last = running.values.map(\.duration).max() ?? 0
    print(String(format: "Words 80 %% visible after %.0f ms, all still after %.0f ms (computed from the curve)", readable * 1000, last * 1000))
    try require(readable <= 0.065, "The words are 80 % visible only after \(Int(readable * 1000)) ms")
    try require(last <= 0.105, "The words still move after \(Int(last * 1000)) ms")
    try requireSharp(view)
  }

  /// Another page 60 ms after the first, with the shape still on its way.
  static func pageChange() async throws {
    let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
    guard let content = panel.contentView else { throw Failure(description: "No content") }
    let first = page(), second = page()
    content.addSubview(first)
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    panel.reveal(in: geometry, hasNotch: true, animated: true)
    first.enterNotch(reduceMotion: false)
    try await Task.sleep(for: .milliseconds(60))
    let mask = content.layer?.mask as? CAShapeLayer
    first.removeFromSuperview()
    content.addSubview(second)
    let before = mask?.presentation()?.path.map { $0.copy() ?? $0 }
    panel.reveal(in: geometry, hasNotch: true, animated: true,
                 from: before.flatMap { path in
                   var move = CGAffineTransform(translationX: panel.frame.minX, y: panel.frame.minY)
                   return path.copy(using: &move)
                 })
    second.enterNotch(reduceMotion: false)
    try require(mask?.animation(forKey: "notch-path") != nil, "The shape stopped when the page changed")
    try requireSharp(second)
    // Its length is checked above, from the animation itself. A busy Mac may take the ended one away late.
    func left() -> [String] { (second.layer?.animationKeys() ?? []).filter { $0.hasPrefix("notch-enter") } }
    let started = ContinuousClock.now
    while !left().isEmpty {
      try require(ContinuousClock.now < started + .seconds(3), "The entrance never ended: \(left())")
      try await Task.sleep(for: .milliseconds(20))
    }
    var load = [0.0]
    getloadavg(&load, 1)
    print(String(format: "The new page's entrance was taken away after %.0f ms, load %.1f", (ContinuousClock.now - started) / .milliseconds(1), load[0]))
    for view in [first, second] {
      try requireSharp(view)
      try require(view.layer?.opacity == 1 && CATransform3DIsIdentity(view.layer?.transform ?? CATransform3DMakeScale(2, 2, 2)),
                  "A page is not whole after its entrance")
    }
  }

  static func reduceMotion() throws {
    let view = page()
    view.enterNotch(reduceMotion: true)
    try require((view.layer?.animationKeys() ?? []).isEmpty && view.layer?.opacity == 1, "With Reduce Motion the words still move")
    try requireSharp(view)
  }
}
