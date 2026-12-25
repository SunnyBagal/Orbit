import AppKit
import QuartzCore

/// How soon the words in the notch can be read: the entrance every page there shares, its end state,
/// a page that changes while the shape still moves, and Reduce Motion. Also that the shape's ended move leaves.
/// Windows stay off screen.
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
    // Inside the app's own event loop, so that what stays or leaves here does so in the app.
    // From a run loop block, so main-queue work still runs in there.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
      MainActor.assumeIsolated { NSApp.run() }
    }
    do {
      while !NSApp.isRunning { try await Task.sleep(for: .milliseconds(10)) }
      try entrance()
      for _ in 0..<3 { try await entranceLeaves() }
      try await pageChange()
      for _ in 0..<3 {
        for words in [false, true] { try await shapeLeaves(words: words) }
      }
      try await turnedRound()
      try await closedAtOnce()
      for covered in [false, true] { try await hiddenOnTheWay(covered: covered) }
      try reduceMotion()
      try withoutMotion()
      for ended in [false, true] { try await released(ended: ended) }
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

  /// A page that comes in while the shape is still: its ended entrance leaves by itself, with nothing else changing.
  static func entranceLeaves() async throws {
    let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
    guard let content = panel.contentView else { throw Failure(description: "No content") }
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    panel.reveal(in: geometry, hasNotch: true, animated: false)
    try await Task.sleep(for: .milliseconds(100))
    let view = page()
    content.addSubview(view)
    view.enterNotch(reduceMotion: false)
    let started = CACurrentMediaTime()
    try require(!animations(view).isEmpty, "The words do not fade in")
    var gone = 0.0
    while !animations(view).isEmpty {
      try require(CACurrentMediaTime() - started < 1, "The words' ended entrance stays: \(animations(view).keys.sorted())")
      try await Task.sleep(for: .milliseconds(10))
      gone = CACurrentMediaTime() - started
    }
    print(String(format: "The words' entrance was gone after %.0f ms, shape still", gone * 1000))
    try require(gone >= NotchMotion.contentFadeIn - 0.02, "The words' entrance was cut short")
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

  /// The shape's ended move leaves the panel's mask by itself, with nothing else changing. Only the keys are read while it waits.
  static func shapeLeaves(words: Bool) async throws {
    let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
    guard let content = panel.contentView else { throw Failure(description: "No content") }
    func filled() -> NSView {
      let view = page()
      guard words else { return view }
      let label = NSTextField(labelWithString: "Made-up words")
      label.frame = NSRect(x: 12, y: 300, width: 300, height: 20)
      view.addSubview(label)
      return view
    }
    let first = filled()
    content.addSubview(first)
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    panel.reveal(in: geometry, hasNotch: true, animated: true)
    try await Task.sleep(for: .milliseconds(60))
    first.removeFromSuperview()
    content.addSubview(filled())
    panel.reveal(in: geometry, hasNotch: true, animated: true)
    let mask = content.layer?.mask as? CAShapeLayer, started = CACurrentMediaTime()
    try require(mask?.animation(forKey: "notch-path") != nil, "The shape does not move")
    var gone = 0.0
    while !(mask?.animationKeys() ?? []).isEmpty {
      try require(CACurrentMediaTime() - started < 1, "The shape's ended move stays on the mask, \(words ? "page with words" : "empty page")")
      try await Task.sleep(for: .milliseconds(10))
      gone = CACurrentMediaTime() - started
    }
    print(String(format: "The shape's move was gone after %.0f ms, %@", gone * 1000, words ? "page with words" : "empty page"))
    try require(gone >= NotchMotion.duration - 0.02, "The shape's move was cut short")
  }

  /// An opening sent back halfway: the end of the first move leaves the second one alone.
  static func turnedRound() async throws {
    let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
    guard let content = panel.contentView else { throw Failure(description: "No content") }
    content.addSubview(page())
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    let closed = NotchOutline.closed(geometry, hasNotch: true).offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY).path
    var looks = 0
    for _ in 0..<5 where looks == 0 {
      panel.reveal(in: geometry, hasNotch: true, animated: true)
      let opened = CACurrentMediaTime()
      try await Task.sleep(for: .milliseconds(150))
      guard let mask = content.layer?.mask as? CAShapeLayer else { throw Failure(description: "No mask") }
      NotchMotion.move(mask, to: closed, timing: NotchMotion.closeTiming)
      let turned = CACurrentMediaTime()
      while true {
        let runs = mask.animation(forKey: "notch-path") != nil, now = CACurrentMediaTime()
        // Read before the clock, so a busy Mac can't make a move that has rightly ended look cut short.
        if now - turned < NotchMotion.duration - 0.02 {
          try require(runs, "The way back was cut short after \(Int((now - turned) * 1000)) ms")
          if now - opened > NotchMotion.duration + 0.03 { looks += 1 }
        } else if !runs { break }
        try require(now - turned < 1, "The way back stays on the mask")
        try await Task.sleep(for: .milliseconds(10))
      }
      let shown = (mask.presentation() ?? mask).path?.boundingBoxOfPath ?? .null, goal = closed.boundingBoxOfPath
      try require(abs(shown.minY - goal.minY) < 0.5 && abs(shown.width - goal.width) < 0.5, "The shape did not end in the notch")
    }
    try require(looks > 0, "The Mac was too busy to look at the way back after the first move's end")
    print("Turned round halfway: the way back ran to its end, looked at \(looks) times after the first move's end")
  }

  /// Waits until nothing moves on the mask any more. Returns how long that took.
  @discardableResult
  static func still(_ mask: CALayer, _ what: String, since started: Double = CACurrentMediaTime()) async throws -> Double {
    while !(mask.animationKeys() ?? []).isEmpty {
      try require(CACurrentMediaTime() - started < 1, "The ended move stays: \(what)")
      try await Task.sleep(for: .milliseconds(10))
    }
    return CACurrentMediaTime() - started
  }

  /// An opening closed in the same turn of the loop: the way back replaces it and runs its whole length.
  static func closedAtOnce() async throws {
    let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
    guard let content = panel.contentView else { throw Failure(description: "No content") }
    content.addSubview(page())
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    panel.reveal(in: geometry, hasNotch: true, animated: true)
    guard let mask = content.layer?.mask as? CAShapeLayer else { throw Failure(description: "No mask") }
    let closed = NotchOutline.closed(geometry, hasNotch: true).offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY).path
    NotchMotion.move(mask, to: closed, timing: NotchMotion.closeTiming)
    let gone = try await still(mask, "closed at once")
    print(String(format: "Closed at once: the way back was gone after %.0f ms", gone * 1000))
    try require(gone >= NotchMotion.duration - 0.02, "Closed at once: the way back was cut short")
    try require(mask.path?.boundingBoxOfPath == closed.boundingBoxOfPath, "Closed at once: the shape is not in the notch")
  }

  /// The panel ordered out, or covered by another, 100 ms into an opening. Says whether the end is reported meanwhile;
  /// whatever is left then must be gone after the next opening, animated or not.
  static func hiddenOnTheWay(covered: Bool) async throws {
    let what = covered ? "Covered" : "Ordered out"
    for animated in [true, false] {
      let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
      let cover = OrbitPanel.make(frame: geometry.leftPanelRect.insetBy(dx: -40, dy: -40), background: .slate, edge: .left)
      guard let content = panel.contentView else { throw Failure(description: "No content") }
      let view = page()
      content.addSubview(view)
      panel.orderFrontRegardless()
      defer { panel.orderOut(nil); cover.orderOut(nil) }
      panel.reveal(in: geometry, hasNotch: true, animated: true)
      guard let mask = content.layer?.mask as? CAShapeLayer else { throw Failure(description: "No mask") }
      try await Task.sleep(for: .milliseconds(100))
      if covered { cover.orderFrontRegardless() } else { panel.orderOut(nil) }
      try await Task.sleep(for: .milliseconds(700))
      let left = (mask.animationKeys() ?? []) + animations(view).keys.sorted()
      print("\(what) on the way: \(left.isEmpty ? "the end was reported meanwhile" : "still there after 0.8 s: \(left)")"
            + ", window seen as visible: \(panel.occlusionState.contains(.visible))")
      cover.orderOut(nil)
      panel.reveal(in: geometry, hasNotch: true, animated: animated)
      panel.orderFrontRegardless()
      try require(animated == (mask.animation(forKey: "notch-path") != nil), "\(what): the next opening is not as asked")
      try await still(mask, "\(what), next opening")
      let end = CACurrentMediaTime()
      while !animations(view).isEmpty {
        try require(CACurrentMediaTime() - end < 1, "\(what): the words' entrance stays after the next opening")
        try await Task.sleep(for: .milliseconds(10))
      }
      let open = NotchOutline.open(geometry).offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY).path
      try require(mask.path?.boundingBoxOfPath == open.boundingBoxOfPath && view.layer?.opacity == 1, "\(what): the next opening is not whole")
    }
  }

  /// A shape and a page let go on the way, or after their end, are freed: waiting for the end keeps neither alive.
  static func released(ended: Bool) async throws {
    let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
    guard let content = panel.contentView else { throw Failure(description: "No content") }
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    weak var mask: CALayer?
    weak var view: NSView?
    autoreleasepool {
      let new = page()
      content.addSubview(new)
      panel.reveal(in: geometry, hasNotch: true, animated: true)
      view = new
      mask = content.layer?.mask
    }
    try require(view != nil && mask != nil, "Nothing to let go")
    try await Task.sleep(for: .milliseconds(ended ? 600 : 50))
    autoreleasepool {
      view?.removeFromSuperview()
      content.layer?.mask = nil
    }
    let started = CACurrentMediaTime()
    while mask != nil || view != nil {
      try require(CACurrentMediaTime() - started < 1, "Let go \(ended ? "after its end" : "on the way"), still alive: shape \(mask != nil), page \(view != nil)")
      try await Task.sleep(for: .milliseconds(10))
    }
    print(String(format: "Let go %@: freed after %.0f ms", ended ? "after its end" : "on the way", (CACurrentMediaTime() - started) * 1000))
    // Past the time the move would have ended.
    try await Task.sleep(for: .milliseconds(400))
  }

  /// No motion asked for, from closed and in the middle of an opening: open at once, with nothing left to wait for.
  static func withoutMotion() throws {
    for halfway in [false, true] {
      let panel = OrbitPanel.make(frame: geometry.leftPanelRect, background: .slate, edge: .left)
      if halfway { panel.reveal(in: geometry, hasNotch: true, animated: true) }
      panel.reveal(in: geometry, hasNotch: true, animated: false)
      let open = NotchOutline.open(geometry).offsetBy(dx: -panel.frame.minX, dy: -panel.frame.minY).path
      guard let mask = panel.contentView?.layer?.mask as? CAShapeLayer else { throw Failure(description: "No mask") }
      try require((mask.animationKeys() ?? []).isEmpty && mask.path?.boundingBoxOfPath == open.boundingBoxOfPath,
                  "Without motion the shape is not simply open")
    }
  }

  static func reduceMotion() throws {
    let view = page()
    view.enterNotch(reduceMotion: true)
    try require((view.layer?.animationKeys() ?? []).isEmpty && view.layer?.opacity == 1, "With Reduce Motion the words still move")
    try requireSharp(view)
  }
}
