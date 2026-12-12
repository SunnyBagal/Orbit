import AppKit
import QuartzCore

/// Create with `OrbitButton(title:symbol:kind:palette:)` and set AppKit's target/action.
/// Use `.light` for Paper and `.dark` for Graphite or Slate. Set `palette` again on theme changes.
/// A stateful button looks like a simple one (a 6 pt rectangle) and adds work feedback: its action
/// calls `run { await save() }`. Return false on failure or cancellation. It ignores additional
/// runs during work and feedback. Set `minWidth` for compact bars.
final class OrbitButton: NSButton {
  enum Kind { case noise, hoverBorder, stateful, simple }
  enum Palette { case light, dark, harbor, harborPrimary }

  let kind: Kind
  var palette: Palette { didSet { updateColors() } }
  var minWidth: CGFloat { didSet { invalidateIntrinsicContentSize() } }

  private let body = CALayer()
  private let face = CAGradientLayer()
  private let caption = CATextLayer()
  private lazy var decoration = CALayer()
  private lazy var edgeLight = CAGradientLayer()
  private lazy var status = CALayer()
  private lazy var spinner = CAShapeLayer()
  private lazy var check = CAShapeLayer()
  private let symbolImage: NSImage?
  private lazy var symbolLayer = CALayer()
  private lazy var whiteGlows = CALayer()
  private var glows: [CAGradientLayer] = []
  private var tracking: NSTrackingArea?
  private var hovered = false
  private var pressed = false
  private var onScreen = false
  private var reduceMotion = false

  private enum Feedback { case idle, working, finishing, success }
  private var feedback = Feedback.idle
  private var feedbackTask: Task<Void, Never>?
  private var spinnerShownAt: CFTimeInterval = 0

  private static let feedbackDuration = 0.2
  private static let ambientFrameRate = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
  private var fontForTitle: NSFont { .systemFont(ofSize: 13, weight: .regular) }
  /// Simple and stateful buttons share one look: a 6 pt rectangle, a hairline border, a lift on hover.
  private var looksSimple: Bool { kind == .simple || kind == .stateful }

  /// The simple look's colours: white text and border on the dark themes, neutral-600 text on
  /// Paper (7:1 on its fill). `fills` are rest, then pressed.
  static func simpleColors(_ palette: Palette) -> (text: NSColor, border: NSColor, fills: [NSColor]) {
    switch palette {
    case .light:
      (color(0x525252), color(0xD4D4D4), [color(0xF5F5F5), color(0xE5E5E5)])
    case .dark:
      (.white, .white, [color(0x262626), color(0x303030)])
    case .harbor:
      (LibraryPalette.primaryText, LibraryPalette.borderStrong, [color(0x2B3C50), color(0x354E63)])
    case .harborPrimary:
      (color(0x0E292A), .clear, [LibraryPalette.accent, color(0x69C6B6)])
    }
  }
  private var inset: CGFloat { kind == .noise ? 5 : kind == .hoverBorder ? 1 : 0 }
  private var horizontalPadding: CGFloat { 16 + inset }
  private var symbolSpace: CGFloat { symbolImage == nil ? 0 : 20 }

  init(title: String, symbol: String? = nil, kind: Kind, palette: Palette) {
    self.kind = kind
    self.palette = palette
    self.minWidth = kind == .stateful ? 120 : 0
    self.symbolImage = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    super.init(frame: .zero)
    cell = OrbitButtonCell(textCell: title)
    setButtonType(.momentaryPushIn)
    isBordered = false
    focusRingType = .exterior
    clipsToBounds = false
    wantsLayer = true
    layer?.masksToBounds = false
    layer?.addSublayer(body)
    body.addSublayer(face)
    face.addSublayer(caption)
    if symbolImage != nil { face.addSublayer(symbolLayer) }
    caption.truncationMode = .end
    caption.alignmentMode = .center
    face.startPoint = CGPoint(x: 0.5, y: 0)
    face.endPoint = CGPoint(x: 0.5, y: 1)

    switch kind {
    case .noise:
      installGlows([Self.color(0xFF6496), Self.color(0x6496FF), Self.color(0xFFC864)])
      decoration.addSublayer(decorationGrainLayer)
      edgeLight.startPoint = CGPoint(x: 0.5, y: 0)
      edgeLight.endPoint = CGPoint(x: 0.5, y: 1)
      face.insertSublayer(edgeLight, at: 0)
    case .hoverBorder:
      installGlows(Array(repeating: .white, count: 4))
      Self.configureGlow(edgeLight, color: Self.color(0x3275F8))
      decoration.addSublayer(edgeLight)
    case .stateful, .simple:
      if kind == .stateful {
        face.addSublayer(status)
        status.addSublayer(spinner)
        status.addSublayer(check)
        for shape in [spinner, check] {
          shape.fillColor = nil
          shape.lineWidth = 1.5
          shape.lineCap = .round
          shape.lineJoin = .round
        }
      }
      body.shadowColor = NSColor.black.cgColor
      body.shadowRadius = 5
      body.shadowOffset = CGSize(width: 0, height: -4)
    }
    reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    updateColors()
    updateInteraction(animated: false)
    updateFeedbackLayout()
    setFrameSize(intrinsicContentSize)
  }

  required init?(coder: NSCoder) { nil }

  override var title: String {
    didSet {
      updateCaption()
      invalidateIntrinsicContentSize()
      needsLayout = true
    }
  }

  override var isEnabled: Bool {
    didSet { updateInteraction(animated: false); updateAmbient() }
  }

  override var intrinsicContentSize: NSSize {
    let feedbackSpace: CGFloat = kind == .stateful ? 20 : 0
    return NSSize(
      width: ceil(max(minWidth, titleWidth + symbolSpace + feedbackSpace + 2 * horizontalPadding)),
      height: 32 + (kind == .noise ? 10 : 0)
    )
  }

  override var isFlipped: Bool { true }
  override var wantsUpdateLayer: Bool { true }
  override func updateLayer() {}
  override func draw(_ dirtyRect: NSRect) {} // The cell handles input. The layers draw the button.
  override var acceptsFirstResponder: Bool { isEnabled }
  override func isAccessibilityElement() -> Bool { true }
  override func accessibilityRole() -> NSAccessibility.Role? { .button }
  override func accessibilityLabel() -> String? { super.accessibilityLabel() ?? title }
  override func accessibilityPerformPress() -> Bool {
    guard isEnabled else { return false }
    performClick(nil)
    return true
  }

  override var focusRingMaskBounds: NSRect { bounds }
  override func drawFocusRingMask() {
    let radius = cornerRadius(for: bounds)
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
  }

  override func layout() {
    super.layout()
    // The caption layer draws the title. NSButton also lays out its own title label as a
    // subview; it shows through, offset, beside a symbol or after a title change. Keep it hidden.
    for case let label as NSTextField in subviews where !label.isHidden { label.isHidden = true }
    withoutLayerActions {
      let size = bounds.size
      body.bounds = CGRect(origin: .zero, size: size)
      body.position = CGPoint(x: bounds.midX, y: bounds.midY)
      let margins = min(inset, min(size.width, size.height) / 2)
      let rect = body.bounds.insetBy(dx: margins, dy: margins)
      face.bounds = CGRect(origin: .zero, size: rect.size)
      face.position = CGPoint(x: rect.midX, y: rect.midY)
      face.cornerRadius = cornerRadius(for: rect)
      layoutCaption()
      layoutDecoration()
    }
    updateVisibility()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateCaption()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                              owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
    if onScreen, let window { setHovered(visibleButtonRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))) }
  }

  override func mouseEntered(with event: NSEvent) { setHovered(true) }
  override func mouseExited(with event: NSEvent) { setHovered(false) }

  override func highlight(_ flag: Bool) {
    super.highlight(flag)
    setPressed(flag)
  }

  fileprivate func setPressed(_ flag: Bool) {
    guard pressed != flag else { return }
    pressed = flag
    updateInteraction()
  }

  private func setHovered(_ flag: Bool) {
    guard hovered != flag else { return }
    hovered = flag
    updateInteraction()
  }

  // MARK: - Appearance

  private static func color(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: 1)
  }

  private var ink: NSColor {
    switch kind {
    case .noise, .hoverBorder: palette == .light ? .black : .white
    case .stateful, .simple: Self.simpleColors(palette).text
    }
  }

  private var titleWidth: CGFloat {
    (title as NSString).size(withAttributes: [.font: fontForTitle]).width
  }

  private func updateCaption() {
    let scale = window?.backingScaleFactor ?? 2
    caption.contentsScale = scale
    caption.string = NSAttributedString(string: title, attributes: [.font: fontForTitle, .foregroundColor: ink])
    if let symbolImage {
      let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        .applying(.init(paletteColors: [ink]))
      let tinted = symbolImage.withSymbolConfiguration(config)
      symbolLayer.contents = tinted?.cgImage(forProposedRect: nil, context: nil, hints: nil)
      symbolLayer.contentsScale = scale
      symbolLayer.contentsGravity = .resizeAspect
    }
  }

  private func updateColors() {
    let light = palette == .light
    withoutLayerActions {
      switch kind {
      case .noise:
        face.colors = (light ? [Self.color(0xF5F5F5), .white] : [.black, Self.color(0x171717)]).map(\.cgColor)
        decoration.backgroundColor = Self.color(light ? 0xE5E5E5 : 0x262626).cgColor
        edgeLight.colors = [(light ? NSColor.white : Self.color(0x343434)).cgColor,
                            NSColor.clear.cgColor]
      case .hoverBorder:
        face.backgroundColor = (light ? NSColor.white : .black).cgColor
        decoration.backgroundColor = Self.color(light ? 0xB8B8B8 : 0x454545).cgColor
      case .stateful, .simple:
        face.borderWidth = 1
        face.borderColor = Self.simpleColors(palette).border.cgColor
        // The spinner and check follow the text colour.
        if kind == .stateful { for shape in [spinner, check] { shape.strokeColor = ink.cgColor } }
      }
      updateCaption()
    }
    updateInteraction(animated: false)
  }

  private func layoutCaption() {
    let rect = face.bounds
    let font = fontForTitle
    let line = ceil(font.ascender - font.descender + font.leading)
    let feedbackSpace: CGFloat = feedback == .idle ? 0 : 20
    let lead = symbolSpace + feedbackSpace
    let width = min(ceil(titleWidth + 1), max(0, rect.width - lead - 24))
    let start = (rect.width - width - lead) / 2
    caption.frame = CGRect(x: start + lead, y: floor((rect.height - line) / 2), width: width, height: line)
    if kind == .stateful {
      status.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
      status.position = CGPoint(x: start + 7, y: rect.midY)
    }
    if symbolImage != nil {
      symbolLayer.frame = CGRect(x: start + feedbackSpace, y: (rect.height - 14) / 2, width: 14, height: 14)
    }
  }

  private func cornerRadius(for rect: CGRect) -> CGFloat {
    min(looksSimple ? 6 : rect.height / 2, rect.width / 2)
  }

  private func installGlows(_ colors: [NSColor]) {
    body.insertSublayer(decoration, below: face)
    decoration.masksToBounds = true
    let host = kind == .hoverBorder ? whiteGlows : decoration
    if kind == .hoverBorder { decoration.addSublayer(host) }
    glows = colors.map { color in
      let glow = CAGradientLayer()
      Self.configureGlow(glow, color: color)
      host.addSublayer(glow)
      return glow
    }
  }

  private static func configureGlow(_ glow: CAGradientLayer, color: NSColor) {
    glow.type = .radial
    glow.startPoint = CGPoint(x: 0.5, y: 0.5)
    glow.endPoint = CGPoint(x: 1, y: 1)
    glow.colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
  }

  private lazy var decorationGrainLayer: CALayer = {
    let grain = CALayer()
    grain.backgroundColor = Self.grain
    grain.opacity = 0.2
    return grain
  }()

  private static let grain: CGColor? = {
    var seed: UInt32 = 42
    let side = 32
    var bytes = [UInt8]()
    for _ in 0..<(side * side) {
      seed = 1_664_525 &* seed &+ 1_013_904_223
      bytes.append(UInt8(truncatingIfNeeded: seed >> 24))
    }
    guard let provider = CGDataProvider(data: Data(bytes) as CFData),
          let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8,
                              bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [],
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    else { return nil }
    return NSColor(patternImage: NSImage(cgImage: image, size: NSSize(width: side, height: side))).cgColor
  }()

  private func layoutDecoration() {
    let rect = body.bounds
    let radius = cornerRadius(for: rect)
    if kind == .noise || kind == .hoverBorder {
      decoration.frame = rect
      decoration.cornerRadius = radius
    }
    switch kind {
    case .noise:
      decorationGrainLayer.frame = rect
      let centers = [CGPoint(x: 0.2, y: 0.35), CGPoint(x: 0.5, y: 0.55), CGPoint(x: 0.83, y: 0.35)]
      for (glow, center) in zip(glows, centers) {
        glow.bounds = CGRect(x: 0, y: 0, width: rect.width * 0.9, height: rect.height * 2.4)
        glow.position = CGPoint(x: rect.width * center.x, y: rect.height * center.y)
      }
      edgeLight.frame = CGRect(x: 0, y: 0, width: face.bounds.width, height: face.bounds.height)
      edgeLight.cornerRadius = face.cornerRadius
      edgeLight.locations = [0, 0.10]
    case .hoverBorder:
      whiteGlows.frame = rect
      let centers = [CGPoint(x: rect.midX, y: rect.minY), CGPoint(x: rect.minX, y: rect.midY),
                     CGPoint(x: rect.midX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.midY)]
      for (glow, center) in zip(glows, centers) {
        glow.bounds = CGRect(x: 0, y: 0, width: rect.width * 0.75, height: rect.height * 1.8)
        glow.position = center
      }
      edgeLight.frame = rect.insetBy(dx: -rect.width * 0.25, dy: -rect.height * 1.9)
    case .stateful, .simple:
      body.shadowPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
  }

  private func updateInteraction(animated: Bool = true) {
    let hover = hovered && isEnabled
    let down = pressed && isEnabled
    CATransaction.begin()
    CATransaction.setDisableActions(!animated || !onScreen || reduceMotion)
    // Only the visual properties listed here receive actions. Geometry and visibility changes are immediate.
    CATransaction.setAnimationDuration(kind == .hoverBorder ? 0.5 : kind == .noise ? 0.1 : 0.2)
    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
    body.opacity = isEnabled ? 1 : 0.48
    switch kind {
    case .noise:
      face.setAffineTransform(down && !reduceMotion ? CGAffineTransform(scaleX: 0.98, y: 0.98) : .identity)
      face.opacity = down ? 0.88 : 1
    case .hoverBorder:
      whiteGlows.opacity = hover ? 0 : 1
      edgeLight.opacity = hover ? 1 : 0
      face.opacity = down ? 0.89 : 1
    case .stateful, .simple:
      let lift = hover && !down && !reduceMotion && palette != .harbor && palette != .harborPrimary
      body.setAffineTransform(lift ? CGAffineTransform(translationX: 0, y: -4) : .identity)
      body.shadowOpacity = hover && !down ? (palette == .light ? 0.18 : 0.42) : 0
      let fills = Self.simpleColors(palette).fills
      let highlight = down || (hover && (palette == .harbor || palette == .harborPrimary))
      face.backgroundColor = (highlight ? fills[1] : fills[0]).cgColor
    }
    CATransaction.commit()
    if kind == .hoverBorder { updateAmbient() }
  }

  // MARK: - Animation lifetime

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    observeGeometry()
  }
  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    observeGeometry()
  }
  override func viewDidHide() {
    super.viewDidHide()
    updateVisibility()
  }
  override func viewDidUnhide() {
    super.viewDidUnhide()
    updateVisibility()
  }

  private func observeGeometry() {
    let center = NotificationCenter.default
    let workspace = NSWorkspace.shared.notificationCenter
    let windowEvents = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMoveNotification,
                        NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification]
    let viewEvents = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification]
    let motionEvent = NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
    for name in windowEvents + viewEvents { center.removeObserver(self, name: name, object: nil) }
    workspace.removeObserver(self, name: motionEvent, object: nil)
    if let window {
      for name in windowEvents {
        center.addObserver(self, selector: #selector(geometryChanged), name: name, object: window)
      }
      var view: NSView? = self
      while let current = view {
        current.postsBoundsChangedNotifications = true
        current.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(geometryChanged), name: NSView.boundsDidChangeNotification,
                           object: current)
        center.addObserver(self, selector: #selector(geometryChanged), name: NSView.frameDidChangeNotification,
                           object: current)
        view = current.superview
      }
      workspace.addObserver(self, selector: #selector(motionPreferenceChanged), name: motionEvent, object: nil)
    }
    motionPreferenceChanged()
    updateVisibility()
  }

  @objc private func geometryChanged() { updateVisibility() }

  @objc private func motionPreferenceChanged() {
    let preference = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    guard reduceMotion != preference else { return }
    reduceMotion = preference
    if reduceMotion { stopVisualAnimations() }
    updateInteraction(animated: false)
    updateAmbient()
    updateSpinner()
  }

  private var visibleButtonRect: CGRect { visibleRect.intersection(bounds) }

  private func updateVisibility() {
    let visible: Bool
    if let window, window.isVisible, window.occlusionState.contains(.visible),
       !window.isMiniaturized, window.alphaValue > 0, !isHiddenOrHasHiddenAncestor, !visibleButtonRect.isEmpty {
      let screenRect = window.convertToScreen(convert(visibleButtonRect, to: nil))
      visible = NSScreen.screens.contains { $0.frame.intersects(screenRect) }
    } else {
      visible = false
    }
    guard onScreen != visible else {
      // AppKit can replace or reattach the backing layer during layout.
      if visible { updateAmbient(); updateSpinner() }
      return
    }
    onScreen = visible
    if visible, let window {
      hovered = visibleButtonRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
      if feedback == .working { spinnerShownAt = CACurrentMediaTime() }
    } else {
      hovered = false
      pressed = false
      stopVisualAnimations()
      feedbackTask?.cancel()
      feedbackTask = nil
      if feedback == .success || feedback == .finishing { feedback = .idle }
      updateFeedbackLayout()
    }
    updateInteraction(animated: false)
    updateAmbient()
    updateSpinner()
  }

  private func stopVisualAnimations() {
    let effects: [CALayer]
    switch kind {
    case .noise: effects = glows
    case .hoverBorder: effects = glows + [whiteGlows, edgeLight]
    case .stateful: effects = [status, spinner]
    case .simple: effects = []
    }
    for layer in [body, face] + effects { layer.removeAllAnimations() }
  }

  private func updateAmbient() {
    let active = onScreen && !reduceMotion && isEnabled
    switch kind {
    case .noise:
      for (index, glow) in glows.enumerated() {
        if active, glow.animation(forKey: "drift") == nil {
          let direction: CGFloat = index == 1 ? -1 : 1
          let offsets = [CGPoint.zero, CGPoint(x: 16 * direction, y: -4), CGPoint(x: -12 * direction, y: 5), .zero]
          let drift = CAKeyframeAnimation(keyPath: "position")
          drift.values = offsets.map { NSValue(point: $0) }
          drift.isAdditive = true
          drift.duration = 9 + Double(index) * 2
          drift.calculationMode = .cubic
          drift.repeatCount = .infinity
          drift.isRemovedOnCompletion = false
          drift.preferredFrameRateRange = Self.ambientFrameRate
          glow.add(drift, forKey: "drift")
        } else if !active {
          glow.removeAnimation(forKey: "drift")
        }
      }
    case .hoverBorder:
      let stepping = active && !hovered
      for (index, glow) in glows.enumerated() {
        if stepping, glow.animation(forKey: "step") == nil {
          // Fade between TOP, LEFT, BOTTOM and RIGHT, arriving at one position each second.
          let step = CAKeyframeAnimation(keyPath: "opacity")
          step.keyTimes = [0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1]
          step.values = [0, 0, 1, 1, 2, 2, 3, 3, 0].map { $0 == index ? 1 : 0 }
          step.duration = 4
          step.repeatCount = .infinity
          step.isRemovedOnCompletion = false
          step.preferredFrameRateRange = Self.ambientFrameRate
          glow.add(step, forKey: "step")
        } else if !stepping {
          let current = glow.presentation()?.opacity
          let wasStepping = glow.animation(forKey: "step") != nil
          glow.removeAnimation(forKey: "step")
          withoutLayerActions {
            if hovered && active {
              if wasStepping, let current { glow.opacity = current }
            } else {
              glow.opacity = index == 0 ? 1 : 0
            }
          }
        }
      }
    case .stateful, .simple:
      break
    }
  }

  // MARK: - Work feedback

  func run(_ work: @escaping @MainActor () async -> Bool) {
    guard kind == .stateful, isEnabled, feedback == .idle else { return }
    spinnerShownAt = CACurrentMediaTime()
    feedback = .working
    updateFeedbackLayout()
    animateStatus(growing: true)
    updateSpinner()
    Task { [weak self] in
      let success = await work()
      self?.finish(success: success)
    }
  }

  override func accessibilityValue() -> Any? {
    switch feedback {
    case .working, .finishing: "In progress"
    case .success: "Completed"
    case .idle: super.accessibilityValue()
    }
  }

  private func finish(success: Bool) {
    guard onScreen else {
      feedback = .idle
      updateFeedbackLayout()
      updateSpinner()
      return
    }
    feedback = .finishing
    feedbackTask = Task { [weak self] in
      do {
        let remaining = max(0, Self.feedbackDuration - (CACurrentMediaTime() - (self?.spinnerShownAt ?? 0)))
        if self?.reduceMotion == false { try await Task.sleep(for: .seconds(remaining)) }
        try Task.checkCancellation()
        guard self != nil else { return }
        self?.animateStatus(growing: false)
        if self?.reduceMotion == false { try await Task.sleep(for: .seconds(Self.feedbackDuration)) }
        self?.feedback = success ? .success : .idle
        self?.updateFeedbackLayout()
        self?.updateSpinner()
        if success {
          self?.animateStatus(growing: true)
          let growTime = self?.reduceMotion == false ? Self.feedbackDuration : 0
          try await Task.sleep(for: .seconds(2 + growTime))
          self?.animateStatus(growing: false)
          if self?.reduceMotion == false { try await Task.sleep(for: .seconds(Self.feedbackDuration)) }
          self?.feedback = .idle
          self?.updateFeedbackLayout()
        }
        self?.feedbackTask = nil
      } catch {
        // Visibility changes cancel this presentation task and settle the indicator immediately.
      }
    }
  }

  private func updateFeedbackLayout() {
    guard kind == .stateful else { return }
    withoutLayerActions {
      status.isHidden = feedback == .idle
      spinner.isHidden = feedback == .success
      check.isHidden = feedback != .success
      spinner.frame = CGRect(x: 0, y: 0, width: 14, height: 14)
      check.frame = spinner.frame
      let arc = CGMutablePath()
      arc.addArc(center: CGPoint(x: 7, y: 7), radius: 5.6, startAngle: .pi / 2, endAngle: 0, clockwise: false)
      spinner.path = arc
      let mark = CGMutablePath()
      mark.addEllipse(in: CGRect(x: 1.4, y: 1.4, width: 11.2, height: 11.2))
      mark.move(to: CGPoint(x: 4.6, y: 7))
      mark.addLine(to: CGPoint(x: 6.4, y: 8.8))
      mark.addLine(to: CGPoint(x: 9.6, y: 5.4))
      check.path = mark
      layoutCaption()
    }
  }

  private func animateStatus(growing: Bool) {
    let size: CGFloat = growing ? 1 : 0.001
    withoutLayerActions { status.setAffineTransform(CGAffineTransform(scaleX: size, y: size)) }
    guard onScreen, !reduceMotion else { return }
    let scale = CABasicAnimation(keyPath: "transform.scale")
    scale.fromValue = growing ? 0.001 : 1
    scale.toValue = size
    scale.duration = Self.feedbackDuration
    scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    status.add(scale, forKey: "scale")
  }

  private func updateSpinner() {
    guard kind == .stateful else { return }
    let spinning = onScreen && !reduceMotion && (feedback == .working || feedback == .finishing)
    if spinning, spinner.animation(forKey: "spin") == nil {
      let spin = CABasicAnimation(keyPath: "transform.rotation.z")
      spin.fromValue = 0
      spin.toValue = 2 * Double.pi
      spin.duration = 0.3
      spin.repeatCount = .infinity
      spin.isRemovedOnCompletion = false
      spinner.add(spin, forKey: "spin")
    } else if !spinning {
      spinner.removeAnimation(forKey: "spin")
    }
  }

  private func withoutLayerActions(_ changes: () -> Void) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    changes()
    CATransaction.commit()
  }
}

/// The cell tracks native mouse-down/drag-out/drag-back-in and keyboard highlights.
private final class OrbitButtonCell: NSButtonCell {
  override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
    super.highlight(flag, withFrame: cellFrame, in: controlView)
    (controlView as? OrbitButton)?.setPressed(flag)
  }
}
