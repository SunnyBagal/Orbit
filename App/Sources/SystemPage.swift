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

/// The page's colours on the notch's black. Only the first bar colour follows the theme.
@MainActor
struct SystemInk {
  let primary = NSColor.white
  let quiet, rule, track, cool, warm, alert: NSColor

  init(accent: NSColor, strong: Bool) {
    quiet = strong ? .study(0xD2D2D8) : NotchInk.quiet
    rule = strong ? NSColor.white.withAlphaComponent(0.34) : NotchInk.rule
    track = NSColor.white.withAlphaComponent(strong ? 0.26 : 0.14)
    cool = Self.readable(accent)
    warm = Self.readable(.study(0xB4A0E0))
    alert = NotchInk.orange
  }

  static var current: SystemInk {
    let theme = LibraryTheme.current
    return SystemInk(accent: theme.design == .macOS ? .controlAccentColor : theme.colors.accent,
                     strong: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
  }

  /// A light theme's accent is too dark for black: it goes toward white until it reads like text (4.5:1).
  static func readable(_ color: NSColor) -> NSColor {
    for step in stride(from: CGFloat(0), to: 1, by: 0.1) {
      let candidate = color.mixed(step, with: .white)
      if contrastOnBlack(candidate) >= 4.5 { return candidate }
    }
    return .white
  }

  static func contrastOnBlack(_ color: NSColor) -> CGFloat {
    let c = color.usingColorSpace(.sRGB) ?? color
    func linear(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    return (0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent) + 0.05) / 0.05
  }
}

/// This Mac, CPU, GPU, RAM with the three apps that use the most of it, and disks.
/// It reads only while it is on screen, and stops at once on close, screen lock and display sleep.
@MainActor
final class NotchSystemPage: NSView, NotchPage {
  struct PauseReason: OptionSet {
    let rawValue: UInt8
    static let screenLocked = PauseReason(rawValue: 1 << 0)
    static let displayAsleep = PauseReason(rawValue: 1 << 1)
    static let systemAsleep = PauseReason(rawValue: 1 << 2)
    static let sessionInactive = PauseReason(rawValue: 1 << 3)
  }

  /// Probes put made-up counters here.
  static var makeSampler: () -> SystemSampler = { SystemSampler() }
  /// The natural height changed, so the notch can refit.
  var onResize: (() -> Void)?
  /// The System page switch was turned off while the page is open.
  var onDisabled: (() -> Void)?
  /// Only for probes: how an app's icon is read, and which section has just been drawn.
  static var readIcon: @Sendable (String) -> CGImage? = { NotchSystemPage.appIcon($0) }
  static var sectionDrawn: ((String) -> Void)?
  /// Only for probes: a text size other than the system's.
  var textScaleOverride: CGFloat? { didSet { rebuild() } }

  private var sampler: SystemSampler?
  private var appIcons: AgentDashboardHosts?
  private(set) var snapshot: SystemSnapshot?
  private var observing = false
  private var pauseReasons: PauseReason = []
  private var naturalHeight: CGFloat = 0

  private let scrollView = NSScrollView.study(nil)
  private let document = SystemPageDocument()
  private var sections: [SystemSectionView] = []
  private let waiting = NSTextField(labelWithString: "")

  override var isFlipped: Bool { true }

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    scrollView.documentView = document
    addSubview(scrollView)
    waiting.lineBreakMode = .byTruncatingTail
    addSubview(waiting)
    rebuild()
  }
  required init?(coder: NSCoder) { nil }

  // MARK: Words

  /// One decimal below 100, none above, so a figure keeps its shape while it changes.
  /// Memory counts in 1024 like Activity Monitor, disks in 1000 like Finder.
  static func bytes(_ bytes: UInt64, binary: Bool) -> String {
    let base: Double = binary ? 1024 : 1000
    let mb = Double(bytes) / (base * base)
    if mb < base { return "\(Int(mb.rounded())) MB" }
    let gb = mb / base
    let (value, unit) = gb < base ? (gb, "GB") : (gb / base, "TB")
    return value < 99.95 ? String(format: "%.1f %@", value, unit) : "\(Int(value.rounded())) \(unit)"
  }

  static func swap(_ used: UInt64?, of total: UInt64?) -> String? {
    guard let used else { return nil }
    guard let total, total > 0 else { return bytes(used, binary: true) }
    let mb = 1024.0 * 1024, gb = mb * 1024
    if Double(total) >= gb { return String(format: "%.1f / %.1f GB", Double(used) / gb, Double(total) / gb) }
    return "\(Int((Double(used) / mb).rounded())) / \(Int((Double(total) / mb).rounded())) MB"
  }

  private static func percent(_ fraction: Double) -> Int { Int((fraction * 100).rounded()) }

  // MARK: NotchPage

  private var scale: CGFloat {
    max(1, min(1.5, textScaleOverride ?? NSFont.preferredFont(forTextStyle: .body).pointSize / 13))
  }
  private static let top: CGFloat = 14, bottom: CGFloat = 16, side: CGFloat = 22

  func height(for width: CGFloat) -> CGFloat {
    // Until the first reading, which takes a moment: about what a Mac with one disk needs.
    guard !sections.isEmpty else { return ceil(442 * scale) }
    return Self.top + sections.reduce(0) { $0 + $1.fullHeight } + Self.bottom
  }

  func refresh() {
    startIfNeeded()
    rebuild()
  }

  func tick() {}

  override func layout() {
    super.layout()
    place()
  }

  // MARK: Reading, only while shown

  private var isShown: Bool { window != nil && !isHiddenOrHasHiddenAncestor }
  var isSampling: Bool { sampler?.isRunning == true }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil { stopAndClear() } else { startIfNeeded() }
  }

  override func viewDidHide() {
    super.viewDidHide()
    stopAndClear()
  }

  override func viewDidUnhide() {
    super.viewDidUnhide()
    refresh()
  }

  private func startIfNeeded() {
    guard isShown else { return }
    installObservers()
    guard pauseReasons.isEmpty, sampler == nil else { return }
    let next = Self.makeSampler()
    sampler = next
    next.start { [weak self] sample in
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self, self.sampler === next, self.isShown else { return }
          self.show(sample)
        }
      }
    }
  }

  private func show(_ sample: SystemSnapshot) {
    snapshot = sample
    if appIcons == nil {
      let store = AgentDashboardHosts(read: Self.readIcon)
      // Only the section the icons stand in.
      store.changed = { [weak self] in self?.sections.first { $0.accessibilityLabel() == "RAM" }?.needsDisplay = true }
      appIcons = store
    }
    for app in sample.topApps { if let path = app.appPath { appIcons?.request(path) } }
    rebuild()
    let height = height(for: bounds.width)
    if height != naturalHeight {
      naturalHeight = height
      onResize?()
    }
  }

  private nonisolated static func appIcon(_ path: String) -> CGImage? {
    var rect = NSRect(x: 0, y: 0, width: 32, height: 32)
    guard let source = NSWorkspace.shared.icon(forFile: path).cgImage(forProposedRect: &rect, context: nil, hints: nil),
          let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: 32, height: 32))
    return context.makeImage()
  }

  private func stopSampling() {
    sampler?.stop()
    sampler = nil
    snapshot = nil
  }

  private func stopAndClear() {
    stopSampling()
    removeObservers()
    appIcons = nil
    pauseReasons = []
    naturalHeight = 0
    sections = []
    document.subviews = []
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

    let distributed = DistributedNotificationCenter.default()
    distributed.addObserver(self, selector: #selector(screenLocked), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    distributed.addObserver(self, selector: #selector(screenUnlocked), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)

    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(appearanceChanged), name: LibraryDesign.didChangeNotification, object: nil)
    center.addObserver(self, selector: #selector(appearanceChanged), name: NSColor.systemColorsDidChangeNotification, object: nil)
    center.addObserver(self, selector: #selector(systemSettingChanged), name: OrbitWorkspace.systemPageSettingDidChange, object: nil)
  }

  private func removeObservers() {
    guard observing else { return }
    observing = false
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    NotificationCenter.default.removeObserver(self)
  }

  /// Every reason must be gone before it reads again.
  func setPaused(_ paused: Bool, reason: PauseReason) {
    if paused {
      pauseReasons.insert(reason)
      stopSampling()
    } else {
      pauseReasons.remove(reason)
      startIfNeeded()
    }
  }

  @objc private func screenLocked() { setPaused(true, reason: .screenLocked) }
  // macOS can leave out one half of a pair, so these also end what must be over by then, as CaptureService does.
  @objc private func screenUnlocked() { setPaused(false, reason: [.screenLocked, .sessionInactive, .displayAsleep, .systemAsleep]) }
  @objc private func displaySlept() { setPaused(true, reason: .displayAsleep) }
  @objc private func displayWoke() { setPaused(false, reason: [.displayAsleep, .systemAsleep]) }
  @objc private func systemSlept() { setPaused(true, reason: .systemAsleep) }
  @objc private func systemWoke() { setPaused(false, reason: .systemAsleep) }
  @objc private func sessionResigned() { setPaused(true, reason: .sessionInactive) }
  @objc private func sessionBecameActive() { setPaused(false, reason: .sessionInactive) }
  @objc private func appearanceChanged() {
    rebuild()
    sections.forEach { $0.needsDisplay = true }
  }
  @objc private func systemSettingChanged() {
    guard !OrbitWorkspace.shared.showsSystemPage else { return }
    stopAndClear()
    onDisabled?()
  }

  // MARK: What is shown

  private func rebuild() {
    // A pause clears the figures but keeps the page as it was until the next reading.
    guard let snapshot else {
      waiting.isHidden = !sections.isEmpty
      Study.set(waiting, "Reading this Mac…", 13 * scale, 400, NotchInk.quiet)
      place()
      return
    }
    waiting.isHidden = true
    let paint = SystemPaint(ink: .current, scale: scale)
    let contents = [thisMac(snapshot.host, paint), cpu(snapshot, paint), gpu(snapshot.graphics, paint),
                    ram(snapshot, paint), disks(snapshot.disks, paint)].compactMap { $0 }
    // A section keeps its view, so VoiceOver stays where it is while the figures change.
    let views = contents.enumerated().map { index, content in
      let view = sections.first { $0.accessibilityLabel() == content.label } ?? SystemSectionView()
      view.show(content, paint: paint, divided: index > 0)
      return view
    }
    if views != sections {
      sections = views
      document.subviews = views
    }
    place()
  }

  private func place() {
    scrollView.frame = bounds
    Study.place(waiting, x: Self.side, midY: Self.top + ceil(10 * scale), width: max(0, bounds.width - 2 * Self.side))
    var y = Self.top
    for section in sections {
      section.frame = NSRect(x: Self.side, y: y, width: max(0, bounds.width - 2 * Self.side), height: section.fullHeight)
      y += section.fullHeight
    }
    document.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, y + Self.bottom))
  }

  private func thisMac(_ host: SystemHostInfo?, _ paint: SystemPaint) -> SystemSection {
    let facts = [host?.macOSVersion, SystemSampler.formatUptime(host?.uptimeSeconds)].compactMap { $0 }
    return SystemSection(label: "This Mac", spoken: facts.joined(separator: ", "), height: paint.px(20)) { width in
      let used = paint.right(facts.joined(separator: " · "), 12.5, 400, paint.ink.quiet, to: width, mid: paint.px(10))
      paint.name("This Mac", symbol: "display", width: width - used)
    }
  }

  private func cpu(_ snapshot: SystemSnapshot, _ paint: SystemPaint) -> SystemSection? {
    guard let rate = snapshot.cpu else { return nil }
    let value: Double? = if case .value(let percent) = rate { percent } else { nil }
    return meter("CPU", symbol: "cpu", detail: snapshot.host?.cpuModel, percent: value, paint)
  }

  private func gpu(_ reading: SystemGraphicsReading?, _ paint: SystemPaint) -> SystemSection? {
    reading.map { meter("GPU", symbol: "square.stack.3d.up", detail: $0.name, percent: $0.percent, paint) }
  }

  /// A dash until there are two readings to compare.
  private func meter(_ name: String, symbol: String, detail: String?, percent: Double?, _ paint: SystemPaint) -> SystemSection {
    let shown = percent.map { Int($0.rounded()) }
    let spoken = [detail, shown.map { "\($0) percent" } ?? "measuring"].compactMap { $0 }.joined(separator: ", ")
    return SystemSection(label: name, spoken: spoken, height: paint.px(34)) { width in
      paint.heading(name, symbol: symbol, detail: detail, value: shown.map { "\($0)%" } ?? "–", paint.ink.primary, width: width)
      paint.bar(y: paint.px(26), width: width, fraction: (percent ?? 0) / 100, paint.ink.cool)
    }
  }

  private func ram(_ snapshot: SystemSnapshot, _ paint: SystemPaint) -> SystemSection? {
    guard let memory = snapshot.memory else { return nil }
    let total = Self.bytes(memory.totalBytes, binary: true), percent = Self.percent(memory.usedFraction)
    let word: String? = switch memory.pressure {
    case .warning: "Getting short"
    case .critical: "Short"
    case .normal, .unknown: nil
    }
    let color = word == nil ? paint.ink.warm : paint.ink.alert
    var rows = [("Used", Self.bytes(memory.usedBytes, binary: true)), ("Available", Self.bytes(memory.availableBytes, binary: true))]
    if let swap = Self.swap(memory.swapUsedBytes, of: memory.swapTotalBytes) { rows.append(("Swap", swap)) }
    let apps = snapshot.topApps.prefix(3).map { (app: $0, size: Self.bytes($0.memoryBytes, binary: true)) }

    var spoken = ["\(total), \(percent) percent used"]
    if let word { spoken.append("memory is \(word.lowercased())") }
    spoken += rows.map { "\($0.0.lowercased()) \($0.1.replacingOccurrences(of: " / ", with: " of "))" }
    if !apps.isEmpty { spoken.append("most used by your apps " + apps.map { "\($0.app.name) \($0.size)" }.joined(separator: ", ")) }

    let rowsTop = paint.px(40), rowHeight = paint.px(20), appHeight = paint.px(22)
    let captionTop = rowsTop + CGFloat(rows.count) * rowHeight + paint.px(6), appsTop = captionTop + paint.px(18)
    let height = apps.isEmpty ? captionTop - paint.px(6) : appsTop + CGFloat(apps.count) * appHeight
    return SystemSection(label: "RAM", spoken: spoken.joined(separator: ", "), height: height) { [weak self] width in
      paint.heading("RAM", symbol: "memorychip", detail: total, value: [word, "\(percent)%"].compactMap { $0 }.joined(separator: " · "),
                    color, width: width)
      paint.bar(y: paint.px(26), width: width, fraction: memory.usedFraction, color)
      for (index, row) in rows.enumerated() {
        let mid = rowsTop + (CGFloat(index) + 0.5) * rowHeight
        let used = paint.right(row.1, 12.5, 450, paint.ink.quiet, to: width, mid: mid)
        paint.left(row.0, 12.5, 400, paint.ink.quiet, x: 0, mid: mid, width: width - used - 8)
      }
      guard !apps.isEmpty else { return }
      paint.left("Top apps", 11.5, 450, paint.ink.quiet, x: 0, mid: captionTop + paint.px(9), width: width)
      let side = paint.px(16)
      for (index, row) in apps.enumerated() {
        let mid = appsTop + (CGFloat(index) + 0.5) * appHeight
        if let path = row.app.appPath, let icon = self?.appIcons?.icon(path) {
          icon.draw(in: NSRect(x: 0, y: (mid - side / 2).rounded(), width: side, height: side), from: .zero,
                    operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
          paint.symbol(row.app.isWebPages ? "globe" : "app", x: 0, mid: mid)
        }
        let used = paint.right(row.size, 12.5, 450, paint.ink.quiet, to: width, mid: mid)
        paint.left(row.app.name, 12.5, 450, paint.ink.primary, x: side + paint.px(7), mid: mid, width: width - used - side - paint.px(15))
      }
    }
  }

  private func disks(_ disks: [SystemDiskReading], _ paint: SystemPaint) -> SystemSection? {
    guard !disks.isEmpty else { return nil }
    let rows = disks.map { (name: $0.name, free: Self.bytes($0.availableBytes, binary: false),
                            size: Self.bytes($0.totalBytes, binary: false), fraction: $0.usedFraction) }
    let spoken = rows.map { "\($0.name) \($0.free) free of \($0.size), \(Self.percent($0.fraction)) percent used" }
    let first = paint.px(26), step = paint.px(42)
    return SystemSection(label: "Disk", spoken: spoken.joined(separator: ", "),
                         height: first + CGFloat(rows.count) * step - paint.px(11)) { width in
      let size = width - paint.px(52), free = size - paint.px(74), names = free - paint.px(74)
      let head = paint.px(10)
      paint.name("Disk", symbol: "internaldrive", width: names)
      for (title, edge) in [("free", free), ("size", size), ("used", width)] {
        paint.right(title, 11.5, 450, paint.ink.quiet, to: edge, mid: head)
      }
      for (index, row) in rows.enumerated() {
        let y = first + CGFloat(index) * step, mid = y + paint.px(10)
        // Only a disk that is nearly full asks for attention.
        let color = row.fraction > 0.9 ? paint.ink.alert : paint.ink.warm
        paint.left(row.name, 12.5, 450, paint.ink.primary, x: 0, mid: mid, width: names)
        paint.right(row.free, 12.5, 450, paint.ink.quiet, to: free, mid: mid)
        paint.right(row.size, 12.5, 450, paint.ink.quiet, to: size, mid: mid)
        paint.right("\(Self.percent(row.fraction))%", 13, 550, color, to: width, mid: mid)
        paint.bar(y: y + paint.px(24), width: width, fraction: row.fraction, color)
      }
    }
  }
}

/// One section: its name and one spoken sentence for VoiceOver, its height without the line above, and its drawing.
private struct SystemSection {
  let label, spoken: String
  let height: CGFloat
  let draw: @MainActor (CGFloat) -> Void
}

/// The page's few drawing steps at one text size.
@MainActor
private struct SystemPaint {
  let ink: SystemInk
  let scale: CGFloat

  func px(_ value: CGFloat) -> CGFloat { ceil(value * scale) }

  func left(_ text: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, x: CGFloat, mid: CGFloat, width: CGFloat) {
    NotchInk.text(text, size * scale, weight, color, x: x, mid: mid, width: width, tabular: true)
  }

  /// Ends at `edge` and says how wide it is, so that what stands left of it can stop in time.
  @discardableResult
  func right(_ text: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, to edge: CGFloat, mid: CGFloat) -> CGFloat {
    let width = Study.width(text, .study(size * scale, weight, tabular: true)) + 1
    NotchInk.text(text, size * scale, weight, color, x: edge - width, mid: mid, width: width, align: .right, tabular: true)
    return width
  }

  func name(_ name: String, symbol: String, width: CGFloat) {
    self.symbol(symbol, x: 0, mid: px(10))
    left(name, 13.5, 550, ink.primary, x: px(23), mid: px(10), width: width - px(23))
  }

  func heading(_ name: String, symbol: String, detail: String?, value: String, _ color: NSColor, width: CGFloat) {
    let used = right(value, 13.5, 550, color, to: width, mid: px(10))
    self.name(name, symbol: symbol, width: width - used)
    let x = px(23) + Study.width(name, .study(13.5 * scale, 550, tabular: true)) + px(8)
    if let detail { left(detail, 12.5, 400, ink.quiet, x: x, mid: px(10), width: width - used - x - px(8)) }
  }

  /// Centred in a column of its own, because the symbols differ in width. Tinted here: a palette of one
  /// colour would fill the faint inside of a screen as well.
  func symbol(_ name: String, x: CGFloat, mid: CGFloat) {
    let look = NSImage.SymbolConfiguration(pointSize: 12.5 * scale, weight: .regular)
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(look),
          let context = NSGraphicsContext.current?.cgContext else { return }
    let rect = NSRect(x: (x + (px(16) - image.size.width) / 2).rounded(), y: (mid - image.size.height / 2).rounded(),
                      width: image.size.width, height: image.size.height)
    context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    ink.quiet.setFill()
    rect.fill(using: .sourceAtop)
    context.endTransparencyLayer()
  }

  func bar(y: CGFloat, width: CGFloat, fraction: Double, _ color: NSColor) {
    let height = px(4)
    func fill(_ width: CGFloat, _ color: NSColor) {
      color.setFill()
      NSBezierPath(roundedRect: NSRect(x: 0, y: y, width: width, height: height), xRadius: height / 2, yRadius: height / 2).fill()
    }
    fill(width, ink.track)
    if fraction > 0 { fill(min(width, max(height, width * CGFloat(fraction))), color) }
  }
}

private final class SystemPageDocument: NSView {
  override var isFlipped: Bool { true }
}

@MainActor
private final class SystemSectionView: NSView {
  private var content: SystemSection?
  private var paint: SystemPaint?
  private var divided = false
  private var above: CGFloat { divided ? paint?.px(18) ?? 0 : 0 }
  var fullHeight: CGFloat { above + (content?.height ?? 0) }

  override var isFlipped: Bool { true }

  /// The spoken sentence holds every figure that is drawn: when it is the same, nothing is drawn again.
  func show(_ content: SystemSection, paint: SystemPaint, divided: Bool) {
    let same = self.content?.spoken == content.spoken && self.paint?.scale == paint.scale && self.divided == divided
    self.content = content
    self.paint = paint
    self.divided = divided
    if same { return }
    setAccessibilityElement(true)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(content.label)
    setAccessibilityValue(content.spoken)
    needsDisplay = true
  }

  /// A section draws into a bitmap of its own. With `draw(_:)` Core Animation hands the drawing to the graphics
  /// processor, and that loads Metal into the app: about 8 MB for as long as the app runs, and more freed blocks.
  override var wantsUpdateLayer: Bool { true }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    needsDisplay = true
  }

  override func updateLayer() {
    let scale = window?.backingScaleFactor ?? 2
    guard let layer, let space = window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: Int(ceil(bounds.width * scale)), height: Int(ceil(bounds.height * scale)),
                                  bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return }
    context.translateBy(x: 0, y: CGFloat(context.height))
    context.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    drawContent()
    NSGraphicsContext.restoreGraphicsState()
    layer.contentsScale = scale
    layer.contents = context.makeImage()
  }

  private func drawContent() {
    guard let content, let paint else { return }
    if divided {
      paint.ink.rule.setFill()
      NSRect(x: 0, y: paint.px(9), width: bounds.width, height: 1).fill()
    }
    let shift = NSAffineTransform()
    shift.translateX(by: 0, yBy: above)
    shift.concat()
    content.draw(bounds.width)
    NotchSystemPage.sectionDrawn?(content.label)
  }
}
