import AppKit

/// Asks for the days before Expire goes on, and says how many clips would go at once.
/// Only Turn On turns it on: Cancel, Escape, closing the window and quitting leave it off.
@MainActor
final class ExpirySheet: NSObject, NSTextFieldDelegate {
  private final class Panel: NSPanel {
    var onCancel: (() -> Void)?
    /// Tab goes through these with or without Full Keyboard Access, or Turn On would need the pointer.
    var stops: [NSView] = []
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override func sendEvent(_ event: NSEvent) {
      KeyboardFocusCue.note(event)
      if event.type == .keyDown, event.keyCode == 48 { return step(event.modifierFlags.contains(.shift) ? -1 : 1) }
      super.sendEvent(event)
    }
    private func step(_ by: Int) {
      let open = stops.filter(\.acceptsFirstResponder)
      let here = open.firstIndex { $0 === firstResponder || ($0 as? NSControl)?.currentEditor() != nil }
      guard !open.isEmpty else { return }
      makeFirstResponder(open[((here ?? -by) + by + open.count) % open.count])
    }
  }

  private final class Body: NSView {
    var place: (() -> Void)?
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); place?() }
  }

  static let title = "Expire older unpinned items", fieldLabel = "Keep items for (days)"
  private static let pad: CGFloat = 20

  private let panel: Panel, body = Body()
  private let heading = NSTextField(wrappingLabelWithString: ExpirySheet.title)
  private let label = NSTextField(labelWithString: ExpirySheet.fieldLabel)
  private let box = NSView(), field = NSTextField(string: "30")
  private let line = NSTextField(wrappingLabelWithString: "")
  private let cancel = OrbitPillButton(title: "Cancel", fontSize: 13, horizontalPadding: 14)
  private let turnOn = OrbitPillButton(title: "Turn On", fontSize: 13, weight: .semibold, textColor: LibraryPalette.accent,
                                       fill: LibraryPalette.accentFill, hoverFill: LibraryPalette.accentFillHover, horizontalPadding: 14)
  private let count: (Int) async -> Int?
  private var counting: Task<Void, Never>?
  /// The days that the line speaks of. Turn On waits for it.
  private var told: Int?
  private var goes: Int?
  private var chosen: Int?
  private weak var parent: NSWindow?

  /// Puts the panel on the window and calls back when it has ended. Only probes replace these two, to keep it off screen.
  static var begin: (NSWindow, NSPanel, @escaping () -> Void) -> Void = { window, panel, ended in window.beginSheet(panel) { _ in ended() } }
  static var finish: (NSWindow, NSPanel) -> Void = { window, panel in window.endSheet(panel) }

  /// `count` says how many clips are older than that many days, or nil if it can't.
  /// `done` gets the days, or nil if Expire stays off. While the limits are on hold nothing goes yet.
  static func ask(on window: NSWindow, onHold: Bool = false, count: @escaping (Int) async -> Int?, done: @escaping (Int?) -> Void) {
    guard window.attachedSheet == nil else { return done(nil) }
    let sheet = ExpirySheet(width: min(340, window.contentLayoutRect.width - 24), count: onHold ? { _ in 0 } : count)
    if onHold { sheet.nothingGoes = "Nothing is deleted until you choose Use These Limits. Soltro then says how many clips go." }
    sheet.show(on: window, done)
  }

  private var nothingGoes = ExpirySheet.words(for: 0)

  private init(width: CGFloat, count: @escaping (Int) async -> Int?) {
    self.count = count
    panel = Panel(contentRect: NSRect(x: 0, y: 0, width: width, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
    super.init()
    panel.title = Self.title
    panel.isReleasedWhenClosed = false
    // Or Quit and logging out would wait for an answer.
    panel.preventsApplicationTerminationWhenModal = false
    panel.onCancel = { [weak self] in self?.end(nil) }

    heading.font = .systemFont(ofSize: 14, weight: .semibold)
    heading.textColor = LibraryPalette.primaryText
    label.font = .systemFont(ofSize: 13)
    label.textColor = LibraryPalette.primaryText
    line.font = .systemFont(ofSize: 12)
    box.wantsLayer = true
    box.layer?.cornerRadius = LibraryTokens.radii.control
    box.layer?.borderWidth = 1
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    field.textColor = LibraryPalette.primaryText
    field.alignment = .right
    field.delegate = self
    field.setAccessibilityLabel(Self.fieldLabel)
    field.cell?.setAccessibilityLabel(Self.fieldLabel) // the cell is what VoiceOver meets
    box.addSubview(field)
    cancel.onPress = { [weak self] in self?.end(nil) }
    turnOn.onPress = { [weak self] in self?.confirm() }
    for view in [heading, label, box, line, cancel, turnOn] as [NSView] { body.addSubview(view) }
    body.place = { [weak self] in self?.place() }
    panel.contentView = body
    panel.stops = [field, cancel, turnOn]
    panel.initialFirstResponder = field

    // Room for the longest line, so the sheet keeps its size while the number is typed.
    let inner = width - Self.pad * 2
    let tallest = [Self.words(for: 9_999_999), Self.words(for: nil)].map { text -> CGFloat in
      line.stringValue = text
      return height(of: line, inner)
    }.max() ?? 0
    lineHeight = tallest
    panel.setContentSize(NSSize(width: width, height: 20 + height(of: heading, inner) + 14 + 26 + 12 + tallest + 16 + 30 + 20))
  }

  private var lineHeight: CGFloat = 0
  private func height(of text: NSTextField, _ width: CGFloat) -> CGFloat {
    ceil(text.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height)
  }

  private func place() {
    let width = body.bounds.width, inner = width - Self.pad * 2, rtl = body.userInterfaceLayoutDirection == .rightToLeft
    func put(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
      view.frame = NSRect(x: rtl ? width - x - w : x, y: y, width: w, height: h)
    }
    for text in [heading, label, line] { text.alignment = rtl ? .right : .left }
    var y: CGFloat = 20
    let top = height(of: heading, inner)
    put(heading, Self.pad, y, inner, top)
    y += top + 14
    put(label, Self.pad, y + 4, inner - 92 - 10, 18)
    put(box, width - Self.pad - 92, y, 92, 26)
    field.frame = NSRect(x: 8, y: 4, width: 76, height: 18)
    y += 26 + 12
    put(line, Self.pad, y, inner, lineHeight)
    y += lineHeight + 16
    let on = ceil(turnOn.fittingWidth), off = ceil(cancel.fittingWidth)
    put(turnOn, width - Self.pad - on, y, on, 30)
    put(cancel, width - Self.pad - on - 8 - off, y, off, 30)
  }

  private func show(on window: NSWindow, _ done: @escaping (Int?) -> Void) {
    parent = window
    LibraryTheme.current.style(panel, glassUnderContent: true)
    panel.effectiveAppearance.performAsCurrentDrawingAppearance {
      box.layer?.backgroundColor = LibraryPalette.inputFill.cgColor
      box.layer?.borderColor = LibraryPalette.borderFocus.cgColor
    }
    // Another design has other colours, and a closed window has no use for the question.
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(leave), name: NSWindow.willCloseNotification, object: window)
    center.addObserver(self, selector: #selector(leave), name: LibraryDesign.didChangeNotification, object: nil)
    Self.begin(window, panel) { // keeps this object until the sheet ends
      center.removeObserver(self)
      done(self.chosen)
    }
    field.selectText(nil)
    countAgain()
  }

  @objc private func leave() { end(nil) }

  private func end(_ days: Int?) {
    counting?.cancel()
    chosen = days
    panel.stops = []
    if let parent { Self.finish(parent, panel) }
    panel.orderOut(nil)
  }

  private func confirm() {
    guard let days, days == told else { return }
    end(days)
  }

  // MARK: The number and its line

  /// "1,000" or "1.000", as the Mac's region writes it, and the digits of any script.
  private var days: Int? {
    let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), reader = NumberFormatter()
    reader.numberStyle = .decimal
    reader.allowsFloats = false
    return (Int(text) ?? reader.number(from: text).flatMap { Int(exactly: $0) }).flatMap { $0 > 0 ? $0 : nil }
  }

  static func words(for goes: Int?) -> String {
    switch goes {
    case nil: "Soltro couldn’t count the older clips. They are deleted when you turn this on. Pinned clips stay."
    case 0: "No unpinned clips are older than that, so nothing is deleted now."
    case 1: "1 clip is older than that and is deleted when you turn this on. Pinned clips stay."
    case let many?: "\(many.formatted()) clips are older than that and are deleted when you turn this on. Pinned clips stay."
    }
  }

  func controlTextDidChange(_ note: Notification) { countAgain() }

  private func countAgain() {
    counting?.cancel()
    told = nil
    goes = nil
    guard let days else { return say("Enter a number of days, 1 or more.", LibraryPalette.warning) }
    say("Counting older clips…", LibraryPalette.subtleText, aloud: false)
    counting = Task { [weak self, count] in
      let found = await count(days)
      guard !Task.isCancelled, let self else { return }
      told = days
      goes = found
      say(found == 0 ? nothingGoes : Self.words(for: found), found == 0 ? LibraryPalette.subtleText : LibraryPalette.warning)
    }
  }

  private func say(_ text: String, _ color: NSColor, aloud: Bool = true) {
    line.stringValue = text
    line.textColor = color
    turnOn.isEnabled = told != nil
    field.setAccessibilityHelp(text)
    guard aloud else { return }
    NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
      .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
    ])
  }

  func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
    switch selector {
    case #selector(NSResponder.insertNewline(_:)):
      // Return ends typing a number. It turns Expire on only when that deletes nothing.
      if goes == 0 { confirm() } else { textView.selectAll(nil) }
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      end(nil)
      return true
    default:
      return false
    }
  }
}
