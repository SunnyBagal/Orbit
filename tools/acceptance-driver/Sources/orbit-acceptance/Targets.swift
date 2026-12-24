import AcceptanceChecks
import AppKit
import DriverCore
import ApplicationServices

/// Paste targets. Each trial uses a scratch window the driver created itself and closes
/// by its own reference, never "the front window". Only sizes are read from it.
typealias Target = TargetApp

struct ScratchWindow {
  let target: Target
  let pid: pid_t
  let id: Int
  let quartzID: CGWindowID
  let identity: String
}

func axAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
  var result: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
  return result as? T
}

/// On-screen windows of `pid` (all layers), as the window server lists them.
func onScreenWindows(_ pid: pid_t) -> [(number: CGWindowID, layer: Int, bounds: CGRect)] {
  let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
  return windows(of: pid, in: CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? [])
}

/// The windows of `pid` in the window server's list of everyone's, in its order. One that can't be read is left out.
func windows(of pid: pid_t, in list: [[String: Any]]) -> [(number: CGWindowID, layer: Int, bounds: CGRect)] {
  list.compactMap { info in
    guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
          let number = info[kCGWindowNumber as String] as? CGWindowID,
          let layer = info[kCGWindowLayer as String] as? Int,
          let bounds = (info[kCGWindowBounds as String] as? NSDictionary)
            .flatMap({ CGRect(dictionaryRepresentation: $0 as CFDictionary) }) else { return nil }
    return (number, layer, bounds)
  }
}

/// A scratch Terminal session consumes input with echo off and saves only its byte count.
/// The scratch directory disappearing is also a stop signal if the driver is interrupted.
func receiveTerminalInput(in scratch: URL, ticket: UUID) throws {
  let result = try TerminalCounter.claim(in: scratch, ticket: ticket)
  defer { try? result.close() }
  var original = termios()
  guard tcgetattr(STDIN_FILENO, &original) == 0 else { throw DriverError("Terminal setup") }
  var raw = original
  cfmakeraw(&raw)
  guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { throw DriverError("Terminal setup") }
  defer { _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) }

  let stop = scratch.appendingPathComponent("stop")
  var count = 0
  var buffer = [UInt8](repeating: 0, count: 4096)
  var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
  while FileManager.default.fileExists(atPath: scratch.path), !FileManager.default.fileExists(atPath: stop.path) {
    let ready = poll(&input, 1, 50)
    if ready == -1 && errno == EINTR { continue }
    if ready <= 0 {
      if ready == 0 { continue }
      throw DriverError("Terminal input")
    }
    let size = read(STDIN_FILENO, &buffer, buffer.count)
    guard size > 0 else { return }
    count += size
    // Counts only grow, so the decimal representation never needs truncation.
    try result.seek(toOffset: 0)
    try result.write(contentsOf: Data(String(count).utf8))
  }
}

/// What `Targets` and the paste guard read of the other apps, and the scripts for the scratch windows. A test makes one up.
@MainActor
struct Desktop {
  var frontApp: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
  /// The app's windows on screen, front to back.
  var windows: (pid_t) -> [(number: CGWindowID, layer: Int, bounds: CGRect)] = { onScreenWindows($0) }
  var bundle: (pid_t) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
  /// The element of `app` that has the keyboard focus.
  var focused: (_ app: AXUIElement) -> AXUIElement? = { axAttribute($0, kAXFocusedUIElementAttribute) }
  /// The process that has the keyboard focus, whichever app counts as active: a panel over the front app, such as Spotlight,
  /// takes the keys without being it. "Useful for finding the focused accessibility object regardless of which application
  /// is currently active" (AXUIElement.h, `AXUIElementCreateSystemWide`). nil when macOS doesn't say within `keyTakerLimit`.
  /// A limit set on the system-wide object holds for every question of this process, so it is taken back (0: the default) at once.
  var keyTaker: () -> pid_t? = {
    let mac = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(mac, Float(keyTakerLimit))
    defer { AXUIElementSetMessagingTimeout(mac, 0) }
    guard let focused: AXUIElement = axAttribute(mac, kAXFocusedUIElementAttribute) else { return nil }
    var pid: pid_t = 0
    return AXUIElementGetPid(focused, &pid) == .success ? pid : nil
  }
  /// How long that question may take, in seconds. An app that is slower can't be told from one that changed meanwhile.
  static let keyTakerLimit = 0.3
  var clock: () -> Double = { ProcessInfo.processInfo.systemUptime }
  /// Gives the other apps time.
  var pause: (TimeInterval) -> Void = { runLoopPause($0) }
  var run: (ScratchScript, Target) throws -> NSAppleEventDescriptor = { try Outbox.run($0, in: $1) }
}

@MainActor
final class Targets {
  let scratch: URL
  let desktop: Desktop
  private var terminalTicket: UUID?
  let pageTag = "Orbit acceptance " + UUID().uuidString + " "
  private(set) var windows: [Target: ScratchWindow]
  /// A021's second TextEdit window, on the next desktop Space.
  private(set) var onNextSpace: ScratchWindow?
  var all: [ScratchWindow] { windows.values + [onNextSpace].compactMap { $0 } }

  init(scratch: URL, desktop: Desktop = Desktop(), windows: [Target: ScratchWindow] = [:]) {
    self.scratch = scratch
    self.desktop = desktop
    self.windows = windows
  }

  private func windowIDs(_ target: Target) throws -> Set<Int32> {
    let ids = try desktop.run(.windowIDs, target)
    return Set((0..<ids.numberOfItems).compactMap { ids.atIndex($0 + 1)?.int32Value })
  }

  private func newWindowID(_ target: Target, excluding existing: Set<Int32>) throws -> Int {
    let created = try windowIDs(target).subtracting(existing)
    guard created.count == 1, let id = created.first else {
      throw DriverError("\(target.rawValue) did not create an independent scratch window")
    }
    return Int(id)
  }

  /// The scratch window for `target`, created on first use and brought to the front.
  func window(_ target: Target) throws -> ScratchWindow {
    if let existing = windows[target] {
      _ = try desktop.run(.activate, target)
      desktop.pause(0.4)
      guard try owns(existing) else { throw DriverError("\(target.rawValue) scratch window changed") }
      return existing
    }
    if NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).isEmpty {
      _ = try desktop.run(.launch, target)
      desktop.pause(1.0)
    }
    let existing = try windowIDs(target)
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).first else {
      throw DriverError("\(target.rawValue) did not start")
    }
    let pid = app.processIdentifier
    let oldQuartzIDs = Set(onScreenWindows(pid).filter { $0.layer == 0 }.map(\.number))
    let identity: String
    let id: Int
    switch target {
    case .textEdit:
      let file = scratch.appendingPathComponent("TextEdit scratch.rtf")
      try "{\\rtf1\\ansi }".write(to: file, atomically: true, encoding: .utf8)
      identity = file.path
      _ = try desktop.run(.open(file: identity), target)
      id = try newWindowID(target, excluding: existing)
    case .safari:
      let file = scratch.appendingPathComponent("safari.html")
      let page = """
        <!doctype html><meta charset="utf-8"><title>\(pageTag)0</title>
        <textarea autofocus aria-label="Acceptance input"></textarea>
        <script>
          const input = document.querySelector('textarea');
          input.addEventListener('input', () => { document.title = '\(pageTag)' + input.value.length; });
        </script>
        """
      try page.write(to: file, atomically: true, encoding: .utf8)
      identity = file.absoluteString
      _ = try desktop.run(.newPage(address: identity), target)
      id = try newWindowID(target, excluding: existing)
    case .terminal:
      guard let binary = Bundle.main.executablePath else { throw DriverError("driver path unknown") }
      try? FileManager.default.removeItem(at: scratch.appendingPathComponent("stop"))
      let ticket = try TerminalCounter.issue(in: scratch)
      terminalTicket = ticket
      let reference = try desktop.run(.countBytes(driver: binary, folder: scratch.path, ticket: ticket), target)
      id = Int(reference.atIndex(1)?.int32Value ?? 0)
      identity = reference.atIndex(2)?.stringValue ?? ""
    }
    guard id > 0, !existing.contains(Int32(id)), !identity.isEmpty else {
      throw DriverError("\(target.rawValue) did not create an independent scratch window")
    }
    // Hold the reference before further checks, so cleanup can still close it.
    windows[target] = ScratchWindow(target: target, pid: pid, id: id, quartzID: 0, identity: identity)
    _ = try desktop.run(.activate, target)
    desktop.pause(0.8)
    guard try owns(windows[target]!) else {
      throw DriverError("\(target.rawValue) did not open the expected scratch document")
    }
    let created = onScreenWindows(pid).filter { $0.layer == 0 && !oldQuartzIDs.contains($0.number) }
    guard created.count == 1, let quartzID = created.first?.number else {
      throw DriverError("\(target.rawValue) scratch window could not be identified on screen")
    }
    let window = ScratchWindow(target: target, pid: pid, id: id, quartzID: quartzID, identity: identity)
    windows[target] = window
    return window
  }

  /// One more TextEdit scratch window, on the Space that shows now, so the hotkey has one in front there too (A021).
  /// TextEdit comes to the front only once that window is seen here: with none here, it would take the Mac back to its other Space.
  func openOnNextSpace() throws {
    guard let first = windows[.textEdit], onNextSpace == nil else { throw DriverError("TextEdit was not prepared") }
    let listed = try windowIDs(.textEdit), before = Set(desktop.windows(first.pid).map(\.number))
    let file = scratch.appendingPathComponent("TextEdit scratch 2.rtf")
    try "{\\rtf1\\ansi }".write(to: file, atomically: true, encoding: .utf8)
    _ = try desktop.run(.open(file: file.path), .textEdit)
    desktop.pause(0.8)
    let id = try newWindowID(.textEdit, excluding: listed)
    // Held before it is checked, so cleanup can close it.
    onNextSpace = ScratchWindow(target: .textEdit, pid: first.pid, id: id, quartzID: 0, identity: file.path)
    let new = desktop.windows(first.pid).filter { $0.layer == 0 && !before.contains($0.number) }
    guard new.count == 1, new[0].number != first.quartzID else { throw DriverError("no scratch window opened on the second Space") }
    let window = ScratchWindow(target: .textEdit, pid: first.pid, id: id, quartzID: new[0].number, identity: file.path)
    onNextSpace = window
    _ = try desktop.run(.activate, .textEdit)
    desktop.pause(0.4)
    guard try owns(window), isFront(window), !desktop.windows(first.pid).contains(where: { $0.number == first.quartzID }) else {
      throw DriverError("the scratch window on the second Space did not come to the front")
    }
  }

  func closeOnNextSpace() throws {
    if let window = onNextSpace { try shut(window) }
    onNextSpace = nil
  }

  func owns(_ window: ScratchWindow) throws -> Bool {
    guard desktop.bundle(window.pid) == window.target.bundleID else { return false }
    let reported = try desktop.run(.shown(window: window.id), window.target)
    guard let actual = reported.stringValue else { return false }
    switch window.target {
    case .textEdit: return ScratchFile.samePath(actual, window.identity)
    case .safari:
      guard let scratchPath = ScratchFile.path(for: window.identity) else { return false }
      return ScratchFile.same(actual, scratchPath)
    case .terminal: return actual == window.identity
    }
  }

  /// The target app is frontmost and the scratch window is its front window.
  func isFront(_ window: ScratchWindow) -> Bool {
    desktop.frontApp() == window.pid
      && desktop.windows(window.pid).first(where: { $0.layer == 0 })?.number == window.quartzID
  }

  /// The process that takes the keys, or nil when macOS names none in time. An answer that comes late counts as none.
  func keyTaker() -> pid_t? {
    let asked = desktop.clock()
    let taker = desktop.keyTaker()
    return desktop.clock() - asked <= Desktop.keyTakerLimit ? taker : nil
  }

  /// The scratch window is in front, and a key sent through the system would reach it, or the panel of Orbit (`copy`) over it.
  /// Any other app that takes the keys, or none that macOS names in time, is a no. The front window is asked again after that
  /// answer, because another app can come forward while macOS is still answering.
  func takesKeys(_ window: ScratchWindow, or copy: pid_t) -> Bool {
    guard isFront(window), let taker = keyTaker(), taker == window.pid || taker == copy else { return false }
    return isFront(window)
  }

  /// Characters (TextEdit, Safari) or bytes (Terminal) in the scratch input. A size, never text.
  func inputSize(_ window: ScratchWindow) throws -> Int {
    let value: Int?
    switch window.target {
    case .textEdit:
      let app = AXUIElementCreateApplication(window.pid)
      let field: AXUIElement? = axAttribute(app, kAXFocusedUIElementAttribute)
      value = field.flatMap { axAttribute($0, kAXNumberOfCharactersAttribute) }
    case .safari:
      let title = try desktop.run(.pageTitle(window: window.id), .safari).stringValue ?? ""
      value = title.hasPrefix(pageTag) ? Int(title.dropFirst(pageTag.count)) : nil
    case .terminal:
      guard let terminalTicket else { throw DriverError("Terminal counter missing") }
      let url = TerminalCounter.url(in: scratch, ticket: terminalTicket)
      value = (try? String(contentsOf: url, encoding: .utf8)).flatMap(Int.init)
    }
    guard let value else { throw DriverError("\(window.target.rawValue) scratch input size unavailable") }
    return value
  }

  func close(_ target: Target) throws {
    guard let window = windows[target] else { return }
    if target == .terminal {
      try Data().write(to: scratch.appendingPathComponent("stop"))
      desktop.pause(0.3)
    }
    try shut(window)
    windows[target] = nil
  }

  /// Closes the window, unless it is gone or shows anything but the scratch document.
  private func shut(_ window: ScratchWindow) throws {
    guard desktop.bundle(window.pid) == window.target.bundleID,
          try desktop.run(.exists(window: window.id), window.target).booleanValue else { return }
    guard try owns(window) else { throw DriverError("scratch window identity changed during cleanup") }
    _ = try desktop.run(.close(window: window.id), window.target)
  }

  func closeAll() -> Bool {
    var ok = (try? closeOnNextSpace()) != nil
    for target in Target.allCases where windows[target] != nil {
      do { try close(target) } catch { ok = false }
    }
    return ok
  }
}
