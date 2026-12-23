import AppKit
import QuartzCore

/// The moving parts of the Agents pages. The render server plays them from a few prepared pictures,
/// so Orbit itself has no timer and draws no frame. They move only while they can be seen and an
/// agent works, and never with Reduce Motion or while the screens sleep: then they are a still picture.
/// The layer itself never turns or moves, so nothing leaves its box.
final class AgentMotionView: NSView {
  enum Kind: Equatable { case icon(AgentThinking), square(AgentEffect) }

  /// Only probes replace these.
  static var reduceMotion: () -> Bool = { OrbitMotion.reduceMotion }
  static var isSeen: (NSWindow) -> Bool = { $0.occlusionState.contains(.visible) }
  static private(set) var asleep = false
  /// Where in its loop the still picture is.
  static var stillPhase: CGFloat = 0.3

  var kind: Kind { didSet { if kind != oldValue { rebuild() } } }
  /// An agent works. The view is hidden otherwise.
  var running = false { didSet { isHidden = !running; refresh() } }
  private let tint: NSColor
  /// The colour, and the mask on it that carries the drawing.
  private let ink = CALayer(), drawing = CALayer()
  /// Draws the pictures while the still one stands. They are let go when it stops.
  private var preparing: Task<Void, Never>?, round = 0
  private var built = NSSize.zero
  private(set) var isMoving = false

  init(_ kind: Kind, tint: NSColor = NotchInk.mint) {
    self.kind = kind
    self.tint = tint
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    ink.mask = drawing
    ink.magnificationFilter = .nearest
    layer?.addSublayer(ink)
    isHidden = true
    setAccessibilityElement(false)
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(slept), name: NSWorkspace.screensDidSleepNotification, object: nil)
    center.addObserver(self, selector: #selector(woke), name: NSWorkspace.screensDidWakeNotification, object: nil)
    center.addObserver(self, selector: #selector(refresh), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
  }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  @objc private func slept() { Self.asleep = true; refresh() }
  @objc private func woke() { Self.asleep = false; refresh() }
  override func viewWillMove(toWindow next: NSWindow?) {
    super.viewWillMove(toWindow: next)
    let name = NSWindow.didChangeOcclusionStateNotification
    if let window { NotificationCenter.default.removeObserver(self, name: name, object: window) }
    if let next { NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: next) }
  }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); refresh() }
  override func viewDidHide() { super.viewDidHide(); refresh() }
  override func viewDidUnhide() { super.viewDidUnhide(); refresh() }
  override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); rebuild() }
  override func layout() { super.layout(); if bounds.size != built { rebuild() } }

  @objc private func refresh() {
    let moves = running && window.map(Self.isSeen) == true && !isHiddenOrHasHiddenAncestor && !Self.reduceMotion() && !Self.asleep
    guard moves != isMoving else { return }
    isMoving = moves
    if moves { play() } else { stop() }
  }

  private func stop() {
    preparing?.cancel()
    preparing = nil
    ink.removeAnimation(forKey: "activity")
    drawing.removeAnimation(forKey: "activity")
  }

  private func rebuild() {
    stop()
    isMoving = false
    built = bounds.size
    guard bounds.width > 0, bounds.height > 0 else { return }
    let side = min(bounds.width, bounds.height), scale = window?.backingScaleFactor ?? 2
    let still = AgentMotionPictures.draw(kind, side: side, scale: scale, tint: tint.cgColor, phase: Self.stillPhase)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ink.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    ink.backgroundColor = still.colours == nil ? tint.cgColor : nil
    ink.contents = still.colours
    drawing.frame = ink.bounds
    drawing.contentsScale = scale
    drawing.contents = still.drawing
    CATransaction.commit()
    refresh()
  }

  private func play() {
    let kind = kind, side = built.width < built.height ? built.width : built.height, scale = window?.backingScaleFactor ?? 2, tint = tint.cgColor
    guard side > 0 else { return }
    round += 1
    preparing = Task.detached(priority: .userInitiated) { [weak self, round] in
      guard let pictures = AgentMotionPictures(kind, side: side, scale: scale, tint: tint) else { return }
      RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self?.show(pictures, round) } }
      CFRunLoopWakeUp(CFRunLoopGetMain())
    }
  }

  private func show(_ pictures: AgentMotionPictures, _ made: Int) {
    guard made == round, isMoving else { return }
    preparing = nil
    drawing.add(pictures.animation(pictures.drawings), forKey: "activity")
    if !pictures.colours.isEmpty { ink.add(pictures.animation(pictures.colours), forKey: "activity") }
  }
}

/// One loop, drawn on any thread.
struct AgentMotionPictures: @unchecked Sendable {
  let kind: AgentMotionView.Kind
  private(set) var drawings: [CGImage] = [], colours: [CGImage] = []

  /// Nil when it is no longer wanted.
  init?(_ kind: AgentMotionView.Kind, side: CGFloat, scale: CGFloat, tint: CGColor) {
    self.kind = kind
    let count = Self.count(kind)
    for i in 0..<count {
      guard !Task.isCancelled else { return nil }
      let one = Self.draw(kind, side: side, scale: scale, tint: tint, phase: CGFloat(i) / CGFloat(count))
      guard let drawing = one.drawing else { return nil }
      drawings.append(drawing)
      if let colour = one.colours { colours.append(colour) }
    }
  }

  static func draw(_ kind: AgentMotionView.Kind, side: CGFloat, scale: CGFloat, tint: CGColor, phase: CGFloat) -> (drawing: CGImage?, colours: CGImage?) {
    switch kind {
    case .icon(let icon): (AgentArt.icon(icon, side: side, scale: scale, phase: phase), nil)
    case .square(let effect): (AgentArt.square(effect, side: side, scale: scale, phase: phase), effect == .rain ? AgentArt.rainInk(tint, phase: phase) : nil)
    }
  }

  /// Seconds for one loop.
  static func loop(_ kind: AgentMotionView.Kind) -> Double {
    switch kind {
    case .icon(.orbit): 1.8
    case .icon(.twoMoons): 2.6
    case .icon(.system): 3.2
    case .square(.dither): 7
    case .square(.halftone), .square(.ascii), .square(.letters), .square(.orbits): 6
    case .square(.blocks), .square(.build): 5
    case .square(.rain), .square(.ripple): 4
    }
  }

  /// Dots grow and shrink where they are, so one picture melts into the next and few are enough. Signs change at once.
  static func melts(_ kind: AgentMotionView.Kind) -> Bool {
    switch kind {
    case .square(.halftone), .square(.build), .square(.ripple), .square(.orbits): true
    default: false
    }
  }

  static func count(_ kind: AgentMotionView.Kind) -> Int {
    let rate: Double = switch kind {
    case .icon: 24
    case .square(.rain): 12
    case .square(.dither): 8
    case .square(let effect): melts(.square(effect)) ? 8 : 10
    }
    return Int((loop(kind) * rate).rounded())
  }

  @MainActor func animation(_ pictures: [CGImage]) -> CAAnimation {
    let play = CAKeyframeAnimation(keyPath: "contents"), melts = Self.melts(kind)
    play.values = melts ? pictures + pictures.prefix(1) : pictures
    play.calculationMode = melts ? .linear : .discrete
    play.duration = Self.loop(kind)
    play.repeatCount = .infinity
    // From the still picture on, so that nothing jumps when it starts.
    play.timeOffset = AgentMotionView.stillPhase * play.duration
    if case .square = kind { play.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: melts ? 24 : 15) }
    return play
  }
}
