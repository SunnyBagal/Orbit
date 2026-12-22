import AppKit
import ApplicationServices
import Carbon.HIToolbox

struct TrialError: Error {
  let reason: String
  init(_ reason: String) { self.reason = reason }
}

enum Target: String, CaseIterable {
  case textEdit = "TextEdit", safari = "Safari", terminal = "Terminal"

  var bundleID: String { "com.apple." + rawValue }
}

enum Mode: String {
  case normal, plain, copyOnly

  var flags: CGEventFlags {
    switch self {
    case .normal: []
    case .plain: .maskShift
    case .copyOnly: .maskCommand
    }
  }
}

struct Hotkey: Decodable {
  let carbonKeyCode: Int
  let carbonModifiers: Int

  var flags: CGEventFlags {
    var flags: CGEventFlags = []
    if carbonModifiers & cmdKey != 0 { flags.insert(.maskCommand) }
    if carbonModifiers & controlKey != 0 { flags.insert(.maskControl) }
    if carbonModifiers & optionKey != 0 { flags.insert(.maskAlternate) }
    if carbonModifiers & shiftKey != 0 { flags.insert(.maskShift) }
    return flags
  }
}

func configuredOrbitHotkey() throws -> Hotkey {
  let domain = "com.sunnybagal.orbit" as CFString
  let saved = CFPreferencesCopyAppValue("KeyboardShortcuts_OrbitOpenHistory" as CFString, domain)
  if let encoded = saved as? String {
    guard let decoded = try? JSONDecoder().decode(Hotkey.self, from: Data(encoded.utf8)) else {
      throw TrialError("Could not decode Orbit's configured hotkey")
    }
    return decoded
  }
  if saved == nil {
    return Hotkey(carbonKeyCode: kVK_ANSI_V, carbonModifiers: controlKey | cmdKey)
  }
  throw TrialError("Orbit's hotkey is disabled")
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
  "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
    .replacingOccurrences(of: "\"", with: "\\\"") + "\""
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

func accessibilityAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
  var result: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
  return result as? T
}

func onScreenWindows(_ pid: pid_t, layer: Int) -> [CGWindowID] {
  let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
  let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
  return windows.compactMap {
    guard $0[kCGWindowOwnerPID as String] as? pid_t == pid,
          $0[kCGWindowLayer as String] as? Int == layer else { return nil }
    return $0[kCGWindowNumber as String] as? CGWindowID
  }
}

// A scratch Terminal session consumes input with echo disabled and saves only its byte count.
// The scratch directory disappearing is also a stop signal if the driver is interrupted.
func receiveTerminalInput(in scratch: URL) throws {
  var original = termios()
  guard tcgetattr(STDIN_FILENO, &original) == 0 else { throw TrialError("Terminal setup") }
  var raw = original
  cfmakeraw(&raw)
  guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else { throw TrialError("Terminal setup") }
  defer { _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) }

  let stop = scratch.appendingPathComponent("stop")
  let result = scratch.appendingPathComponent("terminal-count")
  var count = 0
  try String(count).write(to: result, atomically: true, encoding: .utf8)
  var buffer = [UInt8](repeating: 0, count: 4096)
  var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
  while FileManager.default.fileExists(atPath: scratch.path),
        !FileManager.default.fileExists(atPath: stop.path) {
    let ready = poll(&input, 1, 50)
    if ready == -1 && errno == EINTR { continue }
    if ready <= 0 {
      if ready == 0 { continue }
      throw TrialError("Terminal input")
    }
    let size = read(STDIN_FILENO, &buffer, buffer.count)
    guard size > 0 else { return }
    count += size
    try String(count).write(to: result, atomically: true, encoding: .utf8)
  }
}

@MainActor
final class Trials {
  let countPerApp: Int
  let scratch: URL
  let log: FileHandle
  let orbit: NSRunningApplication
  let token = String(repeating: "X", count: Int.random(in: 113...227)) + UUID().uuidString
  let pageTag = "Orbit trial " + UUID().uuidString + " "
  let board = NSPasteboard.general
  var window: ScratchWindow?
  var expectedPasteCount: Int?
  var scratchFocus: (application: AXUIElement, field: AXUIElement)?
  var eventTap: CFMachPort?
  var vetoed = false
  var postedPastes = 0
  var passed = 0
  var attempted = 0

  var planned: Int { countPerApp * Target.allCases.count + 2 }

  init(countPerApp: Int, scratch: URL, log: FileHandle, orbit: NSRunningApplication) {
    self.countPerApp = countPerApp
    self.scratch = scratch
    self.log = log
    self.orbit = orbit
  }

  func writeLog(_ line: String) throws {
    try log.write(contentsOf: Data((line + "\n").utf8))
  }

  func apple(_ target: Target, _ commands: String) throws -> NSAppleEventDescriptor {
    let script = """
      with timeout of 3 seconds
        tell application id "\(target.bundleID)"
          \(commands)
        end tell
      end timeout
      """
    var detail: NSDictionary?
    guard let result = NSAppleScript(source: script)?.executeAndReturnError(&detail), detail == nil else {
      throw TrialError("\(target.rawValue) Automation failed")
    }
    return result
  }

  func windowIDs(for target: Target) throws -> Set<Int32> {
    let ids = try apple(target, "get id of every window")
    return Set((0..<ids.numberOfItems).compactMap { ids.atIndex($0 + 1)?.int32Value })
  }

  func newWindowID(for target: Target, excluding existing: Set<Int32>) throws -> Int {
    let created = try windowIDs(for: target).subtracting(existing)
    guard created.count == 1, let id = created.first else {
      throw TrialError("\(target.rawValue) did not create an independent scratch window")
    }
    return Int(id)
  }

  func createWindow(_ target: Target) throws {
    let existing = try windowIDs(for: target)
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).first else {
      throw TrialError("\(target.rawValue) did not start")
    }
    let pid = app.processIdentifier
    let oldQuartzIDs = Set(onScreenWindows(pid, layer: 0))
    let identity: String
    let id: Int
    switch target {
    case .textEdit:
      let file = scratch.appendingPathComponent("TextEdit scratch.rtf")
      try "{\\rtf1\\ansi }".write(to: file, atomically: true, encoding: .utf8)
      identity = file.path
      _ = try apple(target, "open (POSIX file \(quotedForAppleScript(identity)))")
      id = try newWindowID(for: target, excluding: existing)
    case .safari:
      let file = scratch.appendingPathComponent("safari.html")
      let page = """
        <!doctype html><meta charset="utf-8"><title>\(pageTag)0</title>
        <textarea autofocus aria-label="Paste trial input"></textarea>
        <script>
          const input = document.querySelector('textarea');
          input.addEventListener('input', () => {
            document.title = '\(pageTag)' + input.value.length;
          });
        </script>
        """
      try page.write(to: file, atomically: true, encoding: .utf8)
      identity = file.absoluteString
      _ = try apple(target, "make new document with properties {URL:\(quotedForAppleScript(identity))}")
      id = try newWindowID(for: target, excluding: existing)
    case .terminal:
      let command = ["exec", quotedForShell(scratch.appendingPathComponent("runner").path),
                     "--terminal-receiver", quotedForShell(scratch.path)].joined(separator: " ")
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
      throw TrialError("\(target.rawValue) did not create an independent scratch window")
    }
    // Retain ownership before further checks so cleanup can still address this window.
    let candidate = ScratchWindow(target: target, pid: pid, id: id, quartzID: 0, identity: identity)
    window = candidate
    _ = try apple(target, "activate")
    pause(0.6)
    if target == .terminal {
      let receiverFile = scratch.appendingPathComponent("terminal-count")
      let deadline = Date().addingTimeInterval(5.0)
      while !FileManager.default.fileExists(atPath: receiverFile.path), Date() < deadline {
        pause(0.05)
      }
    }
    guard try ownsWindow(candidate) else {
      throw TrialError("\(target.rawValue) did not open the expected scratch document")
    }
    let created = onScreenWindows(pid, layer: 0).filter { !oldQuartzIDs.contains($0) }
    guard created.count == 1, let quartzID = created.first else {
      throw TrialError("\(target.rawValue) scratch window could not be identified on screen")
    }
    window = ScratchWindow(target: target, pid: pid, id: id, quartzID: quartzID, identity: identity)
  }

  func ownsWindow(_ window: ScratchWindow) throws -> Bool {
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
    case .textEdit:
      return sameLocalFile(actual, window.identity)
    case .safari:
      guard let actualPath = localPath(for: actual), let scratchPath = localPath(for: window.identity) else {
        return false
      }
      return sameLocalFile(actualPath, scratchPath)
    case .terminal:
      return actual == window.identity
    }
  }

  func cleanUp() throws {
    expectedPasteCount = nil
    guard let window else { return }
    if window.target == .terminal {
      try Data().write(to: scratch.appendingPathComponent("stop"))
      pause(0.25)
    }
    let ref = "window id \(window.id)"
    guard NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == window.target.bundleID,
          try apple(window.target, "return exists \(ref)").booleanValue else {
      self.window = nil
      return
    }
    guard try ownsWindow(window) else { throw TrialError("Scratch window identity changed during cleanup") }
    let close = window.target == .textEdit ? "close document of \(ref) saving no" : "close \(ref)"
    _ = try apple(window.target, close)
    self.window = nil
  }

  func hasFrontWindow(_ window: ScratchWindow) -> Bool {
    NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
      && onScreenWindows(window.pid, layer: 0).first == window.quartzID
  }

  func verifyFront(_ window: ScratchWindow, count: Int) throws {
    guard !interrupted, try ownsWindow(window),
          try apple(window.target, "return id of window 1").int32Value == window.id,
          hasFrontWindow(window), board.changeCount == count else {
      throw TrialError("Interrupted, focus changed, or the clipboard changed unexpectedly")
    }
  }

  func targetCount(_ window: ScratchWindow) throws -> Int {
    let value: Int?
    switch window.target {
    case .textEdit:
      let app = AXUIElementCreateApplication(window.pid)
      let field: AXUIElement? = accessibilityAttribute(app, kAXFocusedUIElementAttribute)
      value = field.flatMap { accessibilityAttribute($0, kAXNumberOfCharactersAttribute) }
    case .safari:
      let title = try apple(.safari, "get name of current tab of window id \(window.id)").stringValue ?? ""
      value = title.hasPrefix(pageTag) ? Int(title.dropFirst(pageTag.count)) : nil
    case .terminal:
      let url = scratch.appendingPathComponent("terminal-count")
      value = (try? String(contentsOf: url, encoding: .utf8)).flatMap(Int.init)
    }
    guard let value else { throw TrialError("\(window.target.rawValue) scratch input is unavailable") }
    return value
  }

  func seedFixture(after previousCount: Int) throws -> Int {
    guard board.changeCount == previousCount else { throw TrialError("Clipboard changed before seeding") }
    let fixture = NSPasteboardItem()
    let rich = Data("{\\rtf1\\ansi\\b \(token)}".utf8)
    guard fixture.setString(token, forType: .string), fixture.setData(rich, forType: .rtf),
          board.clearContents() == previousCount + 1, board.writeObjects([fixture]),
          board.changeCount == previousCount + 1 else {
      throw TrialError("Could not seed the synthetic fixture")
    }
    return previousCount + 1
  }

  func key(_ keyCode: Int, flags: CGEventFlags, to pid: pid_t? = nil) throws {
    let source = CGEventSource(stateID: .combinedSessionState)
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
      throw TrialError("Could not construct a test keystroke")
    }
    for event in [down, up] {
      event.flags = flags
      if let pid { event.postToPid(pid) } else { event.post(tap: .cgSessionEventTap) }
    }
  }

  func installPasteGuard() throws {
    let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
    let tap = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap,
                                options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, data in
      guard let data else { return nil }
      // This callback runs synchronously on the main run loop that owns the tap.
      nonisolated(unsafe) let event = event
      let allowed = MainActor.assumeIsolated {
        let trials = Unmanaged<Trials>.fromOpaque(data).takeUnretainedValue()
        return trials.allowsEvent(type, event: event)
      }
      return allowed ? .passUnretained(event) : nil
    }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    guard let tap, let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
      throw TrialError("Could not install the Accessibility event guard")
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    eventTap = tap
  }

  func allowsEvent(_ type: CGEventType, event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      vetoed = true
      return false
    }
    guard event.getIntegerValueField(.eventSourceUnixProcessID) == orbit.processIdentifier,
          PasteTrialKeyCode.isCommandV(event) else { return true }

    guard !interrupted, let window,
          let expectedPasteCount, board.changeCount == expectedPasteCount,
          event.getIntegerValueField(.eventTargetUnixProcessID) == window.pid,
          hasFrontWindow(window), let scratchFocus,
          let current: AXUIElement = accessibilityAttribute(
            scratchFocus.application, kAXFocusedUIElementAttribute),
          CFEqual(current, scratchFocus.field) else {
      vetoed = true
      return false
    }
    if type == .keyDown { postedPastes += 1 }
    return true
  }

  func runTrial(_ mode: Mode, in window: ScratchWindow, after clipboardCount: Int) throws -> Int {
    attempted += 1
    try verifyFront(window, count: clipboardCount)
    let targetApp = AXUIElementCreateApplication(window.pid)
    _ = AXUIElementSetMessagingTimeout(targetApp, 0.15)
    guard let field: AXUIElement = accessibilityAttribute(targetApp, kAXFocusedUIElementAttribute) else {
      throw TrialError("Could not identify the scratch input field")
    }
    scratchFocus = (targetApp, field)
    defer { scratchFocus = nil }
    let before = try targetCount(window)
    let seeded = try seedFixture(after: clipboardCount)
    pause(1.5)  // Let Orbit capture the synthetic fixture.
    let panels = onScreenWindows(orbit.processIdentifier, layer: Int(CGWindowLevelForKey(.statusWindow)))
    try verifyFront(window, count: seeded)
    let hotkey = try configuredOrbitHotkey()
    try key(hotkey.carbonKeyCode, flags: hotkey.flags)
    pause(0.35)

    guard onScreenWindows(orbit.processIdentifier, layer: Int(CGWindowLevelForKey(.statusWindow))) != panels else {
      throw TrialError("Orbit did not open its keyboard panels")
    }
    postedPastes = 0
    vetoed = false
    expectedPasteCount = mode == .copyOnly ? nil : seeded + 1
    defer { expectedPasteCount = nil }
    try verifyFront(window, count: seeded)
    guard let eventTap, CGEvent.tapIsEnabled(tap: eventTap) else {
      throw TrialError("Accessibility event guard stopped")
    }
    // Direct Return to Orbit. A key-window change cannot redirect it into the user's app.
    try key(kVK_Return, flags: mode.flags, to: orbit.processIdentifier)
    pause(0.65)
    try verifyFront(window, count: seeded + 1)

    let types = (board.types ?? []).map(\.rawValue)
    let shapeMatches = matchesPasteTrialTypes(types, plain: mode == .plain)
    let expectedPastes = mode == .copyOnly ? 0 : 1
    let expected = before + expectedPastes * token.utf8.count
    let actual = try targetCount(window)
    try verifyFront(window, count: seeded + 1)
    let pass = !vetoed && postedPastes == expectedPastes && shapeMatches && actual == expected
    try writeLog("| \(attempted) | \(window.target.rawValue) | \(mode.rawValue) | \(expected) | \(actual) | \(postedPastes) | \(pass ? "pass" : "FAIL") |")
    guard pass else { throw TrialError("Trial did not match the expected input count, pasteboard shape, or event count") }
    passed += 1
    return seeded + 1
  }

  func run(commit: String) throws {
    let installed = orbit.bundleURL.flatMap(Bundle.init(url:))
    let version = installed?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    try writeLog("- Orbit \(version), runner revision \(commit)")
    try writeLog("- Planned trials \(planned)")
    try writeLog("")
    try writeLog("| # | App | Mode | Expected input size | Actual input size | Orbit paste keydowns | Result |")
    try writeLog("|---|---|---|---|---|---|---|")
    try installPasteGuard()
    var clipboardCount = board.changeCount
    for target in Target.allCases {
      try createWindow(target)
      guard let window else { throw TrialError("Missing scratch window") }
      for _ in 0..<countPerApp { clipboardCount = try runTrial(.normal, in: window, after: clipboardCount) }
      if target == .textEdit {
        clipboardCount = try runTrial(.plain, in: window, after: clipboardCount)
        clipboardCount = try runTrial(.copyOnly, in: window, after: clipboardCount)
      }
      try cleanUp()
    }
  }
}

nonisolated(unsafe) var interrupted = false

/// Off until the trials drive the test copy that scripts/prepare_test_copy.py makes. Turn it on only with that change.
let usesTestCopy = false

@MainActor
func pause(_ seconds: TimeInterval) {
  RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@MainActor
func runTrials() -> Int32 {
  guard usesTestCopy else {
    let refusal = "Refused: this check still uses your installed Orbit and its real history, so it stays off until it is moved to the test copy.\n"
    FileHandle.standardError.write(Data(refusal.utf8))
    return 2
  }
  let args = CommandLine.arguments
  let base = FileManager.default.homeDirectoryForCurrentUser.path + "/Projects/orbit-work/builds/"
  guard let runner = canonicalPath(args[0]), runner.hasPrefix(base + "paste-trials-") else { return 2 }
  let folder = URL(fileURLWithPath: runner).deletingLastPathComponent()
  let work = folder.deletingLastPathComponent().deletingLastPathComponent()
  // paste-trials.sh makes this folder with mktemp -d ".../tmp/orbit-paste-scratch.XXXXXXXX".
  let scratchName = folder.lastPathComponent, scratchPrefix = "orbit-paste-scratch."
  guard scratchName.hasPrefix(scratchPrefix), scratchName.count == scratchPrefix.count + 8,
        scratchName.dropFirst(scratchPrefix.count).allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }),
        folder.deletingLastPathComponent().lastPathComponent == "tmp",
        work.deletingLastPathComponent().path + "/" == base else { return 2 }
  if args.count == 3, args[1] == "--terminal-receiver", canonicalPath(args[2]) == folder.path {
    do { try receiveTerminalInput(in: folder); return 0 }
    catch { return 1 }
  }
  guard args.count == 6, args[1] == "--owner-run", canonicalPath(args[3]) == folder.path,
        canonicalPath(args[4]) == work.appendingPathComponent("paste-trials.md").path else { return 2 }
  FileHandle.standardError.write(Data("Live clipboard writes and scratch TextEdit, Safari and Terminal windows.\n".utf8))
  guard let count = Int(args[2]), (1...9999).contains(count),
        let log = FileHandle(forWritingAtPath: args[4]) else { return 2 }
  defer { try? log.close() }
  _ = try? log.seekToEnd()
  for name in [SIGINT, SIGTERM, SIGHUP] { signal(name) { _ in interrupted = true } }

  guard AXIsProcessTrusted(), CGPreflightListenEventAccess(), CGPreflightPostEventAccess(),
        let orbit = NSRunningApplication.runningApplications(withBundleIdentifier: "com.sunnybagal.orbit")
          .first(where: { $0.bundleURL?.path == "/Applications/Orbit.app" }) else {
    let message = "Abort: installed Orbit and existing Accessibility/event access are required.\n"
    try? log.write(contentsOf: Data(message.utf8))
    return 1
  }

  let trials = Trials(countPerApp: count, scratch: folder, log: log, orbit: orbit)
  var runOK = true
  do {
    try trials.run(commit: args[5])
  } catch {
    runOK = false
    try? trials.writeLog("\nAbort: \((error as? TrialError)?.reason ?? "runner I/O failed").")
  }
  var cleanupOK = true
  do { try trials.cleanUp() }
  catch {
    cleanupOK = false
    try? trials.writeLog("\nAbort: scratch window cleanup could not be confirmed.")
  }
  if let tap = trials.eventTap { CFMachPortInvalidate(tap) }
  let summary = "Result: \(trials.passed)/\(trials.planned) passed (\(trials.attempted) started)."
  do { try trials.writeLog("\n**\(summary)**") }
  catch { return 1 }
  print(summary)
  return runOK && cleanupOK && !interrupted && trials.passed == trials.planned ? 0 : 1
}

@main
struct PasteTrialRunner {
  @MainActor
  static func main() {
    exit(runTrials())
  }
}
