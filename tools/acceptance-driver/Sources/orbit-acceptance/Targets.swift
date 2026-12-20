import AcceptanceChecks
import AppKit
import DriverCore
import ApplicationServices

/// Paste targets. Each trial uses a scratch window the driver created itself and closes
/// by its own reference, never "the front window". Only sizes are read from it.
typealias Target = TargetApp

extension TargetApp {
  var bundleID: String { "com.apple." + rawValue }
}

struct ScratchWindow {
  let target: Target
  let pid: pid_t
  let id: Int
  let quartzID: CGWindowID
  let identity: String
}

func quotedForShell(_ value: String) -> String {
  "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func quotedForAppleScript(_ value: String) -> String {
  "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func canonicalPath(_ path: String) -> String? {
  guard let resolved = path.withCString({ realpath($0, nil) }) else { return nil }
  defer { free(resolved) }
  return String(cString: resolved)
}

func sameLocalFile(_ actual: String, _ expected: String) -> Bool {
  guard let path = canonicalPath(actual) else { return false }
  return path == canonicalPath(expected)
}

func localPath(for address: String) -> String? {
  guard let url = URL(string: address), url.isFileURL else { return nil }
  let host = url.host(percentEncoded: false) ?? ""
  guard host.isEmpty || host == "localhost" else { return nil }
  return url.path(percentEncoded: false)
}

func axAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
  var result: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
  return result as? T
}

/// On-screen windows of `pid` (all layers), as the window server lists them.
func onScreenWindows(_ pid: pid_t) -> [(number: CGWindowID, layer: Int, bounds: CGRect)] {
  let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
  let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
  return windows.compactMap { info in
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

@MainActor
final class Targets {
  let scratch: URL
  private var terminalTicket: UUID?
  let pageTag = "Orbit acceptance " + UUID().uuidString + " "
  private(set) var windows: [Target: ScratchWindow] = [:]

  init(scratch: URL) { self.scratch = scratch }

  func apple(_ target: Target, _ commands: String) throws -> NSAppleEventDescriptor {
    let script = """
      with timeout of 5 seconds
        tell application id "\(target.bundleID)"
          \(commands)
        end tell
      end timeout
      """
    var detail: NSDictionary?
    guard let result = NSAppleScript(source: script)?.executeAndReturnError(&detail), detail == nil else {
      throw DriverError("\(target.rawValue) Automation failed (grant Automation when macOS asks)")
    }
    return result
  }

  private func windowIDs(_ target: Target) throws -> Set<Int32> {
    let ids = try apple(target, "get id of every window")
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
      _ = try apple(target, "activate")
      runLoopPause(0.4)
      guard try owns(existing) else { throw DriverError("\(target.rawValue) scratch window changed") }
      return existing
    }
    if NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).isEmpty {
      _ = try apple(target, "launch")
      runLoopPause(1.0)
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
      _ = try apple(target, "open (POSIX file \(quotedForAppleScript(identity)))")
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
      _ = try apple(target, "make new document with properties {URL:\(quotedForAppleScript(identity))}")
      id = try newWindowID(target, excluding: existing)
    case .terminal:
      guard let binary = Bundle.main.executablePath else { throw DriverError("driver path unknown") }
      try? FileManager.default.removeItem(at: scratch.appendingPathComponent("stop"))
      let ticket = try TerminalCounter.issue(in: scratch)
      terminalTicket = ticket
      let command = ["exec", quotedForShell(binary), "--owner-run", "--terminal-receiver", quotedForShell(scratch.path), ticket.uuidString]
        .joined(separator: " ")
      let reference = try apple(target, """
        set scratchTab to do script \(quotedForAppleScript(command))
        set scratchTTY to tty of scratchTab
        repeat with candidate in windows
          if tty of selected tab of candidate is scratchTTY then return {id of candidate, scratchTTY}
        end repeat
        """)
      id = Int(reference.atIndex(1)?.int32Value ?? 0)
      identity = reference.atIndex(2)?.stringValue ?? ""
    }
    guard id > 0, !existing.contains(Int32(id)), !identity.isEmpty else {
      throw DriverError("\(target.rawValue) did not create an independent scratch window")
    }
    // Hold the reference before further checks, so cleanup can still close it.
    windows[target] = ScratchWindow(target: target, pid: pid, id: id, quartzID: 0, identity: identity)
    _ = try apple(target, "activate")
    runLoopPause(0.8)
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

  func owns(_ window: ScratchWindow) throws -> Bool {
    guard NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == window.target.bundleID else {
      return false
    }
    let ref = "window id \(window.id)"
    let singleTab = "if (count of tabs of \(ref)) is not 1 then return missing value"
    let query: String
    switch window.target {
    case .textEdit: query = "return path of document of \(ref)"
    case .safari: query = "\(singleTab)\nreturn URL of current tab of \(ref)"
    case .terminal: query = "\(singleTab)\nreturn tty of selected tab of \(ref)"
    }
    let reported = try apple(window.target, """
      if not (exists \(ref)) then return missing value
      \(query)
      """)
    guard let actual = reported.stringValue else { return false }
    switch window.target {
    case .textEdit: return sameLocalFile(actual, window.identity)
    case .safari:
      guard let actualPath = localPath(for: actual), let scratchPath = localPath(for: window.identity) else {
        return false
      }
      return sameLocalFile(actualPath, scratchPath)
    case .terminal: return actual == window.identity
    }
  }

  /// The target app is frontmost and the scratch window is its front window.
  func isFront(_ window: ScratchWindow) -> Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
      && onScreenWindows(window.pid).first(where: { $0.layer == 0 })?.number == window.quartzID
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
      let title = try apple(.safari, "get name of current tab of window id \(window.id)").stringValue ?? ""
      value = title.hasPrefix(pageTag) ? Int(title.dropFirst(pageTag.count)) : nil
    case .terminal:
      guard let terminalTicket else { throw DriverError("Terminal counter missing") }
      let url = TerminalCounter.url(in: scratch, ticket: terminalTicket)
      value = (try? String(contentsOf: url, encoding: .utf8)).flatMap(Int.init)
    }
    guard let value else { throw DriverError("\(window.target.rawValue) scratch input size unavailable") }
    return value
  }

  /// Replaces the TextEdit scratch document's text with driver-generated `text` (A001).
  func setTextEditText(_ text: String, in window: ScratchWindow) throws {
    _ = try apple(.textEdit, "set text of document of window id \(window.id) to \(quotedForAppleScript(text))")
  }

  func close(_ target: Target) throws {
    guard let window = windows[target] else { return }
    if target == .terminal {
      try Data().write(to: scratch.appendingPathComponent("stop"))
      runLoopPause(0.3)
    }
    let ref = "window id \(window.id)"
    guard NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == target.bundleID,
          try apple(target, "return exists \(ref)").booleanValue else {
      windows[target] = nil
      return
    }
    guard try owns(window) else { throw DriverError("scratch window identity changed during cleanup") }
    _ = try apple(target, target == .textEdit ? "close document of \(ref) saving no" : "close \(ref)")
    windows[target] = nil
  }

  func closeAll() -> Bool {
    var ok = true
    for target in Target.allCases where windows[target] != nil {
      do { try close(target) } catch { ok = false }
    }
    return ok
  }
}
