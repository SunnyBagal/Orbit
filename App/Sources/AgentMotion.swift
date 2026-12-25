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
  /// One colour, or several that go over into each other toward the lower right.
  var inks: [NSColor] { didSet { if inks != oldValue { colour() } } }
  /// The colour, and the mask on it that carries the drawing.
  private let ink = CAGradientLayer(), drawing = CALayer()
  /// Draws the pictures while the still one stands. They are let go when it stops.
  private var preparing: Task<Void, Never>?, round = 0
  private var built = NSSize.zero
  /// For a long page: scrolled out of view it rests too. Set before it comes into a window.
  var onlyInView = false
  private weak var clip: NSClipView?
  private(set) var isMoving = false

  init(_ kind: Kind, inks: [NSColor] = [NotchInk.mint]) {
    self.kind = kind
    self.inks = inks
    super.init(frame: .zero)
    wantsLayer = true
    layer?.masksToBounds = true
    ink.mask = drawing
    (ink.startPoint, ink.endPoint) = (CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.9, y: 0.9))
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
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let names = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification]
    if let clip { names.forEach { NotificationCenter.default.removeObserver(self, name: $0, object: clip) } }
    clip = onlyInView && window != nil ? enclosingScrollView?.contentView : nil
    if let clip {
      (clip.postsBoundsChangedNotifications, clip.postsFrameChangedNotifications) = (true, true)
      names.forEach { NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: $0, object: clip) }
    }
    refresh()
  }
  override func viewDidHide() { super.viewDidHide(); refresh() }
  override func viewDidUnhide() { super.viewDidUnhide(); refresh() }
  override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); rebuild() }
  override func layout() { super.layout(); if bounds.size != built { rebuild() } }

  @objc private func refresh() {
    let moves = running && window.map(Self.isSeen) == true && !isHiddenOrHasHiddenAncestor && !Self.reduceMotion() && !Self.asleep && (clip == nil || !visibleRect.isEmpty)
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
    let still = AgentMotionPictures.draw(kind, side: side, scale: scale, phase: Self.stillPhase), full = CGFloat(still?.width ?? 1)
    let (across, down) = AgentMotionPictures.margins(kind, side: side, scale: scale)
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ink.frame = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    drawing.frame = ink.bounds.insetBy(dx: CGFloat(across) * side / full, dy: CGFloat(down) * side / full)
    drawing.contentsScale = scale
    drawing.contents = still.flatMap { $0.cropping(to: CGRect(x: across, y: down, width: $0.width - 2 * across, height: $0.height - 2 * down)) }
    CATransaction.commit()
    colour()
    refresh()
  }

  /// New colours leave the drawing and its motion alone.
  private func colour() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    ink.backgroundColor = inks.first?.cgColor
    ink.colors = inks.count > 1 ? inks.map(\.cgColor) : nil
    CATransaction.commit()
  }

  private func play() {
    let kind = kind, side = built.width < built.height ? built.width : built.height, scale = window?.backingScaleFactor ?? 2
    guard side > 0 else { return }
    round += 1
    preparing = Task.detached(priority: .userInitiated) { [weak self, round] in
      guard let pictures = AgentMotionPictures(kind, side: side, scale: scale) else { return }
      RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self?.show(pictures, round) } }
      CFRunLoopWakeUp(CFRunLoopGetMain())
    }
  }

  private func show(_ pictures: AgentMotionPictures, _ made: Int) {
    guard made == round, isMoving else { return }
    preparing = nil
    drawing.add(pictures.animation(pictures.drawings), forKey: "activity")
  }
}

/// One loop, drawn on any thread. Its pictures lie one after another in one piece of memory, without the empty edge of
/// their square. Each by itself would take whole pages. All of it goes when the last picture is let go.
struct AgentMotionPictures: @unchecked Sendable {
  let kind: AgentMotionView.Kind
  private(set) var drawings: [CGImage] = []

  /// Nil when it is no longer wanted.
  init?(_ kind: AgentMotionView.Kind, side: CGFloat, scale: CGFloat) {
    self.kind = kind
    let count = Self.count(kind), full = Int((side * scale).rounded()), (across, down) = Self.margins(kind, side: side, scale: scale)
    let w = full - 2 * across, h = full - 2 * down
    guard w > 0, h > 0 else { return nil }
    // One tall picture of nothing but ink, and each drawing is a part of it.
    guard let sheet = CGContext(data: nil, width: w, height: h * count, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
      bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue), let ink = sheet.data else { return nil }
    for i in 0..<count {
      guard !Task.isCancelled else { return nil }
      let drawn = autoreleasepool {
        guard let whole = Self.draw(kind, side: side, scale: scale, phase: CGFloat(i) / CGFloat(count)), let data = whole.dataProvider?.data, let from = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= whole.bytesPerRow * full else { return false }
        for y in 0..<h { memcpy(ink + (i * h + y) * w, from + (y + down) * whole.bytesPerRow + across, w) }
        return true
      }
      guard drawn else { return nil }
    }
    guard let all = sheet.makeImage() else { return nil }
    drawings = (0..<count).compactMap { all.cropping(to: CGRect(x: 0, y: $0 * h, width: w, height: h)) }
    guard drawings.count == count else { return nil }
  }

  /// The pixels at the left and right, and above and below, that no picture of this kind ever uses.
  static func margins(_ kind: AgentMotionView.Kind, side: CGFloat, scale: CGFloat) -> (across: Int, down: Int) {
    guard case .square(let effect) = kind else { return (0, 0) }
    let reach = AgentOrbs.reach(effect, side, scale)
    func free(_ reach: CGFloat) -> Int { max(0, Int(((side / 2 - reach) * scale).rounded(.down))) }
    return (free(reach.width), free(reach.height))
  }

  static func draw(_ kind: AgentMotionView.Kind, side: CGFloat, scale: CGFloat, phase: CGFloat) -> CGImage? {
    switch kind {
    case .icon(let icon): AgentArt.icon(icon, side: side, scale: scale, phase: phase)
    case .square(let effect): AgentArt.square(effect, side: side, scale: scale, phase: phase)
    }
  }

  /// Seconds for one loop.
  static func loop(_ kind: AgentMotionView.Kind) -> Double {
    switch kind {
    case .icon(.orbit): 1.8
    case .icon(.twoMoons): 2.6
    case .icon(.system): 3.2
    case .square(let effect): AgentOrbs.loop(effect)
    }
  }

  /// Dots go on, off and a little further, so one picture melts into the next and few are enough. Signs change at once.
  static func melts(_ kind: AgentMotionView.Kind) -> Bool {
    switch kind {
    case .icon, .square(.ascii), .square(.letters): false
    case .square: true
    }
  }

  static func count(_ kind: AgentMotionView.Kind) -> Int {
    let rate: Double = switch kind {
    case .icon: 24
    case .square: melts(kind) ? 16 : 10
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
    if case .square = kind { play.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: melts ? 30 : 15) }
    return play
  }
}
