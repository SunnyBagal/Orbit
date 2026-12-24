import AppKit
import os

/// What a command's card says about the background, who can open the files Connect writes, and how much one check reads.
/// Made-up requests, folders and sockets of this run only. No Claude Code runs here.
@main @MainActor
enum ClaudeCareAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }
  static func wait(_ seconds: TimeInterval = 5, _ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    return done()
  }
  static func get<T: Sendable>(_ value: @escaping @Sendable () async -> T) -> T {
    var result: T?
    Task { @MainActor in result = await value() }
    _ = wait { result != nil }
    return result!
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    background()
    try rights()
    flood() // last: before the limit it never came back
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS background commands are named, the files are private, and one check has an end")
  }

  // MARK: The card

  static func adapter(_ folder: String) -> ClaudeAdapter {
    mkdir(folder, 0o700)
    let adapter = ClaudeAdapter(projects: { true }, wake: {}, folder: folder, isHelper: { _ in true }, version: { _ in "2.1.355" }, alive: { _ in true })
    _ = get { await adapter.changes() }
    return adapter
  }

  static func background() {
    let adapter = adapter("card")
    defer { get { await adapter.close() } }
    let project = String(cString: realpath(".", nil)!) + "/shop"
    mkdir(project, 0o700); mkdir(project + "/src", 0o700)
    func card(_ input: String, cwd: String? = nil) -> AgentAsk? {
      let text = #"{"session_id":"one","cwd":"\#(cwd ?? project)","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{\#(input)}}"#
      guard let message = try? ClaudeInput.hook(ClaudeInput(Array(text.utf8)), at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: 501, birth: 10, project: project),
            let fd = ChatChannel.open(ClaudeChannel.requests(in: "card"), with: { connect($0, $1, $2) }) else { return nil }
      let frame = withUnsafeBytes(of: UInt32(message.bytes.count).littleEndian, Array.init) + message.bytes
      send(fd, frame, frame.count, 0)
      var found: AgentAsk?
      _ = wait(2) { found = get { await adapter.news(commands: false) }?.asks.first ?? found; return found != nil }
      close(fd)
      _ = wait(2) { get { await adapter.news(commands: false) }?.asks.isEmpty == true }
      return found
    }
    let run = #""command":"npm start","description":"Starts it""#
    let plain = card(run)
    check(plain?.place == nil && plain?.answers == [.deny, .allow], "an ordinary command says nothing more")
    let still = card(run + #","run_in_background":true"#)
    check(still?.place == "Runs in the background." && still?.answers == [.deny, .allow], "one that stays says so, beside Allow: \(still?.place ?? "nothing")")
    check(still?.note == "Claude says: “Starts it”", "in Orbit's words, apart from the agent's")
    let first = card(#""run_in_background" : true , "# + run)
    check(first?.place == "Runs in the background.", "wherever it stands in the request")
    let no = card(run + #","run_in_background":false,"timeout":600000"#)
    check(no?.place == nil && no?.answers == [.deny, .allow], "false means an ordinary one")
    let inside = card(run + #","run_in_background":true"#, cwd: project + "/src")
    check(inside?.place == "Runs in “src”. Runs in the background.", "after the folder: \(inside?.place ?? "nothing")")
    for odd in ["null", "1", #""yes""#, "{}"] {
      let odder = card(run + #","run_in_background":"# + odd)
      check(odder != nil && odder?.answers == [], "\(odd) isn't known, so there is no Allow")
    }
  }

  // MARK: The files

  static func rights() throws {
    let manager = FileManager.default
    func mode(_ url: URL) -> Int? { (try? manager.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int }
    func new() -> ClaudeConnect { ClaudeConnect(defaults: UserDefaults(suiteName: "orbit-claude-care-" + UUID().uuidString)!, helper: "/Applications/Orbit.app/Contents/MacOS/agents-helper") }
    func made(_ name: String, _ text: String, _ rights: mode_t) throws -> URL {
      let folder = URL(fileURLWithPath: manager.currentDirectoryPath + "/" + name, isDirectory: true)
      try manager.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data(text.utf8).write(to: folder.appendingPathComponent("settings.json"))
      chmod(folder.appendingPathComponent("settings.json").path, rights)
      return folder
    }
    for rights in [0o644, 0o640, 0o666, 0o600, 0o700] as [mode_t] {
      let folder = try made("open-\(rights)", #"{"env":{"KEY":"made up"}}"#, rights), connect = new()
      let file = folder.appendingPathComponent("settings.json"), copy = folder.appendingPathComponent("settings.json.before-orbit")
      let owner = try manager.attributesOfItem(atPath: file.path)
      func isOwners() -> Bool {
        let now = try? manager.attributesOfItem(atPath: file.path)
        return [.ownerAccountID, .groupOwnerAccountID].allSatisfy { now?[$0] as? Int == owner[$0] as? Int }
      }
      let change = try connect.change(folder, connect: true)
      check(change.counts && mode(file) == Int(rights), "looking changes no rights")
      try connect.apply(change)
      check(mode(copy) == 0o600, "\(String(rights, radix: 8)): the copy is the person's only, not \(String(mode(copy) ?? 0, radix: 8))")
      check(mode(file) == Int(rights & 0o700), "\(String(rights, radix: 8)): so is the file with the secret, not \(String(mode(file) ?? 0, radix: 8))")
      check(isOwners(), "its owner and group are the same")
      try connect.apply(connect.change(folder, connect: false))
      check(mode(file) == Int(rights & 0o700) && (try? String(contentsOf: file, encoding: .utf8)) == #"{"env":{"KEY":"made up"}}"#, "Disconnect opens nothing")
      check(isOwners(), "and changes no owner")
    }
    // The person's telemetry goes elsewhere: Orbit puts no secret in, so the file's own rights stay.
    let folder = try made("theirs", #"{"env":{"OTEL_LOGS_EXPORTER":"none"}}"#, 0o644), connect = new()
    let change = try connect.change(folder, connect: true)
    try connect.apply(change)
    check(!change.counts && mode(folder.appendingPathComponent("settings.json")) == 0o644, "without the secret the file stays as open as it was")
    check(mode(folder.appendingPathComponent("settings.json.before-orbit")) == 0o600, "and the copy is still the person's only")
  }

  // MARK: The notes

  /// Four senders that never pause. One check still ends, and what it leaves comes with the next.
  static func flood() {
    let adapter = adapter("notes"), stop = OSAllocatedUnfairLock(initialState: false), sent = OSAllocatedUnfairLock(initialState: 0)
    func bytes(_ event: ClaudeEvent) -> [UInt8] { ClaudeMessage(event: event, session: "one", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: 501, birth: 10).bytes }
    func open() -> Int32 { ChatChannel.open(ClaudeChannel.notes(in: "notes"), type: SOCK_DGRAM, with: { connect($0, $1, $2) })! }
    let note = bytes(.prompt)
    for _ in 0..<4 {
      let fd = open()
      Thread.detachNewThread {
        var count = 0
        while !stop.withLock({ $0 }) { if send(fd, note, note.count, MSG_DONTWAIT) == note.count { count += 1 } }
        close(fd)
        let all = count
        sent.withLock { $0 += all }
      }
    }
    _ = wait(0.3) { false }
    let done = OSAllocatedUnfairLock(initialState: [Double]())
    Task.detached { for _ in 0..<5 {
      let start = DispatchTime.now().uptimeNanoseconds
      _ = await adapter.changes()
      done.withLock { $0.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
    } }
    let ended = wait(10) { done.withLock { $0.count } == 5 }
    let times = done.withLock { $0 }
    print("INFO checks during the flood took \(times.map { Int($0) }) ms")
    check(ended, "five checks end while notes keep coming")
    stop.withLock { $0 = true }
    guard ended else { return }
    _ = wait(0.3) { false }
    for _ in 0..<5 { _ = get { await adapter.changes() } }
    print("INFO \(sent.withLock { $0 }) notes were taken in")
    let fd = open(), last = bytes(.turnDone)
    check(send(fd, last, last.count, 0) == last.count, "there is room again")
    close(fd)
    _ = wait(2.1) { false } // the same state is told again after 2 seconds
    check(get { await adapter.changes() }.last?.state?.value == .yourTurn, "and the next word counts")
    get { await adapter.close() }
  }
}
