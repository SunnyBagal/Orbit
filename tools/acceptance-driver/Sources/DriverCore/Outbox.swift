import AcceptanceChecks
import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// The last step before the Mac: what `Outbox` hands an event, a press or a launch to, once it is
/// allowed. The driver's is `LiveWire`; a test's only notes what it was given.
@MainActor
protocol Wire {
  func post(_ event: CGEvent, to destination: Outbox.Destination)
  func pause(_ seconds: Double)
  func perform(_ action: String, on element: AXUIElement) -> Bool
  func set(_ attribute: String, of element: AXUIElement, to on: Bool) -> Bool
  /// Opens an app without bringing it to the front.
  func open(_ app: String, environment: [String: String])
}

/// The driver's one way out: every key, click, pointer move, menu press, clipboard write and launch.
/// Each first proves that the target is the test copy and that neither another Orbit nor Maccy runs,
/// or throws having sent nothing. There is no way past it: the driver itself has no other call that sends.
@MainActor
public final class Outbox {
  public enum Destination: Equatable, Sendable {
    /// One process, so a change of focus can never send the key into another app.
    case process(pid_t)
    case session
    /// Where the pointer and the system's own shortcuts come in.
    case hid
  }

  /// The process that must be the test copy. It changes when the copy is launched again.
  public var target: pid_t
  let place: TestCopy.Place
  /// Which pasteboard and which captures are the run's.
  public var ledger = RunLedger()
  /// Store IDs of the items this run made.
  public var created: Set<String> = []
  /// Someone else's copy was seen. Nothing is written any more, and the run must be repeated.
  public private(set) var outsideCopy = false
  /// The copy's saved history limit, read with its settings.
  public private(set) var historyLimit = 0
  private let settings: () -> [String: Any]?
  private let marker: (NSPasteboard) -> String?
  private let board: NSPasteboard
  private let system: TestCopy.System
  private let wire: any Wire

  /// `settings` reads the copy's saved settings, `marker` the item ID Orbit puts on what it writes.
  public convenience init(_ copy: TestCopy.Confirmed, settings: @escaping () -> [String: Any]?, marker: @escaping (NSPasteboard) -> String?) {
    self.init(copy, settings: settings, marker: marker, board: .general, system: .live, wire: LiveWire())
  }

  init(_ copy: TestCopy.Confirmed, settings: @escaping () -> [String: Any]?, marker: @escaping (NSPasteboard) -> String?,
       board: NSPasteboard, system: TestCopy.System, wire: any Wire) {
    target = copy.pid
    place = copy.place
    self.settings = settings
    self.marker = marker
    self.board = board
    self.system = system
    self.wire = wire
  }

  // MARK: The proof

  /// Throws unless the target is the test copy right now, alone.
  public func prove() throws {
    if let reason = TestCopy.refusal(TestCopy.facts(of: target, in: system), place: place) { throw HarnessError(reason) }
  }

  /// The proof before anything is copied: the copy also stores the driver's clips only.
  public func proveClosed() throws {
    try prove()
    let saved = settings()
    if let reason = TestCopy.settingsRefusal(saved) { throw HarnessError(reason) }
    historyLimit = saved?["historyLimit"] as? Int ?? 1_000
  }

  private enum Step {
    case post(CGEvent, Destination)
    case pause(Double)
  }

  /// One proof, then the steps at once: a click's press and release belong together.
  private func send(_ steps: [Step]) throws {
    try prove()
    for step in steps {
      switch step {
      case .post(let event, let destination): wire.post(event, to: destination)
      case .pause(let seconds): wire.pause(seconds)
      }
    }
  }

  // MARK: Keys

  public func key(_ code: Int, flags: CGEventFlags = [], to destination: Destination) throws {
    try stroke(code, to: destination) { $0.flags = flags }
  }

  /// One character, whatever the keyboard layout.
  public func character(_ scalar: Unicode.Scalar, virtualKey: Int, to destination: Destination) throws {
    var units = Array(String(scalar).utf16)
    try stroke(virtualKey, to: destination) { event in
      event.flags = []
      event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    }
  }

  private func stroke(_ code: Int, to destination: Destination, _ dress: (CGEvent) -> Void) throws {
    let source = CGEventSource(stateID: destination == .hid ? .hidSystemState : .combinedSessionState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false) else {
      throw HarnessError("could not build a keystroke")
    }
    for event in [down, up] { dress(event) }
    try send([.post(down, destination), .post(up, destination)])
  }

  // MARK: The pointer

  private func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left, flags: CGEventFlags? = nil,
                     clicks: Bool = true) throws -> Step {
    guard let event = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: type, mouseCursorPosition: point,
                              mouseButton: button) else { throw HarnessError("could not build a mouse event") }
    if let flags { event.flags = flags }
    if clicks { event.setIntegerValueField(.mouseEventClickState, value: 1) }
    return .post(event, .hid)
  }

  /// Puts the pointer on `point` and lets Orbit's tracking areas see it, before the last check and the click.
  public func aim(at point: CGPoint, flags: CGEventFlags = []) throws {
    try send([mouse(.mouseMoved, point, flags: flags, clicks: false), .pause(0.08)])
  }

  /// One click at `point`, where `aim` put the pointer. Mouse-down comes at once; the pointer then
  /// moves by `movement` before mouse-up.
  public func click(at point: CGPoint, movement: CGVector, flags: CGEventFlags) throws {
    let end = CGPoint(x: point.x + movement.dx, y: point.y + movement.dy)
    var steps = [try mouse(.leftMouseDown, point, flags: flags), .pause(0.04)]
    if movement.dx != 0 || movement.dy != 0 { steps += [try mouse(.leftMouseDragged, end, flags: flags), .pause(0.04)] }
    try send(steps + [mouse(.leftMouseUp, end, flags: flags)])
  }

  /// One right-click at `point`, where `aim` put the pointer (opens a context menu). Mouse-down comes first, at once.
  public func rightClick(at point: CGPoint) throws {
    try send([mouse(.rightMouseDown, point, .right), .pause(0.04), mouse(.rightMouseUp, point, .right)])
  }

  /// Resting on the notch opens the panels, so a move needs the proof too; without it the pointer stays.
  public func movePointer(to point: CGPoint) { try? send([mouse(.mouseMoved, point, clicks: false)]) }

  // MARK: Accessibility

  /// Whether the element took the action; false, with nothing sent, when the target isn't proven.
  public func press(_ element: AXUIElement) -> Bool { perform(kAXPressAction, on: element) }
  public func cancel(_ menu: AXUIElement) { _ = perform(kAXCancelAction, on: menu) }

  private func perform(_ action: String, on element: AXUIElement) -> Bool {
    guard (try? prove()) != nil else { return false }
    return wire.perform(action, on: element)
  }

  public func set(_ attribute: String, of element: AXUIElement, to on: Bool) -> Bool {
    guard (try? prove()) != nil else { return false }
    return wire.set(attribute, of: element, to: on)
  }

  // MARK: The pasteboard

  /// Before the first write: from here on, only the run's own clips may be on the pasteboard.
  public func begin(_ store: some ClipStoreReads) throws {
    try proveClosed()
    try ledger.begin(store, change: board.changeCount)
  }

  public func pasteboardIsOurs() -> Bool {
    ledger.pasteboardIsOurs(created: created, change: { board.changeCount }, marker: { marker(board) })
  }

  public func noteOutsideCopy() { outsideCopy = true }

  /// The only write to the pasteboard. It replaces a clip of the run (or, the first time, what was there
  /// at the start), never something copied since: that ends the run and stays where it is. The clip names
  /// the driver as its source, the one source the copy stores, unless it already names another.
  /// Returns when it was written.
  @discardableResult
  public func write(_ item: NSPasteboardItem) throws -> Double {
    let source = NSPasteboard.PasteboardType(CopyMarking.sourceType)
    guard item.types.contains(source) || item.setData(Data(TestCopy.clipSource.utf8), forType: source) else {
      throw HarnessError("could not mark the synthetic copy")
    }
    try proveClosed()
    guard !outsideCopy, pasteboardIsOurs() else {
      noteOutsideCopy()
      throw HarnessError(ClipGuard.outsideCopy)
    }
    let written = Date().timeIntervalSince1970
    ledger.ownChange = board.clearContents()
    guard board.writeObjects([item]) else { throw HarnessError("could not write the synthetic copy") }
    return written
  }

  /// Empties the pasteboard if it still holds the run's clip, so the real Orbit finds nothing to save when it's opened again.
  public func clearOwnClip() {
    guard ledger.holdsOwnClip(created: created, change: { board.changeCount }, marker: { marker(board) }) else { return }
    ledger.ownChange = board.clearContents()
  }

  // MARK: Launching the copy again

  /// Opens the test copy after it quit. What will be opened is checked first: the app on disk has the
  /// copy's own ID, no link leads elsewhere, and neither an Orbit nor Maccy runs.
  public func reopen() throws {
    if let reason = TestCopy.openRefusal(place: place, in: system) { throw HarnessError(reason) }
    wire.open(place.app, environment: ["CFFIXED_USER_HOME": place.home])
  }
}

/// The real thing. Nothing but `Outbox` makes one.
private struct LiveWire: Wire {
  func post(_ event: CGEvent, to destination: Outbox.Destination) {
    switch destination {
    case .process(let pid): event.postToPid(pid)
    case .session: event.post(tap: .cgSessionEventTap)
    case .hid: event.post(tap: .cghidEventTap)
    }
  }

  func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

  func perform(_ action: String, on element: AXUIElement) -> Bool {
    AXUIElementPerformAction(element, action as CFString) == .success
  }

  func set(_ attribute: String, of element: AXUIElement, to on: Bool) -> Bool {
    AXUIElementSetAttributeValue(element, attribute as CFString, (on ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef) == .success
  }

  func open(_ app: String, environment: [String: String]) {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    configuration.environment = environment
    NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app), configuration: configuration) { _, _ in }
  }
}
