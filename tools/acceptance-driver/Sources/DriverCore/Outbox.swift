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

/// The pasteboard as `Outbox` uses it. A test wraps a private one, to copy something at a chosen moment.
@MainActor
protocol Clipboard {
  var changeCount: Int { get }
  func clearContents() -> Int
  func writeObjects(_ objects: [any NSPasteboardWriting]) -> Bool
  var pasteboardItems: [NSPasteboardItem]? { get }
}

extension NSPasteboard: Clipboard {}

/// Where every key, click, pointer move, menu press, clipboard write and launch of the driver goes out.
/// Each first proves that the target is the test copy and that neither another Orbit nor a known clipboard manager runs,
/// or throws having sent nothing. A key for one process, and an element, must be that target's own.
/// One thing needs no proof: the fixed scripts of `ScratchScript` for the driver's own scratch windows (`run`), so those can
/// still be closed when the copy is gone. Once the run is over (`requireRunning`) only what cleans up goes out. `SystemCallTests` lists every system call that any other file of the driver
/// may make; this is the only file that may send, write or open.
@MainActor
public final class Outbox {
  enum Destination: Equatable, Sendable {
    /// One process, so a change of focus can never send the key into another app.
    case process(pid_t)
    case session
    /// Where the pointer and the system's own shortcuts come in.
    case hid
  }

  /// The process that must be the test copy. It changes when the copy is launched again.
  public private(set) var target: pid_t
  let place: TestCopy.Place
  /// Which pasteboard and which captures are the run's.
  public private(set) var ledger = RunLedger()
  /// Store IDs of the items this run made.
  public internal(set) var created: Set<String> = []
  /// Someone else's copy was seen. Nothing is written any more, and the run must be repeated.
  public private(set) var outsideCopy = false
  /// Why the run is over though nobody copied anything: the hotkey opened nothing. It isn't pressed again.
  public private(set) var ended: String?
  /// The copy's saved history limit, read with its settings.
  public private(set) var historyLimit = 0
  /// ⌃→ was sent and ⌃← not yet.
  private var sentToNextSpace = false
  private let preferences: CopyPreferences
  private let board: any Clipboard
  private let system: TestCopy.System
  private let wire: any Wire
  /// Ctrl-C was pressed.
  private let interrupted: () -> Bool

  public convenience init(_ copy: TestCopy.Confirmed, interrupted: @escaping () -> Bool) {
    self.init(copy, preferences: CopyPreferences(), board: NSPasteboard.general, system: .live, wire: LiveWire(), interrupted: interrupted)
  }

  init(_ copy: TestCopy.Confirmed, preferences: CopyPreferences, board: any Clipboard, system: TestCopy.System, wire: any Wire,
       interrupted: @escaping () -> Bool) {
    target = copy.pid
    place = copy.place
    self.preferences = preferences
    self.board = board
    self.system = system
    self.wire = wire
    self.interrupted = interrupted
  }

  // MARK: The end of the run

  /// Why no check goes on, or nil: someone else's copy, or a hotkey that opened nothing.
  public var over: String? { outsideCopy ? ClipGuard.outsideCopy : ended }

  /// Throws once the run is over or Ctrl-C was pressed. Everything asks this but what cleaning up needs:
  /// - Esc and ⌘W to the copy's own process: they close its panels, menus, boxes and Settings window;
  /// - presses, cancels and the focus on the copy's own elements, and its status menu: closing them, resuming capture, and Quit (A025);
  /// - pointer moves: the pointer goes back to where it was;
  /// - ⌃← after ⌃→, and the scratch window out of full screen: back to where the run began (A021);
  /// - the copy's own settings while it is quit, and opening it again (A025, A024);
  /// - the scripts that close the scratch windows, and emptying the pasteboard if it still holds the run's clip.
  private func requireRunning() throws {
    if interrupted() { throw HarnessError(ClipGuard.Refusal.interrupted.reason) }
    if let over { throw HarnessError(over) }
  }

  // MARK: What the proof reads

  /// A value the copy saved, read fresh.
  public func savedPreference(_ key: String) -> CFPropertyList? { preferences.value(key) }

  /// The copy's saved settings: empty when it never saved any, nil when they can't be read.
  public func savedSettings() -> [String: Any]? {
    let saved = preferences.value(OrbitPreferences.settingsKey)
    guard saved == nil || saved is Data else { return nil }
    return SavedSettings.decode(saved as? Data)
  }

  /// The item ID that Orbit puts on what it writes (its own random ID, not content).
  public func markerID() -> String? {
    board.pasteboardItems?.first?.data(forType: NSPasteboard.PasteboardType(PasteboardShape.marker)).flatMap { String(data: $0, encoding: .utf8) }
  }

  public var changeCount: Int { board.changeCount }
  /// Each item's types, never what they hold.
  public var itemTypes: [[String]] { (board.pasteboardItems ?? []).map { $0.types.map(\.rawValue) } }

  // MARK: The proof

  /// The copy was launched again as `pid`, which has to prove itself like the first.
  public func follow(_ pid: pid_t) { target = pid }

  /// Throws unless the target is the test copy right now, alone.
  public func prove() throws {
    if let reason = TestCopy.refusal(TestCopy.facts(of: target, in: system), place: place) { throw HarnessError(reason) }
  }

  /// The proof before anything is copied: the copy also stores the driver's clips only.
  public func proveClosed() throws {
    try prove()
    let saved = savedSettings()
    if let reason = TestCopy.settingsRefusal(saved) { throw HarnessError(reason) }
    historyLimit = saved?["historyLimit"] as? Int ?? 1_000
  }

  private enum Step {
    case post(CGEvent, Destination)
    case pause(Double)
  }

  /// One proof, then `look`, which throws to send nothing, then the steps at once: a click's press and release belong together.
  /// What isn't `cleaning` up needs a run that goes on, before the proof and after the look: Ctrl-C can come in between.
  private func send(_ steps: [Step], cleaning: Bool = false, after look: () throws -> Void = {}) throws {
    if !cleaning { try requireRunning() }
    for case .post(_, .process(let pid)) in steps where pid != target {
      throw HarnessError("refused: a key was meant for another process than the test copy")
    }
    try prove()
    try look()
    if !cleaning { try requireRunning() }
    for step in steps {
      switch step {
      case .post(let event, let destination): wire.post(event, to: destination)
      case .pause(let seconds): wire.pause(seconds)
      }
    }
  }

  // MARK: Keys

  /// A key straight to the test copy's process. Only the two after it go to whatever takes keys now.
  public func key(_ code: Int, flags: CGEventFlags = [], to pid: pid_t) throws {
    let closes = code == kVK_Escape || (code == kVK_ANSI_W && flags == .maskCommand)
    try stroke(code, to: .process(pid), cleaning: closes) { $0.flags = flags }
  }

  /// One character, whatever the keyboard layout.
  public func character(_ scalar: Unicode.Scalar, virtualKey: Int, to pid: pid_t) throws {
    try stroke(virtualKey, to: .process(pid), dressed(as: scalar))
  }

  /// Orbit's hotkey: the one the copy has saved, read now, or the default it starts with. No caller can name another.
  /// If the copy doesn't take it, it reaches whatever takes keys. So `front` is asked last, and a no sends nothing.
  public func pressHotkey(while front: () -> Bool) throws {
    try requireRunning()
    guard let chord = Chord.hotkey(saved: preferences.value(SavedSettings.hotkeyKey)) else {
      throw HarnessError("refused: the test copy's saved hotkey is off or unreadable; prepare the copy again")
    }
    guard chord.isSafeHotkey else {
      throw HarnessError("refused: the test copy's saved hotkey could be a shortcut of macOS or another app; prepare the copy again")
    }
    try stroke(chord.keyCode, to: .session, after: {
      guard front() else {
        throw HarnessError("refused: neither the scratch window nor the test copy's panel would take the keys, so the hotkey was not pressed")
      }
    }) { $0.flags = chord.modifiers.cgFlags }
  }

  /// One letter a–z for the scratch window, without modifiers. `front` is asked last, and a no sends nothing.
  public func typeLetter(_ letter: Unicode.Scalar, while front: () -> Bool) throws {
    guard ("a"..."z").contains(letter) else { throw HarnessError("system typing takes a-z only") }
    try stroke(kVK_ANSI_A, to: .session, after: {
      guard front() else { throw HarnessError("the scratch window was not frontmost, so the driver stopped typing") }
    }, dressed(as: letter))
  }

  /// ⌃→ to the next desktop Space, ⌃← back. If those shortcuts are off, the app in front gets the key instead. So the way
  /// there needs the scratch window in front, and the way back needs that the way there took it off the screen:
  /// then macOS takes the keys.
  public func switchSpace(forward: Bool, inFront: () -> Bool, onScreen: () -> Bool) throws {
    guard forward || sentToNextSpace else { throw HarnessError("refused: the driver did not leave this Space") }
    try stroke(forward ? kVK_RightArrow : kVK_LeftArrow, to: .hid, cleaning: !forward, after: {
      guard forward ? inFront() : !onScreen() else {
        throw HarnessError(forward ? "the scratch window was not frontmost" : "the scratch window was already on screen")
      }
    }) { $0.flags = [.maskControl, .maskSecondaryFn, .maskNumericPad] }
    sentToNextSpace = forward
  }

  private func dressed(as scalar: Unicode.Scalar) -> (CGEvent) -> Void {
    { event in
      var units = Array(String(scalar).utf16)
      event.flags = []
      event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
    }
  }

  private func stroke(_ code: Int, to destination: Destination, cleaning: Bool = false, after look: () throws -> Void = {},
                      _ dress: (CGEvent) -> Void) throws {
    let source = CGEventSource(stateID: destination == .hid ? .hidSystemState : .combinedSessionState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: false) else {
      throw HarnessError("could not build a keystroke")
    }
    for event in [down, up] { dress(event) }
    try send([.post(down, destination), .post(up, destination)], cleaning: cleaning, after: look)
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

  /// The last look before a click: its window must be the copy's. A banner or another app's window on top is not.
  /// The mouse-down is posted right after; a window that opens in between can't be seen.
  private func look(at point: CGPoint) throws {
    guard system.windowOwner(point) == target else {
      throw HarnessError("refused: what is under the pointer is not the test copy's window, so nothing was clicked")
    }
  }

  /// One click at `point`, where `aim` put the pointer. Mouse-down comes at once; the pointer then
  /// moves by `movement` before mouse-up.
  public func click(at point: CGPoint, movement: CGVector, flags: CGEventFlags) throws {
    let end = CGPoint(x: point.x + movement.dx, y: point.y + movement.dy)
    var steps = [try mouse(.leftMouseDown, point, flags: flags), .pause(0.04)]
    if movement.dx != 0 || movement.dy != 0 { steps += [try mouse(.leftMouseDragged, end, flags: flags), .pause(0.04)] }
    try send(steps + [mouse(.leftMouseUp, end, flags: flags)], after: { try look(at: point) })
  }

  /// One right-click at `point`, where `aim` put the pointer (opens a context menu). Mouse-down comes first, at once.
  public func rightClick(at point: CGPoint) throws {
    try send([mouse(.rightMouseDown, point, .right), .pause(0.04), mouse(.rightMouseUp, point, .right)], after: { try look(at: point) })
  }

  /// Resting on the notch opens the panels, so a move needs the proof too; without it the pointer stays.
  public func movePointer(to point: CGPoint) { try? send([mouse(.mouseMoved, point, clicks: false)], cleaning: true) }

  // MARK: Accessibility

  /// Whether the element took the action; false, with nothing sent, when the target isn't proven.
  public func press(_ element: AXUIElement) -> Bool { perform(kAXPressAction, on: element) }
  public func cancel(_ menu: AXUIElement) { _ = perform(kAXCancelAction, on: menu) }

  /// Opens the menu of the copy's status item by pressing the element itself. No click: macOS shows other apps' status
  /// items in windows of its own, so nothing under the pointer could prove whose item it is, but the element names its
  /// process. The answer isn't used: an app that is busy showing the menu often doesn't give one in time.
  public func openMenu(of item: AXUIElement) throws {
    guard owner(of: item) == target else { throw HarnessError("refused: the status item is not the test copy's") }
    try prove()
    _ = wire.perform(kAXPressAction, on: item)
  }

  private func perform(_ action: String, on element: AXUIElement) -> Bool {
    guard owner(of: element) == target, (try? prove()) != nil else { return false }
    return wire.perform(action, on: element)
  }

  public func set(_ attribute: String, of element: AXUIElement, to on: Bool) -> Bool {
    guard owner(of: element) == target, (try? prove()) != nil else { return false }
    return wire.set(attribute, of: element, to: on)
  }

  /// The one element of another app that is touched: TextEdit's window with the scratch file, in and out of full screen (A021).
  public func setFullScreen(_ window: AXUIElement, showing file: String, to on: Bool) -> Bool {
    guard let pid = owner(of: window), system.bundle(pid).id == "com.apple.TextEdit", shows(window, file), (try? prove()) != nil,
          !on || (try? requireRunning()) != nil else { return false }
    return wire.set("AXFullScreen", of: window, to: on)
  }

  /// Whether `window` shows this very file. No name or place on screen can stand in for it.
  public func shows(_ window: AXUIElement, _ file: String) -> Bool {
    system.document(window).map { ScratchFile.same($0, file) } ?? false
  }

  private func owner(of element: AXUIElement) -> pid_t? {
    var pid: pid_t = 0
    return AXUIElementGetPid(element, &pid) == .success ? pid : nil
  }

  // MARK: The pasteboard

  /// Before the first write: from here on, only the run's own clips may be on the pasteboard.
  public func begin(_ store: some ClipStoreReads) throws {
    try proveClosed()
    try ledger.begin(store, change: board.changeCount)
  }

  public func pasteboardIsOurs() -> Bool {
    ledger.pasteboardIsOurs(created: created, change: { board.changeCount }, marker: markerID)
  }

  /// Everything the store captured since the run began becomes the run's; false, with nothing taken, when any of it isn't.
  public func adoptOwnCaptures(_ store: some ClipStoreReads, images: Set<String>, marker: String) throws -> Bool {
    guard let captured = try ledger.ownCaptures(store, images: images, marker: marker) else { return false }
    created.formUnion(captured)
    return true
  }

  public func noteOutsideCopy() { outsideCopy = true }

  /// The hotkey was pressed and nothing opened: another app may have got it, so the run is over.
  public func noteDeafHotkey() { ended = Self.deafHotkey }
  public static let deafHotkey = "the hotkey opened nothing, so another app may have got it; the run ended there"

  /// The only write to the pasteboard. It replaces a clip of the run (or, the first time, what was there
  /// at the start), never something copied since: that ends the run and stays where it is. The clip names
  /// the driver as its source, the one source the copy stores, unless it already names another.
  /// Returns when it was written.
  @discardableResult
  public func write(_ item: NSPasteboardItem) throws -> Double {
    try requireRunning()
    let source = NSPasteboard.PasteboardType(CopyMarking.sourceType)
    guard item.types.contains(source) || item.setData(Data(TestCopy.clipSource.utf8), forType: source) else {
      throw HarnessError("could not mark the synthetic copy")
    }
    try proveClosed()
    guard !outsideCopy, pasteboardIsOurs() else {
      noteOutsideCopy()
      throw HarnessError(ClipGuard.outsideCopy)
    }
    try requireRunning()
    let written = Date().timeIntervalSince1970
    ledger.ownChange = board.clearContents()
    guard board.writeObjects([item]) else { throw HarnessError("could not write the synthetic copy") }
    return written
  }

  /// Empties the pasteboard if it still holds the run's clip, so the real Orbit finds nothing to save when it's opened again.
  public func clearOwnClip() {
    guard ledger.holdsOwnClip(created: created, change: { board.changeCount }, marker: markerID) else { return }
    ledger.ownChange = board.clearContents()
  }

  // MARK: Scratch windows

  /// Sends one of the fixed scripts to the app with the scratch window.
  public static func run(_ script: ScratchScript, in app: TargetApp) throws -> NSAppleEventDescriptor {
    guard let source = script.source(for: app) else { throw HarnessError("\(app.rawValue) has no such script") }
    var detail: NSDictionary?
    guard let result = NSAppleScript(source: source)?.executeAndReturnError(&detail), detail == nil else {
      throw HarnessError("\(app.rawValue) Automation failed (grant Automation when macOS asks)")
    }
    return result
  }

  // MARK: The copy's settings

  /// Puts the copy's own settings back (A025). Only while it's quit: a running copy would write over them.
  public func putBack(_ values: [(key: String, value: CFPropertyList?)]) throws {
    guard !system.runs(TestCopy.bundleID) else { throw HarnessError("refused: the test copy still runs, so its settings were not put back") }
    preferences.save(values)
  }

  // MARK: Launching the copy again

  /// Opens the test copy after it quit. What will be opened is checked first: the app on disk has the
  /// copy's own ID, no link leads elsewhere, and neither an Orbit nor a known clipboard manager runs.
  public func reopen() throws {
    if let reason = TestCopy.openRefusal(place: place, in: system) { throw HarnessError(reason) }
    wire.open(place.app, environment: ["CFFIXED_USER_HOME": place.home])
  }
}

/// The real thing. Only `Outbox` makes one; a test makes one whose three calls to macOS are replaced.
struct LiveWire: Wire {
  var postToProcess: (CGEvent, pid_t) -> Void = { $0.postToPid($1) }
  var postToTap: (CGEvent, CGEventTapLocation) -> Void = { $0.post(tap: $1) }
  var launch: (URL, NSWorkspace.OpenConfiguration) -> Void = { NSWorkspace.shared.openApplication(at: $0, configuration: $1) { _, _ in } }

  func post(_ event: CGEvent, to destination: Outbox.Destination) {
    switch destination {
    case .process(let pid): postToProcess(event, pid)
    case .session: postToTap(event, .cgSessionEventTap)
    case .hid: postToTap(event, .cghidEventTap)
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
    launch(URL(fileURLWithPath: app), configuration)
  }
}
