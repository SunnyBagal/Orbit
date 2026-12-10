import AppKit
import ClipCore
import QuartzCore

/// Geometry and screen placement for v1.1 drop-to-notch overlays (D001–D004, SPEC:284–300).
enum DropToNotchGeometry {
  static let cardSize = NSSize(width: 280, height: 180)
  static let cardTopGap: CGFloat = 8
  static let screenEdgeMargin: CGFloat = 8
  static let reachWidthPadding: CGFloat = 32
  static let reachBelowNotch: CGFloat = 88
  static let fallbackWidthPadding: CGFloat = 120
  static let fallbackBelowNotch: CGFloat = 60

  /// 280×180 pt drop card centered horizontally under `geometry.notchRect`.
  static func cardFrame(in geometry: NotchGeometry) -> NSRect {
    let rawX = (geometry.notchRect.midX - cardSize.width / 2).rounded()
    let minX = geometry.screenFrame.minX + screenEdgeMargin
    let maxX = max(minX, geometry.screenFrame.maxX - cardSize.width - screenEdgeMargin)
    let x = min(max(rawX, minX), maxX)
    let y = max(
      geometry.screenFrame.minY + screenEdgeMargin,
      geometry.notchRect.minY - cardTopGap - cardSize.height
    )
    return NSRect(x: x, y: y, width: cardSize.width, height: cardSize.height)
  }

  /// Frame for the subtle notch highlight overlay (notched U-rim or 200 pt top-centre bar).
  static func highlightFrame(in geometry: NotchGeometry, hasPhysicalNotch: Bool) -> NSRect {
    if hasPhysicalNotch {
      let horizontalPad: CGFloat = 8
      let bottomPad: CGFloat = 10
      return NSRect(
        x: geometry.notchRect.minX - horizontalPad,
        y: geometry.notchRect.minY - bottomPad,
        width: geometry.notchRect.width + horizontalPad * 2,
        height: geometry.notchRect.height + bottomPad
      )
    }
    let horizontalPad: CGFloat = 10
    let barRegionHeight: CGFloat = 16
    return NSRect(
      x: geometry.notchRect.minX - horizontalPad,
      y: geometry.notchRect.minY - barRegionHeight,
      width: geometry.notchRect.width + horizontalPad * 2,
      height: barRegionHeight
    )
  }

  /// Region at and just beneath the notch that opens the drop card during an active drag.
  static func reachZone(in geometry: NotchGeometry) -> NSRect {
    let width = max(geometry.notchRect.width, cardSize.width + reachWidthPadding)
    let minY = geometry.notchRect.minY - reachBelowNotch
    return NSRect(
      x: (geometry.notchRect.midX - width / 2).rounded(),
      y: minY,
      width: width,
      height: geometry.screenFrame.maxY - minY
    )
  }

  /// Expanded keep-alive region while the drop card is already visible.
  static func activeCardZone(in geometry: NotchGeometry) -> NSRect {
    reachZone(in: geometry).union(cardFrame(in: geometry).insetBy(dx: -24, dy: -24))
  }

  /// Near-notch proximity band for the fallback trigger when a drag does not bump `changeCount`.
  static func nearFallbackZone(in geometry: NotchGeometry) -> NSRect {
    let width = max(geometry.notchRect.width + fallbackWidthPadding, 320)
    let minY = geometry.notchRect.minY - fallbackBelowNotch
    return NSRect(
      x: (geometry.notchRect.midX - width / 2).rounded(),
      y: minY,
      width: width,
      height: geometry.screenFrame.maxY - minY
    )
  }
}

/// Subtle luminous notch highlight shown during a drag without opening any history panel (D001).
/// Click-through, non-activating, pure `CALayer` (zero full-size bitmaps), torn down on drag end.
@MainActor
final class NotchHighlightPanel: NSPanel {
  static let accessibilityIdentifierText = "Orbit Notch Drop Highlight"

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  let hasPhysicalNotch: Bool

  init(geometry: NotchGeometry, hasPhysicalNotch: Bool) {
    self.hasPhysicalNotch = hasPhysicalNotch
    let frame = DropToNotchGeometry.highlightFrame(in: geometry, hasPhysicalNotch: hasPhysicalNotch)
    super.init(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true
    )
    isOpaque = false
    hasShadow = false
    backgroundColor = .clear
    ignoresMouseEvents = true
    level = .statusBar
    collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle,
    ]
    hidesOnDeactivate = false
    isMovable = false
    setAccessibilityLabel(Self.accessibilityIdentifierText)
    contentView = NotchHighlightView(
      frame: NSRect(origin: .zero, size: frame.size),
      notchSize: geometry.notchRect.size,
      hasPhysicalNotch: hasPhysicalNotch
    )
  }

  func updateGeometry(_ geometry: NotchGeometry) {
    let frame = DropToNotchGeometry.highlightFrame(in: geometry, hasPhysicalNotch: hasPhysicalNotch)
    setFrame(frame, display: true)
    (contentView as? NotchHighlightView)?.updateNotchSize(geometry.notchRect.size)
  }

  func tearDown() {
    orderOut(nil)
    contentView = nil
  }
}

private final class NotchHighlightView: NSView {
  private var notchSize: NSSize
  private let hasPhysicalNotch: Bool
  private let rimLayer = CAShapeLayer()
  private let barGlowLayer = CALayer()
  private let barGradientLayer = CAGradientLayer()

  init(frame: NSRect, notchSize: NSSize, hasPhysicalNotch: Bool) {
    self.notchSize = notchSize
    self.hasPhysicalNotch = hasPhysicalNotch
    super.init(frame: frame)
    wantsLayer = true
    layer?.masksToBounds = false
    if hasPhysicalNotch {
      configureNotchedRim()
    } else {
      configureTopCenterBar()
    }
    updateLayerPaths()
  }

  required init?(coder: NSCoder) { nil }

  func updateNotchSize(_ size: NSSize) {
    notchSize = size
    updateLayerPaths()
  }

  override func layout() {
    super.layout()
    updateLayerPaths()
  }

  private func configureNotchedRim() {
    rimLayer.fillColor = nil
    rimLayer.lineWidth = 2
    rimLayer.lineCap = .round
    rimLayer.lineJoin = .round
    rimLayer.strokeColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.72).cgColor
    rimLayer.shadowColor = NSColor(PanelPalette.textFill).cgColor
    rimLayer.shadowOpacity = 0.7
    rimLayer.shadowRadius = 5
    rimLayer.shadowOffset = CGSize(width: 0, height: -2)
    layer?.addSublayer(rimLayer)
  }

  private func configureTopCenterBar() {
    barGlowLayer.shadowColor = NSColor(PanelPalette.textFill).cgColor
    barGlowLayer.shadowOpacity = 0.65
    barGlowLayer.shadowRadius = 5
    barGlowLayer.shadowOffset = CGSize(width: 0, height: -2)

    barGradientLayer.startPoint = CGPoint(x: 0, y: 0.5)
    barGradientLayer.endPoint = CGPoint(x: 1, y: 0.5)
    barGradientLayer.colors = [
      NSColor(srgbRed: 98 / 255, green: 164 / 255, blue: 245 / 255, alpha: 0.18).cgColor,
      NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85).cgColor,
      NSColor(srgbRed: 98 / 255, green: 164 / 255, blue: 245 / 255, alpha: 0.18).cgColor,
    ]
    barGradientLayer.locations = [0, 0.5, 1]
    barGradientLayer.cornerRadius = 3
    barGradientLayer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]

    barGlowLayer.addSublayer(barGradientLayer)
    layer?.addSublayer(barGlowLayer)
  }

  private func updateLayerPaths() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    if hasPhysicalNotch {
      rimLayer.frame = bounds
      // Open-top U-rim hugging the left, bottom, and right edges of the MacBook notch.
      let rimWidth = min(bounds.width - 6, notchSize.width + 6)
      let rimHeight = min(bounds.height - 4, notchSize.height + 3)
      let minX = (bounds.midX - rimWidth / 2).rounded()
      let maxX = minX + rimWidth
      let maxY = bounds.maxY
      let minY = maxY - rimHeight
      let radius: CGFloat = min(14, rimHeight * 0.45)

      let path = CGMutablePath()
      path.move(to: CGPoint(x: minX, y: maxY))
      path.addLine(to: CGPoint(x: minX, y: minY + radius))
      path.addQuadCurve(to: CGPoint(x: minX + radius, y: minY), control: CGPoint(x: minX, y: minY))
      path.addLine(to: CGPoint(x: maxX - radius, y: minY))
      path.addQuadCurve(to: CGPoint(x: maxX, y: minY + radius), control: CGPoint(x: maxX, y: minY))
      path.addLine(to: CGPoint(x: maxX, y: maxY))
      rimLayer.path = path
    } else {
      let barWidth = min(bounds.width - 8, notchSize.width)
      let barHeight: CGFloat = 5
      let barFrame = CGRect(
        x: (bounds.midX - barWidth / 2).rounded(),
        y: bounds.maxY - barHeight,
        width: barWidth,
        height: barHeight
      )
      barGlowLayer.frame = barFrame
      barGradientLayer.frame = CGRect(origin: .zero, size: barFrame.size)
      barGlowLayer.shadowPath = CGPath(
        roundedRect: CGRect(origin: .zero, size: barFrame.size),
        cornerWidth: 3,
        cornerHeight: 3,
        transform: nil
      )
    }
  }
}

/// Non-activating 280×180 pt drop target card anchored beneath the notch (D002–D004).
/// Pure AppKit + `CALayer` (zero SwiftUI, zero full-size bitmaps).
@MainActor
final class DropCardPanel: NSPanel {
  static let accessibilityIdentifierText = "Orbit Drop Card"

  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }

  let cardView: DropCardView

  init(geometry: NotchGeometry) {
    let frame = DropToNotchGeometry.cardFrame(in: geometry)
    let view = DropCardView(frame: NSRect(origin: .zero, size: frame.size))
    self.cardView = view
    super.init(
      contentRect: frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: true
    )
    isOpaque = false
    hasShadow = true
    backgroundColor = .clear
    level = .statusBar
    collectionBehavior = [
      .canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle,
    ]
    hidesOnDeactivate = false
    isMovable = false
    setAccessibilityLabel(Self.accessibilityIdentifierText)
    contentView = view
  }

  func updateGeometry(_ geometry: NotchGeometry) {
    setFrame(DropToNotchGeometry.cardFrame(in: geometry), display: true)
  }

  func tearDown() {
    cardView.clearCallbacks()
    orderOut(nil)
    contentView = nil
  }
}

/// Drop card surface implementing `NSDraggingDestination` with type-list-only pre-drop feedback.
/// Reads pasteboard payloads ONLY inside `performDragOperation(_:)` via `LivePasteboardSnapshot`.
@MainActor
final class DropCardView: NSView {
  /// Broad dragged-type registration so images, text, files, URLs, and unsupported items
  /// all enter the card and display D002/D004 feedback instead of silently bouncing off.
  static let acceptedDraggedTypes: [NSPasteboard.PasteboardType] = [
    NSPasteboard.PasteboardType(PasteboardTypes.png),
    NSPasteboard.PasteboardType(PasteboardTypes.jpeg),
    NSPasteboard.PasteboardType(PasteboardTypes.heic),
    NSPasteboard.PasteboardType(PasteboardTypes.gif),
    NSPasteboard.PasteboardType(PasteboardTypes.tiff),
    NSPasteboard.PasteboardType("public.image"),
    NSPasteboard.PasteboardType(PasteboardTypes.plainText),
    NSPasteboard.PasteboardType(PasteboardTypes.rtf),
    NSPasteboard.PasteboardType(PasteboardTypes.html),
    NSPasteboard.PasteboardType("public.plain-text"),
    NSPasteboard.PasteboardType("public.text"),
    NSPasteboard.PasteboardType(PasteboardTypes.fileURL),
    NSPasteboard.PasteboardType("public.url"),
    NSPasteboard.PasteboardType("com.apple.webarchive"),
    NSPasteboard.PasteboardType("com.adobe.pdf"),
    NSPasteboard.PasteboardType("public.content"),
    NSPasteboard.PasteboardType("public.data"),
    NSPasteboard.PasteboardType("public.item"),
  ]

  static let outerCornerRadius: CGFloat = 20
  static let innerPadding: CGFloat = 12
  static let innerCornerRadius: CGFloat = 13
  static let borderLineWidth: CGFloat = 2
  static let dotGridSpacing: CGFloat = 12
  static let iconBoxSize: CGFloat = 40
  static let iconCornerRadius: CGFloat = 11
  static let hoverIconScale: CGFloat = 1.12

  var onDragEntered: ((DropKind) -> Void)?
  var onDragUpdated: ((DropKind) -> Void)?
  var onDragExited: (() -> Void)?
  var onPerformDrop: ((any PasteboardSnapshot) -> Bool)?
  var onDragEnded: (() -> Void)?

  private(set) var renderedState: DropCardState = .idle
  private(set) var iconScale: CGFloat = 1.0
  private(set) var borderIsDashed: Bool = true
  private(set) var borderColor: NSColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.26)

  var titleText: String { titleLabel.stringValue }
  var subtitleText: String { subtitleLabel.stringValue }

  private let innerContainer = NSView()
  private let dotLayer = CALayer()
  private let dotRowReplicator = CAReplicatorLayer()
  private let dotGridReplicator = CAReplicatorLayer()
  private let borderLayer = CAShapeLayer()
  private let iconBadge = NSView()
  private let iconImageView = NSImageView()
  private let titleLabel = NSTextField(labelWithString: "")
  private let subtitleLabel = NSTextField(labelWithString: "")

  private var isTerminalState: Bool {
    switch renderedState {
    case .dropped, .rejected: true
    default: false
    }
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    setupHierarchy()
    registerForDraggedTypes(Self.acceptedDraggedTypes)
    apply(state: .reaching(.unsupported), animated: false)
  }

  required init?(coder: NSCoder) { nil }

  func clearCallbacks() {
    onDragEntered = nil
    onDragUpdated = nil
    onDragExited = nil
    onPerformDrop = nil
    onDragEnded = nil
  }

  /// Reads ONLY the advertised pasteboard type identifiers; never reads any payload data.
  static func advertisedTypes(from pasteboard: NSPasteboard) -> [String] {
    if let items = pasteboard.pasteboardItems, !items.isEmpty {
      return items.flatMap { $0.types.map(\.rawValue) }
    }
    return pasteboard.types?.map(\.rawValue) ?? []
  }

  private func setupHierarchy() {
    wantsLayer = true
    layer?.backgroundColor = NSColor.white.cgColor
    layer?.cornerRadius = Self.outerCornerRadius
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true

    innerContainer.wantsLayer = true
    innerContainer.layer?.cornerRadius = Self.innerCornerRadius
    innerContainer.layer?.cornerCurve = .continuous
    innerContainer.layer?.masksToBounds = true
    innerContainer.translatesAutoresizingMaskIntoConstraints = false
    addSubview(innerContainer)

    // Tiny 12×12 pt dot grid rendered purely with CAReplicatorLayer (zero CPU bitmap memory).
    dotLayer.bounds = CGRect(x: 0, y: 0, width: 2, height: 2)
    dotLayer.position = CGPoint(x: Self.dotGridSpacing / 2, y: Self.dotGridSpacing / 2)
    dotLayer.cornerRadius = 1
    dotRowReplicator.instanceTransform = CATransform3DMakeTranslation(Self.dotGridSpacing, 0, 0)
    dotRowReplicator.addSublayer(dotLayer)
    dotGridReplicator.instanceTransform = CATransform3DMakeTranslation(0, Self.dotGridSpacing, 0)
    dotGridReplicator.addSublayer(dotRowReplicator)
    innerContainer.layer?.addSublayer(dotGridReplicator)

    borderLayer.fillColor = nil
    borderLayer.lineWidth = Self.borderLineWidth
    borderLayer.lineCap = .round
    borderLayer.lineJoin = .round
    innerContainer.layer?.addSublayer(borderLayer)

    iconBadge.wantsLayer = true
    iconBadge.layer?.cornerRadius = Self.iconCornerRadius
    iconBadge.layer?.cornerCurve = .continuous
    iconBadge.layer?.borderWidth = 1
    iconBadge.layer?.shadowOpacity = 1
    iconBadge.layer?.shadowRadius = 5
    iconBadge.layer?.shadowOffset = CGSize(width: 0, height: -2)
    iconBadge.translatesAutoresizingMaskIntoConstraints = false

    iconImageView.imageScaling = .scaleProportionallyDown
    iconImageView.translatesAutoresizingMaskIntoConstraints = false
    iconBadge.addSubview(iconImageView)

    titleLabel.font = .systemFont(ofSize: 13.5, weight: .bold)
    titleLabel.alignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.maximumNumberOfLines = 1
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    subtitleLabel.font = .systemFont(ofSize: 11, weight: .medium)
    subtitleLabel.alignment = .center
    subtitleLabel.lineBreakMode = .byWordWrapping
    subtitleLabel.maximumNumberOfLines = 2
    subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    let stack = NSStackView(views: [iconBadge, titleLabel, subtitleLabel])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 7
    stack.translatesAutoresizingMaskIntoConstraints = false
    innerContainer.addSubview(stack)

    NSLayoutConstraint.activate([
      innerContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.innerPadding),
      innerContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.innerPadding),
      innerContainer.topAnchor.constraint(equalTo: topAnchor, constant: Self.innerPadding),
      innerContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.innerPadding),

      iconBadge.widthAnchor.constraint(equalToConstant: Self.iconBoxSize),
      iconBadge.heightAnchor.constraint(equalToConstant: Self.iconBoxSize),
      iconImageView.centerXAnchor.constraint(equalTo: iconBadge.centerXAnchor),
      iconImageView.centerYAnchor.constraint(equalTo: iconBadge.centerYAnchor),
      iconImageView.widthAnchor.constraint(equalToConstant: 20),
      iconImageView.heightAnchor.constraint(equalToConstant: 20),

      stack.centerXAnchor.constraint(equalTo: innerContainer.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: innerContainer.centerYAnchor),
      stack.leadingAnchor.constraint(greaterThanOrEqualTo: innerContainer.leadingAnchor, constant: 14),
      stack.trailingAnchor.constraint(lessThanOrEqualTo: innerContainer.trailingAnchor, constant: -14),
    ])
  }

  override func layout() {
    super.layout()
    updateInnerLayers()
  }

  private func updateInnerLayers() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }

    let innerBounds = innerContainer.bounds
    dotGridReplicator.frame = innerBounds
    dotRowReplicator.frame = innerBounds
    dotRowReplicator.instanceCount = max(1, Int(ceil(innerBounds.width / Self.dotGridSpacing)))
    dotGridReplicator.instanceCount = max(1, Int(ceil(innerBounds.height / Self.dotGridSpacing)))

    borderLayer.frame = innerBounds
    let insetRect = innerBounds.insetBy(dx: Self.borderLineWidth / 2, dy: Self.borderLineWidth / 2)
    let radius = max(0, Self.innerCornerRadius - Self.borderLineWidth / 2)
    borderLayer.path = CGPath(roundedRect: insetRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
  }

  func apply(state: DropCardState, animated: Bool = true) {
    renderedState = state
    let style = CardVisualStyle.forState(state)

    borderIsDashed = style.isDashed
    borderColor = style.borderColor
    iconScale = style.iconScale

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    innerContainer.layer?.backgroundColor = style.innerBackground.cgColor
    dotLayer.backgroundColor = style.dotColor.cgColor
    borderLayer.strokeColor = style.borderColor.cgColor
    borderLayer.lineDashPattern = style.isDashed ? [5, 4] : nil

    iconBadge.layer?.backgroundColor = style.iconBackground.cgColor
    iconBadge.layer?.borderColor = style.iconBorder.cgColor
    iconBadge.layer?.shadowColor = style.iconShadow.cgColor
    CATransaction.commit()

    let symbolConfig = NSImage.SymbolConfiguration(pointSize: 16, weight: style.symbolWeight)
    let symbol = NSImage(systemSymbolName: style.symbolName, accessibilityDescription: nil)?
      .withSymbolConfiguration(symbolConfig)
    iconImageView.image = symbol
    iconImageView.contentTintColor = style.iconTint

    titleLabel.stringValue = style.title
    titleLabel.textColor = style.titleColor
    subtitleLabel.stringValue = style.subtitle
    subtitleLabel.textColor = style.subtitleColor
    subtitleLabel.font = .systemFont(ofSize: 11, weight: style.subtitleWeight)

    applyIconScale(style.iconScale, animated: animated)
    setAccessibilityValue("\(style.title). \(style.subtitle)")
  }

  private func applyIconScale(_ scale: CGFloat, animated: Bool) {
    guard let badgeLayer = iconBadge.layer else { return }
    let w = Self.iconBoxSize
    let h = Self.iconBoxSize
    // Scale around the badge's visual center without mutating anchorPoint / Auto Layout position.
    let targetTransform: CATransform3D
    if abs(scale - 1.0) < 0.001 {
      targetTransform = CATransform3DIdentity
    } else {
      var t = CATransform3DMakeTranslation(w / 2, h / 2, 0)
      t = CATransform3DScale(t, scale, scale, 1)
      t = CATransform3DTranslate(t, -w / 2, -h / 2, 0)
      targetTransform = t
    }

    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    if animated && !reduceMotion {
      let anim = CABasicAnimation(keyPath: "transform")
      anim.fromValue = badgeLayer.presentation()?.transform ?? badgeLayer.transform
      anim.toValue = targetTransform
      anim.duration = 0.14
      anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
      badgeLayer.add(anim, forKey: "orbit.iconScale")
    } else {
      badgeLayer.removeAnimation(forKey: "orbit.iconScale")
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    badgeLayer.transform = targetTransform
    CATransaction.commit()
  }

  // MARK: - NSDraggingDestination

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    guard !isTerminalState else { return [] }
    let kind = DropKind.classify(types: Self.advertisedTypes(from: sender.draggingPasteboard))
    onDragEntered?(kind)
    return .copy
  }

  override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
    guard !isTerminalState else { return [] }
    let kind = DropKind.classify(types: Self.advertisedTypes(from: sender.draggingPasteboard))
    onDragUpdated?(kind)
    return .copy
  }

  override func draggingExited(_ sender: (any NSDraggingInfo)?) {
    guard !isTerminalState else { return }
    onDragExited?()
  }

  override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    !isTerminalState
  }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    guard !isTerminalState else { return false }
    // Snapshot ONLY here (after actual drop), NEVER touching NSPasteboard.general.
    let snapshot = LivePasteboardSnapshot(sender.draggingPasteboard)
    return onPerformDrop?(snapshot) ?? false
  }

  override func draggingEnded(_ sender: any NSDraggingInfo) {
    onDragEnded?()
  }
}

@MainActor
private struct CardVisualStyle {
  let innerBackground: NSColor
  let dotColor: NSColor
  let borderColor: NSColor
  let isDashed: Bool
  let iconBackground: NSColor
  let iconBorder: NSColor
  let iconShadow: NSColor
  let iconTint: NSColor
  let iconScale: CGFloat
  let symbolName: String
  let symbolWeight: NSFont.Weight
  let title: String
  let titleColor: NSColor
  let subtitle: String
  let subtitleColor: NSColor
  let subtitleWeight: NSFont.Weight

  // Exact WCAG AA (>= 4.5:1) palette from docs/design/drop-card/drop-card-states.html.
  private static let redPanel = NSColor(PanelPalette.imagesFill)   // #EE5B53
  private static let bluePanel = NSColor(PanelPalette.textFill)    // #62A4F5
  private static let successGreen = NSColor(srgbRed: 22 / 255, green: 163 / 255, blue: 74 / 255, alpha: 1)    // #16A34A
  private static let successInk = NSColor(srgbRed: 20 / 255, green: 83 / 255, blue: 45 / 255, alpha: 1)       // #14532D
  private static let rejectCrimson = NSColor(srgbRed: 220 / 255, green: 38 / 255, blue: 38 / 255, alpha: 1)   // #DC2626
  private static let rejectInk = NSColor(srgbRed: 153 / 255, green: 27 / 255, blue: 27 / 255, alpha: 1)       // #991B1B
  private static let mutedInk = NSColor(srgbRed: 75 / 255, green: 85 / 255, blue: 99 / 255, alpha: 1)         // #4B5563

  static func forState(_ state: DropCardState) -> CardVisualStyle {
    switch state {
    case .idle, .nearing:
      return idleStyle(title: "Drop to save", subtitle: "Saves to Orbit · clipboard unchanged", symbolName: "tray.and.arrow.up")

    case .reaching(let kind):
      if kind == .unsupported {
        return idleStyle(title: "Drop to save", subtitle: "Saves to Orbit · clipboard unchanged", symbolName: "tray.and.arrow.up")
      }
      return idleStyle(title: kind.cardTitle, subtitle: kind.cardSubtitle, symbolName: symbol(for: kind))

    case .hovering(let kind):
      switch kind {
      case .image:
        return CardVisualStyle(
          innerBackground: NSColor(srgbRed: 1, green: 246 / 255, blue: 245 / 255, alpha: 1),
          dotColor: redPanel.withAlphaComponent(0.22),
          borderColor: redPanel,
          isDashed: false,
          iconBackground: .white,
          iconBorder: redPanel.withAlphaComponent(0.45),
          iconShadow: redPanel.withAlphaComponent(0.22),
          iconTint: NSColor(srgbRed: 185 / 255, green: 28 / 255, blue: 28 / 255, alpha: 1),
          iconScale: DropCardView.hoverIconScale,
          symbolName: symbol(for: .image),
          symbolWeight: .semibold,
          title: kind.cardTitle,
          titleColor: .black,
          subtitle: kind.cardSubtitle,
          subtitleColor: mutedInk,
          subtitleWeight: .medium
        )
      case .text, .file, .url:
        return CardVisualStyle(
          innerBackground: NSColor(srgbRed: 244 / 255, green: 249 / 255, blue: 1, alpha: 1),
          dotColor: bluePanel.withAlphaComponent(0.24),
          borderColor: bluePanel,
          isDashed: false,
          iconBackground: .white,
          iconBorder: bluePanel.withAlphaComponent(0.55),
          iconShadow: bluePanel.withAlphaComponent(0.24),
          iconTint: NSColor(srgbRed: 29 / 255, green: 78 / 255, blue: 216 / 255, alpha: 1),
          iconScale: DropCardView.hoverIconScale,
          symbolName: symbol(for: kind),
          symbolWeight: .semibold,
          title: kind.cardTitle,
          titleColor: .black,
          subtitle: kind.cardSubtitle,
          subtitleColor: mutedInk,
          subtitleWeight: .medium
        )
      case .unsupported:
        return rejectedStyle(
          title: "Unsupported item type",
          subtitle: "Cannot be saved to Orbit",
          symbolName: "nosign"
        )
      }

    case .dropped:
      return CardVisualStyle(
        innerBackground: NSColor(srgbRed: 240 / 255, green: 253 / 255, blue: 244 / 255, alpha: 1),
        dotColor: successGreen.withAlphaComponent(0.18),
        borderColor: successGreen,
        isDashed: false,
        iconBackground: successGreen,
        iconBorder: successGreen,
        iconShadow: successGreen.withAlphaComponent(0.28),
        iconTint: .white,
        iconScale: 1.0,
        symbolName: "checkmark",
        symbolWeight: .bold,
        title: "Saved to Orbit",
        titleColor: .black,
        subtitle: "Clipboard unchanged",
        subtitleColor: successInk,
        subtitleWeight: .medium
      )

    case .rejected(let reason):
      return rejectedStyle(
        title: "Couldn't save drop",
        subtitle: reason.message,
        symbolName: reason == .tooLarge ? "exclamationmark.circle" : "nosign"
      )
    }
  }

  private static func idleStyle(title: String, subtitle: String, symbolName: String) -> CardVisualStyle {
    CardVisualStyle(
      innerBackground: NSColor(srgbRed: 247 / 255, green: 248 / 255, blue: 250 / 255, alpha: 1),
      dotColor: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14),
      borderColor: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.26),
      isDashed: true,
      iconBackground: .white,
      iconBorder: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.12),
      iconShadow: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08),
      iconTint: NSColor(srgbRed: 17 / 255, green: 24 / 255, blue: 39 / 255, alpha: 1),
      iconScale: 1.0,
      symbolName: symbolName,
      symbolWeight: .semibold,
      title: title,
      titleColor: .black,
      subtitle: subtitle,
      subtitleColor: mutedInk,
      subtitleWeight: .medium
    )
  }

  private static func rejectedStyle(title: String, subtitle: String, symbolName: String) -> CardVisualStyle {
    CardVisualStyle(
      innerBackground: NSColor(srgbRed: 254 / 255, green: 242 / 255, blue: 242 / 255, alpha: 1),
      dotColor: rejectCrimson.withAlphaComponent(0.18),
      borderColor: rejectCrimson,
      isDashed: false,
      iconBackground: NSColor(srgbRed: 254 / 255, green: 226 / 255, blue: 226 / 255, alpha: 1),
      iconBorder: rejectCrimson.withAlphaComponent(0.40),
      iconShadow: rejectCrimson.withAlphaComponent(0.14),
      iconTint: rejectInk,
      iconScale: 1.0,
      symbolName: symbolName,
      symbolWeight: .semibold,
      title: title,
      titleColor: rejectInk,
      subtitle: subtitle,
      subtitleColor: rejectInk,
      subtitleWeight: .semibold
    )
  }

  private static func symbol(for kind: DropKind) -> String {
    switch kind {
    case .image: "photo"
    case .text: "text.alignleft"
    case .file: "doc"
    case .url: "link"
    case .unsupported: "nosign"
    }
  }
}
