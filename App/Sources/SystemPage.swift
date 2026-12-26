import AppKit
import ClipCore

extension OrbitWorkspace {
  static let showSystemPageKey = "OrbitShowSystemPage"
  static let systemPageSettingDidChange = Notification.Name("OrbitShowSystemPageDidChange")

  /// Off by default: no rail button, no page objects and no wakes while off.
  var showsSystemPage: Bool {
    get { defaults?.object(forKey: Self.showSystemPageKey) as? Bool ?? false }
    set {
      guard newValue != showsSystemPage else { return }
      defaults?.set(newValue, forKey: Self.showSystemPageKey)
      NotificationCenter.default.post(name: Self.systemPageSettingDidChange, object: self)
      onChange?(false)
      onLibraryChange?(false)
    }
  }
}

/// Four quiet live readings of the Mac (Memory, Processor, Graphics, Disk) in the open notch.
/// Starts sampling only while visible on screen and stops at once on close, screen lock or display sleep.
@MainActor
final class NotchSystemPage: NSView, NotchPage {
  struct PauseReason: OptionSet {
    let rawValue: UInt8
    static let screenLocked = PauseReason(rawValue: 1 << 0)
    static let displayAsleep = PauseReason(rawValue: 1 << 1)
    static let systemAsleep = PauseReason(rawValue: 1 << 2)
    static let sessionInactive = PauseReason(rawValue: 1 << 3)
  }

  /// Exposed for probes: injects a synthetic sampler factory instead of live macOS counters.
  var samplerFactory: () -> SystemSampler = { SystemSampler() }
  /// Called when the number of visible rows changes so the notch can refit its height.
  var onResize: (() -> Void)?
  /// Called if the System page switch is turned off while the page is open.
  var onDisabled: (() -> Void)?
  /// Explicit palette for offscreen/theme rendering; nil follows the active theme on the notch's black ground.
  var themePalette: StudyPalette? { didSet { rebuild() } }
  /// Explicit ground fill; nil uses pure black in the notch or `themePalette.page` when a palette is set.
  var groundFill: NSColor? { didSet { rebuild() } }
  /// Optional override for accent colour (probes / theme pictures).
  var accentOverride: NSColor? { didSet { rebuild() } }
  /// Optional override for Dynamic Type scale (probes / pictures).
  var textScaleOverride: CGFloat? { didSet { rebuild() } }

  private var sampler: SystemSampler?
  private(set) var snapshot: SystemSnapshot?
  private var observing = false
  private var pauseReasons: PauseReason = []
  private var previewMode = false
  private var lastVisibleCount = 0

  private let heading = NSTextField(labelWithString: "System")
  private var rows: [SystemMetricRow] = []
  private var emptyLabel: NSTextField?

  /// Formats byte counts to at most one decimal (e.g. "11.4 GB", "16 GB"), dropping ".0".
  static func formatBytes(_ bytes: UInt64, binary: Bool) -> String {
    let base: Double = binary ? 1024 : 1000
    let mb = base * base
    let gb = mb * base
    let tb = gb * base
    let value = Double(bytes)
    func oneDecimal(_ scaled: Double, _ unit: String) -> String {
      let rounded = (scaled * 10).rounded() / 10
      if rounded.truncatingRemainder(dividingBy: 1) == 0 {
        return "\(Int(rounded)) \(unit)"
      }
      return String(format: "%.1f %@", rounded, unit)
    }
    if value >= tb { return oneDecimal(value / tb, "TB") }
    if value >= gb { return oneDecimal(value / gb, "GB") }
    return "\(Int((value / mb).rounded())) MB"
  }

  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    heading.usesSingleLineMode = true
    heading.lineBreakMode = .byTruncatingTail
    heading.setAccessibilityRole(.staticText)
    addSubview(heading)
  }
  required init?(coder: NSCoder) { nil }

  // MARK: - Appearance & Dynamic Type

  private var textScale: CGFloat {
    if let override = textScaleOverride { return max(1, min(1.6, override)) }
    let body = NSFont.preferredFont(forTextStyle: .body).pointSize
    return max(1, min(1.6, body / 13.0))
  }

  private var palette: StudyPalette {
    if let explicit = themePalette {
      return NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? explicit.strengthened() : explicit
    }
    var base = StudyPalette.night
    let theme = LibraryTheme.current
    base.accent = theme.design == .macOS ? .controlAccentColor : theme.colors.accent
    return NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? base.strengthened() : base
  }

  private var ground: NSColor {
    if let groundFill { return groundFill }
    if let explicit = themePalette { return explicit.page }
    return .black
  }

  private var primaryInk: NSColor {
    themePalette == nil ? .white : palette.ink
  }

  private var quietInk: NSColor {
    if themePalette == nil {
      return palette.isStrong ? NSColor.study(0xD2D2D8) : NotchInk.quiet
    }
    return palette.dim
  }

  private var barTrackColor: NSColor {
    let alpha: CGFloat = palette.isStrong ? 0.22 : (palette.isLight ? 0.09 : 0.12)
    return (palette.isLight ? palette.ink : NSColor.white).withAlphaComponent(alpha)
  }

  private func contrastSafe(_ color: NSColor, on background: NSColor, toward fallback: NSColor, minimum: CGFloat = 3.2) -> NSColor {
    if Self.contrastRatio(color, background) >= minimum { return color }
    for step in stride(from: CGFloat(0.2), through: 1.0, by: 0.2) {
      let candidate = color.mixed(step, with: fallback)
      if Self.contrastRatio(candidate, background) >= minimum { return candidate }
    }
    return fallback
  }

  private static func contrastRatio(_ a: NSColor, _ b: NSColor) -> CGFloat {
    func luminance(_ c: NSColor) -> CGFloat {
      let s = c.usingColorSpace(.sRGB) ?? c
      func channel(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
      return 0.2126 * channel(s.redComponent) + 0.7152 * channel(s.greenComponent) + 0.0722 * channel(s.blueComponent)
    }
    let l1 = luminance(a), l2 = luminance(b)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }

  private var accentBarColor: NSColor {
    let raw = accentOverride ?? palette.accent
    return contrastSafe(raw, on: ground, toward: primaryInk, minimum: 3.2)
  }

  private var greenInk: NSColor { contrastSafe(palette.green, on: ground, toward: primaryInk, minimum: 4.5) }
  private var amberInk: NSColor { contrastSafe(palette.amber, on: ground, toward: primaryInk, minimum: 4.5) }
  private var redInk: NSColor { contrastSafe(palette.red, on: ground, toward: primaryInk, minimum: 4.5) }

  // MARK: - NotchPage & Layout

  private var visibleEntries: [MetricEntry] {
    guard let snapshot else { return [] }
    var list: [MetricEntry] = []
    if let mem = snapshot.memory {
      let used = Self.formatBytes(mem.usedBytes, binary: true)
      let total = Self.formatBytes(mem.totalBytes, binary: true)
      let pressureWord: String? = switch mem.pressure {
      case .normal: "Normal"
      case .warning: "Getting short"
      case .critical: "Short"
      case .unknown: nil
      }
      let pressureSpoken: String? = switch mem.pressure {
      case .normal: "memory is normal"
      case .warning: "memory is getting short"
      case .critical: "memory is short"
      case .unknown: nil
      }
      let pressureColor: NSColor? = switch mem.pressure {
      case .normal: greenInk
      case .warning: amberInk
      case .critical: redInk
      case .unknown: nil
      }
      let barColor: NSColor = switch mem.pressure {
      case .warning: amberInk
      case .critical: redInk
      case .normal, .unknown: accentBarColor
      }
      let spoken = [ "\(used) used of \(total)", pressureSpoken ].compactMap { $0 }.joined(separator: ", ")
      list.append(MetricEntry(
        title: "Memory",
        valueText: "\(used) of \(total)",
        compactValueText: nil,
        suffixText: pressureWord,
        suffixColor: pressureColor,
        fraction: mem.usedFraction,
        barColor: barColor,
        spokenValue: spoken
      ))
    }
    if let cpu = snapshot.cpu {
      switch cpu {
      case .pending:
        list.append(MetricEntry(
          title: "Processor",
          valueText: "–",
          compactValueText: nil,
          suffixText: nil,
          suffixColor: nil,
          fraction: 0,
          barColor: accentBarColor,
          spokenValue: "Measuring"
        ))
      case .value(let pct):
        let rounded = Int(pct.rounded())
        let barColor = pct >= 85 ? redInk : pct >= 65 ? amberInk : accentBarColor
        list.append(MetricEntry(
          title: "Processor",
          valueText: "\(rounded)%",
          compactValueText: nil,
          suffixText: nil,
          suffixColor: nil,
          fraction: pct / 100.0,
          barColor: barColor,
          spokenValue: "\(rounded) percent"
        ))
      }
    }
    if let gpu = snapshot.graphicsPercent {
      let rounded = Int(gpu.rounded())
      let barColor = gpu >= 85 ? redInk : gpu >= 65 ? amberInk : accentBarColor
      list.append(MetricEntry(
        title: "Graphics",
        valueText: "\(rounded)%",
        compactValueText: nil,
        suffixText: nil,
        suffixColor: nil,
        fraction: gpu / 100.0,
        barColor: barColor,
        spokenValue: "\(rounded) percent"
      ))
    }
    if let disk = snapshot.disk {
      let used = Self.formatBytes(disk.usedBytes, binary: false)
      let avail = Self.formatBytes(disk.availableBytes, binary: false)
      let total = Self.formatBytes(disk.totalBytes, binary: false)
      let barColor = disk.usedFraction >= 0.92 ? redInk : disk.usedFraction >= 0.85 ? amberInk : accentBarColor
      list.append(MetricEntry(
        title: "Disk",
        valueText: "\(used) used, \(avail) available",
        compactValueText: "\(avail) available of \(total)",
        suffixText: nil,
        suffixColor: nil,
        fraction: disk.usedFraction,
        barColor: barColor,
        spokenValue: "\(used) used, \(avail) available of \(total)"
      ))
    }
    return list
  }

  func height(for width: CGFloat) -> CGFloat {
    let s = textScale
    let headerH = ceil(30 * s)
    let count = max(1, snapshot == nil ? 4 : visibleEntries.count)
    let rowH = ceil(40 * s)
    let gap = ceil(14 * s)
    return 14 + headerH + 14 + CGFloat(count) * rowH + CGFloat(max(0, count - 1)) * gap + 24
  }

  func refresh() {
    if !previewMode { startIfNeeded() }
    rebuild()
  }

  func tick() {}

  /// Sets a static snapshot for offscreen theme pictures without starting a live sampler.
  func showPreview(_ snapshot: SystemSnapshot) {
    previewMode = true
    stopSamplingOnly()
    self.snapshot = snapshot
    rebuild()
  }

  // MARK: - Lifecycle (zero work when closed, locked, or asleep)

  private var isShown: Bool { window != nil && !isHiddenOrHasHiddenAncestor }
  var isSampling: Bool { sampler?.isRunning == true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      stopAndClear()
    } else if !previewMode {
      startIfNeeded()
    }
  }

  override func viewDidHide() {
    super.viewDidHide()
    stopAndClear()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    if !previewMode {
      startIfNeeded()
      rebuild()
    }
  }

  override func layout() {
    super.layout()
    layoutContent()
  }

  private func startIfNeeded() {
    guard isShown, !previewMode else { return }
    installObservers()
    guard pauseReasons.isEmpty, sampler == nil else { return }
    let next = samplerFactory()
    sampler = next
    next.start { [weak self] sample in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, self.sampler === next, self.isShown, self.pauseReasons.isEmpty else { return }
          let hadCount = self.lastVisibleCount
          self.snapshot = sample
          self.rebuild()
          if self.lastVisibleCount != hadCount { self.onResize?() }
        }
      }
    }
  }

  private func stopSamplingOnly() {
    sampler?.stop()
    sampler = nil
  }

  private func stopAndClear() {
    stopSamplingOnly()
    removeObservers()
    pauseReasons = []
    if !previewMode {
      snapshot = nil
      lastVisibleCount = 0
    }
  }

  private func installObservers() {
    guard !observing else { return }
    observing = true
    let ws = NSWorkspace.shared.notificationCenter
    ws.addObserver(self, selector: #selector(displaySlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
    ws.addObserver(self, selector: #selector(displayWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
    ws.addObserver(self, selector: #selector(systemSlept), name: NSWorkspace.willSleepNotification, object: nil)
    ws.addObserver(self, selector: #selector(systemWoke), name: NSWorkspace.didWakeNotification, object: nil)
    ws.addObserver(self, selector: #selector(sessionResigned), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    ws.addObserver(self, selector: #selector(sessionBecameActive), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    ws.addObserver(self, selector: #selector(appearanceChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)

    let dist = DistributedNotificationCenter.default()
    dist.addObserver(self, selector: #selector(screenLocked), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    dist.addObserver(self, selector: #selector(screenUnlocked), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)

    let nc = NotificationCenter.default
    nc.addObserver(self, selector: #selector(appearanceChanged), name: LibraryDesign.didChangeNotification, object: nil)
    nc.addObserver(self, selector: #selector(appearanceChanged), name: NSColor.systemColorsDidChangeNotification, object: nil)
    nc.addObserver(self, selector: #selector(systemSettingChanged), name: OrbitWorkspace.systemPageSettingDidChange, object: nil)
  }

  private func removeObservers() {
    guard observing else { return }
    observing = false
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    NotificationCenter.default.removeObserver(self)
  }

  /// Exposed for probes: simulates lock/sleep transitions identically to workspace notifications.
  func setPaused(_ paused: Bool, reason: PauseReason) {
    if paused {
      pauseReasons.insert(reason)
      stopSamplingOnly()
      if !previewMode { snapshot = nil }
    } else {
      pauseReasons.remove(reason)
      if pauseReasons.isEmpty && isShown && !previewMode { startIfNeeded() }
    }
  }

  @objc private func screenLocked() { setPaused(true, reason: .screenLocked) }
  @objc private func screenUnlocked() { setPaused(false, reason: .screenLocked) }
  @objc private func displaySlept() { setPaused(true, reason: .displayAsleep) }
  @objc private func displayWoke() { setPaused(false, reason: .displayAsleep) }
  @objc private func systemSlept() { setPaused(true, reason: .systemAsleep) }
  @objc private func systemWoke() { setPaused(false, reason: .systemAsleep) }
  @objc private func sessionResigned() { setPaused(true, reason: .sessionInactive) }
  @objc private func sessionBecameActive() { setPaused(false, reason: .sessionInactive) }
  @objc private func appearanceChanged() { rebuild() }
  @objc private func systemSettingChanged() {
    guard !previewMode, !OrbitWorkspace.shared.showsSystemPage else { return }
    stopAndClear()
    onDisabled?()
  }

  // MARK: - Rendering

  private struct MetricEntry {
    let title: String
    let valueText: String
    let compactValueText: String?
    let suffixText: String?
    let suffixColor: NSColor?
    let fraction: Double
    let barColor: NSColor
    let spokenValue: String
  }

  private func rebuild() {
    let s = textScale
    if groundFill != nil || themePalette != nil {
      layer?.backgroundColor = ground.cgColor
    }
    Study.set(heading, "System", 17 * s, 600, primaryInk, kern: -0.45)

    let entries = visibleEntries
    lastVisibleCount = entries.count

    if rows.count != entries.count {
      rows.forEach { $0.removeFromSuperview() }
      rows = entries.map { _ in
        let row = SystemMetricRow()
        addSubview(row)
        return row
      }
    }

    for (row, entry) in zip(rows, entries) {
      row.update(
        title: entry.title,
        value: entry.valueText,
        compactValue: entry.compactValueText,
        suffix: entry.suffixText,
        suffixColor: entry.suffixColor,
        fraction: entry.fraction,
        barColor: entry.barColor,
        trackColor: barTrackColor,
        primaryInk: primaryInk,
        quietInk: quietInk,
        scale: s,
        spokenValue: entry.spokenValue
      )
    }

    if entries.isEmpty {
      let note = emptyLabel ?? {
        let label = NSTextField(labelWithString: "")
        label.usesSingleLineMode = true
        label.lineBreakMode = .byTruncatingTail
        addSubview(label)
        emptyLabel = label
        return label
      }()
      let text = snapshot == nil ? "Reading…" : "System figures unavailable"
      Study.set(note, text, 13 * s, 400, quietInk)
      note.isHidden = false
    } else {
      emptyLabel?.isHidden = true
    }

    layoutContent()
  }

  private func layoutContent() {
    guard bounds.width > 0 else { return }
    let s = textScale
    let padX: CGFloat = 25
    let innerW = max(0, bounds.width - padX * 2)
    let headerH = ceil(30 * s)
    Study.place(heading, x: padX - 2, midY: 14 + headerH / 2, width: innerW)

    var y = 14 + headerH + 14
    let rowH = ceil(40 * s)
    let gap = ceil(14 * s)
    for row in rows {
      row.frame = NSRect(x: padX, y: y, width: innerW, height: rowH)
      y += rowH + gap
    }
    if let emptyLabel, !emptyLabel.isHidden {
      Study.place(emptyLabel, x: padX - 2, midY: y + ceil(12 * s), width: innerW)
    }
  }
}

/// One metric row: title on the left, tabular figure (+ optional semantic status word) on the right,
/// and a quiet rounded bar below. Real accessibility element for VoiceOver.
@MainActor
private final class SystemMetricRow: NSView {
  private var titleText = ""
  private var valueText = ""
  private var compactValueText: String?
  private var suffixText: String?
  private var suffixColor: NSColor?
  private var fraction: Double = 0
  private var barColor: NSColor = .controlAccentColor
  private var trackColor: NSColor = NSColor.white.withAlphaComponent(0.12)
  private var primaryInk: NSColor = .white
  private var quietInk: NSColor = NotchInk.quiet
  private var scale: CGFloat = 1

  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
  }
  required init?(coder: NSCoder) { nil }

  func update(title: String, value: String, compactValue: String?, suffix: String?, suffixColor: NSColor?, fraction: Double,
              barColor: NSColor, trackColor: NSColor, primaryInk: NSColor, quietInk: NSColor,
              scale: CGFloat, spokenValue: String) {
    titleText = title
    valueText = value
    compactValueText = compactValue
    suffixText = suffix
    self.suffixColor = suffixColor
    self.fraction = min(1, max(0, fraction))
    self.barColor = barColor
    self.trackColor = trackColor
    self.primaryInk = primaryInk
    self.quietInk = quietInk
    self.scale = scale
    setAccessibilityLabel(title)
    setAccessibilityValue(spokenValue)
    needsDisplay = true
  }

  private func buildRightText(_ text: String, valueFont: NSFont, scale s: CGFloat) -> NSMutableAttributedString {
    let attr = NSMutableAttributedString(string: text, attributes: [
      .font: valueFont, .foregroundColor: quietInk, .kern: -0.14
    ])
    if let suffixText, !suffixText.isEmpty {
      attr.append(NSAttributedString(string: " · ", attributes: [
        .font: valueFont, .foregroundColor: quietInk
      ]))
      attr.append(NSAttributedString(string: suffixText, attributes: [
        .font: NSFont.study(12.5 * s, 550), .foregroundColor: suffixColor ?? quietInk, .kern: -0.12
      ]))
    }
    let style = NSMutableParagraphStyle()
    style.alignment = .right
    style.lineBreakMode = .byTruncatingTail
    attr.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: attr.length))
    return attr
  }

  override func draw(_ dirtyRect: NSRect) {
    let s = scale
    let topMid = ceil(11 * s)
    let titleFont = NSFont.study(13.5 * s, 550)
    let valueFont = NSFont.study(13 * s, 450, tabular: true)
    let titleAttr: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: primaryInk, .kern: -0.16]
    let titleStr = NSAttributedString(string: titleText, attributes: titleAttr)
    let titleSize = titleStr.size()
    titleStr.draw(in: NSRect(x: 0, y: (topMid - titleSize.height / 2).rounded(), width: ceil(titleSize.width) + 2, height: ceil(titleSize.height)))

    let rightX = ceil(titleSize.width) + 12
    let rightW = max(0, bounds.width - rightX)
    var rightAttr = buildRightText(valueText, valueFont: valueFont, scale: s)
    if let compactValueText, rightAttr.size().width > rightW {
      rightAttr = buildRightText(compactValueText, valueFont: valueFont, scale: s)
    }
    let rightSize = rightAttr.size()
    rightAttr.draw(in: NSRect(x: rightX, y: (topMid - rightSize.height / 2).rounded(), width: rightW, height: ceil(rightSize.height)))

    // Quiet bar
    let barH = ceil(6 * s)
    let barY = ceil(28 * s)
    let trackRect = NSRect(x: 0, y: barY, width: bounds.width, height: barH)
    let radius = barH / 2
    trackColor.setFill()
    NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius).fill()

    if fraction > 0 {
      let fillW = min(bounds.width, max(barH, (bounds.width * CGFloat(fraction)).rounded()))
      barColor.setFill()
      NSBezierPath(roundedRect: NSRect(x: 0, y: barY, width: fillW, height: barH), xRadius: radius, yRadius: radius).fill()
    }
  }
}
