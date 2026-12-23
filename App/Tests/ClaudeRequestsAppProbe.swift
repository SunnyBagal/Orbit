import AppKit
import os

/// Claude Code's permission requests: one card, one helper, one answer, and every case where there must be none.
/// The helper runs in this process, on pipes. Made-up commands, this run's own folder, no Claude Code.
@main @MainActor
enum ClaudeRequestsAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }

  final class Box<Value: Sendable>: Sendable {
    private let held: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { held = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { get { held.withLock { $0 } } set { held.withLock { $0 = newValue } } }
  }

  /// One helper as Claude Code would start it. Nil output while it still waits.
  final class Helper: Sendable {
    let output = Box<String?>(nil), input = Box<Int32>(-1)
    init(_ text: String, _ folder: String, isApp: Bool = true) {
      var into: [Int32] = [0, 0], out: [Int32] = [0, 0]
      pipe(&into); pipe(&out)
      let bytes = Array(text.utf8)
      let (from, to, said, end) = (into[0], out[1], out[0], into[1]), output = output
      Thread.detachNewThread { _ = write(end, bytes, bytes.count); close(end) }
      Thread.detachNewThread {
        ClaudeHelper.run(arguments: ["agents-helper", "orbit-hook"], folder: folder, input: from, output: to,
                         started: { UInt64(Date().timeIntervalSince1970 * 1_000_000) }, isApp: { _ in isApp })
        close(to); close(from)
        let words = FileHandle(fileDescriptor: said, closeOnDealloc: true).readDataToEndOfFile()
        output.value = String(decoding: words, as: UTF8.self)
      }
    }
    var ended: Bool { output.value != nil }
  }

  static func folder(_ name: String) -> String {
    mkdir(name, 0o700)
    return name
  }
  static func wait(_ seconds: TimeInterval = 5, _ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    return done()
  }
  static func settle(_ seconds: TimeInterval = 0.1) { _ = wait(seconds) { false } }

  @MainActor final class Hub { weak var hub: OrbitWorkspace? }

  /// An app with only Claude Code in it.
  @MainActor final class App {
    let folder: String, hub: OrbitWorkspace, defaults: UserDefaults, name: String
    let version = Box<String?>("2.1.355"), trusted = Box(true), locked = Box(false), wakes = Box(0)
    var changes = 0
    var live: any AgentLiveSource { hub.live! }
    var card: AgentRequest? { live.requests.first }
    private var adapter: ClaudeAdapter?

    init(_ name: String, polls: Bool = true) {
      folder = ClaudeRequestsAppProbe.folder(name)
      self.name = "orbit-claude-requests-" + UUID().uuidString
      defaults = UserDefaults(suiteName: self.name)!
      let own = Hub()
      let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { [folder, version, trusted, wakes] projects in
        [ClaudeAdapter(projects: projects, wake: { wakes.value += 1; Task { @MainActor in own.hub?.ask(only: .claude) } }, folder: folder,
                       isHelper: { _ in trusted.value }, version: { _ in version.value })]
      }, usage: nil)
      self.hub = hub
      own.hub = hub
      hub.connect(defaults: defaults)
      hub.startDiscovery(pageOpen: { false }, paused: { [locked] in locked.value })
      hub.onLive = { [weak self] in self?.changes += 1 }
      hub.pollDiscovery(idle: false)
      _ = ClaudeRequestsAppProbe.wait { access(ClaudeChannel.requests(in: folder), F_OK) == 0 }
    }
    func poll() { for _ in 0..<2 { hub.pollDiscovery(idle: false); settle(0.05) } } // twice, as one can meet a look that's under way
    func note(_ event: ClaudeEvent, _ session: String = "one", _ edit: (inout ClaudeMessage) -> Void = { _ in }) {
      var message = ClaudeMessage(event: event, session: session, at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
      edit(&message)
      let fd = ChatChannel.open(ClaudeChannel.notes(in: folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
      send(fd, message.bytes, message.bytes.count, 0)
      close(fd)
      poll()
    }
    func ask(_ text: String) -> (Helper, AgentRequest?) {
      let before = Set(live.requests.map(\.id)), helper = Helper(text, folder)
      _ = ClaudeRequestsAppProbe.wait(2) { live.requests.contains { !before.contains($0.id) } || helper.ended }
      return (helper, live.requests.first { !before.contains($0.id) })
    }
    /// A request of its own process, straight on the socket: this probe has only one parent for its helpers.
    func dial(_ message: ClaudeMessage) -> Int32 {
      let fd = ChatChannel.open(ClaudeChannel.requests(in: folder), with: { connect($0, $1, $2) })!
      let frame = withUnsafeBytes(of: UInt32(message.bytes.count).littleEndian, Array.init) + message.bytes
      send(fd, frame, frame.count, 0)
      settle()
      return fd
    }
    func stop() { hub.stopDiscovery() }
  }

  static func request(_ tool: String = "Bash", _ input: String = #""command":"npm run build","description":"Builds it""#, _ rest: String = "", session: String = "one") -> String {
    #"{"session_id":"\#(session)","cwd":"/Users/x/storefront","permission_mode":"default","hook_event_name":"PermissionRequest","tool_name":"\#(tool)","tool_input":{\#(input)}\#(rest)}"#
  }
  static func rule(_ content: String = #""ruleContent":"npm run build""#, tool: String = "Bash", type: String = "addRules", behavior: String = "allow", place: String = "localSettings", more: String = "") -> String {
    #"{"type":"\#(type)","rules":[{"toolName":"\#(tool)"\#(content.isEmpty ? "" : ",")\#(content)}],"behavior":"\#(behavior)","destination":"\#(place)"\#(more)}"#
  }
  static func suggests(_ entries: String...) -> String { #","permission_suggestions":["# + entries.joined(separator: ",") + "]" }

  static func decision(_ helper: Helper) -> [String: Any]? {
    guard let text = helper.output.value, let all = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
          let inner = all["hookSpecificOutput"] as? [String: Any], inner["hookEventName"] as? String == "PermissionRequest", all.count == 1 else { return nil }
    return inner["decision"] as? [String: Any]
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    setenv("CLAUDE_CODE_SESSION_ATTENDED", "1", 1)
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    for (name, part) in [("answers", answers), ("open only", openOnly), ("always", always), ("the end of a card", ends), ("two at once", two),
                         ("late and doubled", late), ("wrong callers", strangers), ("away", away), ("privacy", privacy)] as [(String, () throws -> Void)] {
      let before = (passed, failures)
      try part()
      print("PART \(name): \(passed - before.0) passed, \(failures - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS one card, one helper, one answer")
  }

  static func answers() {
    let app = App("answers")
    defer { app.stop() }
    let (helper, card) = app.ask(request())
    check(card?.kind == .command && card?.tool == "Bash" && card?.body == "npm run build" && card?.note == "Builds it" && card?.project == "storefront" && card?.provider == "Claude", "the card says what is asked")
    check(card?.answers == [.deny, .allow] && card?.always == nil, "yes and no, and no Always without a rule")
    check(card.map { app.hub.detected[$0.session]?.state.value == .waiting } == true && app.changes == 1, "it belongs to a row that needs you")
    check(!helper.ended && abs(card!.asked.timeIntervalSinceNow) < 5, "its helper waits, and the clock starts at the request")
    check(app.live.answer(card!.id, .allow), "Allow is sent")
    check(wait { helper.ended } && decision(helper)?["behavior"] as? String == "allow" && decision(helper)?.count == 1, "as a plain allow that changes nothing")
    check(app.live.requests.isEmpty && !app.live.answer(card!.id, .allow) && !app.live.answer(card!.id, .deny), "one answer each")
    app.poll()
    check(app.hub.detected[card!.session].map { $0.state.value == .working && $0.state.estimated } == true, "sent isn't proof, so the state is only likely")
    let (second, next) = app.ask(request("Edit", #""file_path":"/Users/x/storefront/Pay.tsx","old_string":"a","new_string":"b","replace_all":false"#))
    check(next?.kind == .edit && next?.body == "/Users/x/storefront/Pay.tsx" && next?.answers == [.deny, .allow] && next?.id != card?.id, "an edit names its file")
    check(app.live.answer(next!.id, .deny) && wait { second.ended } && decision(second)?["behavior"] as? String == "deny" && decision(second)?["message"] is String && decision(second)?.count == 2, "Deny is sent, and doesn't stop Claude")
  }

  static func openOnly() {
    let app = App("open")
    defer { app.stop() }
    func none(_ text: String, _ what: String) {
      let (helper, card) = app.ask(text)
      check(card != nil && card!.answers.isEmpty && card!.always == nil, "\(what): Open only")
      check(card.map { !app.live.answer($0.id, .allow) && !app.live.answer($0.id, .deny) && !app.live.answer($0.id, .always) } == true && !helper.ended, "\(what): nothing can be sent")
      app.note(.toolDone)
      check(wait { helper.ended } && helper.output.value == "", "\(what): no answer")
    }
    func command(_ text: String) -> String { request("Bash", #""command":"\#(text)""#) }
    none(command("ls \\u202Egnp.x"), "a character that turns the text around")
    none(command("ls\\u200B"), "one that can't be seen")
    none(command("ls \\u001b[8m"), "a terminal code")
    none(command("ls\\u00a0-l"), "a space that isn't one")
    none(command("ls\\r rm"), "a return without a line")
    none(command("ls" + String(repeating: "\\n", count: 80) + "rm x"), "a part pushed out of sight")
    none(command("ls" + String(repeating: " ", count: 200) + "; rm x"), "a part pushed aside")
    none(command(String(repeating: "a", count: 5000)), "a very long command")
    none(command(String(repeating: "a", count: 9000)), "a cut command")
    none(command(""), "an empty command")
    none(request("Bash", #""command":"ls","dangerouslyDisableSandbox":true"#), "a command outside the sandbox")
    none(request("Bash", #""command":"ls","new_field":1"#), "a value Orbit doesn't know")
    none(request("Bash", #""command":7"#), "a command that isn't text")
    none(request("AskUserQuestion", #""questions":[]"#), "a question")
    none(request("ExitPlanMode", #""plan":"x""#), "a plan")
    none(request("WebFetch", #""url":"https://example.com""#), "a tool the card can't show")
    none(request("mcp__a__b", #""command":"ls""#), "a tool with a familiar field")
    none(request("Write", #""file_path":"/a/\u202Eb","content":"x""#), "a hidden character in a file's name")
    let (_, shown) = app.ask(command("ls \\u202Ex"))
    check(shown?.body == "ls ⟨U+202E⟩x", "a hidden character is shown by its number")
    app.note(.toolDone)
    for version in ["2.1.354", "2.1.3555", "2.2.0", "", nil] {
      app.version.value = version
      none(request(), "version \(version ?? "unknown")")
    }
    app.version.value = "2.1.356"
    let (fine, card) = app.ask(request("Bash", #""command":"ls","dangerouslyDisableSandbox":false,"timeout":5,"run_in_background":true"#))
    check(card?.answers == [.deny, .allow], "2.1.356 and harmless values are fine")
    app.locked.value = true
    check(!app.live.answer(card!.id, .allow) && !fine.ended, "a locked screen answers nothing")
    app.locked.value = false
    check(app.live.answer(card!.id, .allow) && wait { fine.ended }, "after unlocking it can")
  }

  static func always() {
    let app = App("always")
    defer { app.stop() }
    let (helper, card) = app.ask(request("Bash", #""command":"npm run build""#, suggests(rule())))
    check(card?.answers == [.deny, .always, .allow] && card?.always == "Bash(npm run build), in this project, for you", "Always names the exact rule and its place")
    check(app.live.answer(card!.id, .always) && wait { helper.ended }, "Always is sent")
    let sent = (decision(helper)?["updatedPermissions"] as? [[String: Any]]) ?? [], rules = sent.first?["rules"] as? [[String: String]]
    check(sent.count == 1 && rules == [["toolName": "Bash", "ruleContent": "npm run build"]] && sent[0]["type"] as? String == "addRules" && sent[0]["behavior"] as? String == "allow" && sent[0]["destination"] as? String == "localSettings" && sent[0].count == 4, "with only the rule that came in")
    let (quoted, tricky) = app.ask(request("Bash", #""command":"echo \"a\\b\"""#, suggests(rule(#""ruleContent":"echo \"a\\b\"""#, place: "session"))))
    check(tricky?.always == #"Bash(echo "a\b"), for this session"# && app.live.answer(tricky!.id, .always) && wait { quoted.ended }
      && ((decision(quoted)?["updatedPermissions"] as? [[String: Any]])?.first?["rules"] as? [[String: String]])?.first?["ruleContent"] == #"echo "a\b""#, "quotes and backslashes survive")
    func without(_ rest: String, _ what: String) {
      let (helper, card) = app.ask(request("Bash", #""command":"npm run build""#, rest))
      check(card?.answers == [.deny, .allow] && card?.always == nil && !app.live.answer(card!.id, .always) && !helper.ended, "\(what): no Always")
      _ = app.live.answer(card!.id, .deny)
      _ = wait { helper.ended }
    }
    without("", "no suggestion")
    without(suggests(), "an empty one")
    without(suggests(rule(), rule(#""ruleContent":"ls""#)), "two rules")
    without(suggests(rule("")), "a rule for the whole tool")
    without(suggests(rule(behavior: "deny")), "a deny rule")
    without(suggests(rule(place: "elsewhere")), "an unknown place")
    without(suggests(rule(tool: "Read")), "another tool's rule")
    without(suggests(rule(#""ruleContent":"a\u202Eb""#)), "a hidden character")
    without(suggests(rule(more: #","extra":1"#)), "an unknown field")
    without(suggests(rule(type: "replaceRules")), "a replacement")
    without(suggests(#"{"type":"setMode","mode":"acceptEdits","destination":"session"}"#), "a mode")
    without(#","permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"a"},{"toolName":"Bash","ruleContent":"b"}],"behavior":"allow","destination":"session"}]"#, "one entry with two rules")
    let (last, mixed) = app.ask(request("Bash", #""command":"npm run build""#, suggests(#"{"type":"setMode","mode":"acceptEdits","destination":"session"}"#, rule())))
    check(mixed?.answers.contains(.always) == true && app.live.answer(mixed!.id, .always) && wait { last.ended } && !(last.output.value ?? "").contains("setMode"), "a mode beside it is never sent back")
  }

  static func ends() {
    let app = App("ends")
    defer { app.stop() }
    for (event, what) in [(ClaudeEvent.toolDone, "the tool ran"), (.tool, "another tool"), (.prompt, "a new prompt"), (.turnDone, "the turn's end"), (.interrupted, "Escape"), (.turnFailed, "an error")] {
      let (helper, card) = app.ask(request())
      check(card != nil, "a card before \(what)")
      app.note(event)
      check(app.live.requests.isEmpty && wait { helper.ended } && helper.output.value == "", "\(what) ends the card, with no answer")
      check(!app.live.answer(card!.id, .allow), "and it can't be answered after")
    }
    let (held, card) = app.ask(request())
    app.note(.waits)
    app.note(.status)
    app.note(.tool) { $0.agent = "a1" }
    app.note(.prompt) { $0.at -= 60_000_000 }
    app.note(.prompt, "elsewhere") { $0.pid = 1 }
    check(app.live.requests.map(\.id) == [card!.id] && !held.ended, "a reminder, a number, a subagent, an older note and another session don't")
    // Answered in the terminal, and Orbit hasn't looked yet: the click itself looks first.
    var message = ClaudeMessage(event: .toolDone, session: "one", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
    message.use = "t"
    let fd = ChatChannel.open(ClaudeChannel.notes(in: app.folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
    send(fd, message.bytes, message.bytes.count, 0)
    close(fd)
    check(!app.live.answer(card!.id, .allow) && app.live.requests.isEmpty && wait { held.ended } && held.output.value == "", "a click just after an answer in the terminal sends nothing")

    // The helper ends first, as when Claude Code stops it.
    var ask = message
    (ask.event, ask.tool, ask.body, ask.use) = (.asks, "Bash", "ls", nil)
    ask.at = UInt64(Date().timeIntervalSince1970 * 1_000_000)
    let line = app.dial(ask)
    check(app.live.requests.count == 1, "a card for the next request")
    let gone = app.card?.id
    close(line)
    check(wait { app.live.requests.isEmpty } && !app.live.answer(gone!, .allow), "its helper's end ends it")

    let (last, _) = app.ask(request())
    app.note(.ended)
    check(app.live.requests.isEmpty && wait { last.ended } && last.output.value == "", "the session's end too")
    let (switched, before) = app.ask(request(session: "fresh"))
    check(before != nil, "a card before switching off")
    app.hub.showsRunningAgents = false
    check(app.live.requests.isEmpty && wait { switched.ended } && switched.output.value == "" && !app.live.answer(before!.id, .allow), "and switching agents off")
  }

  static func two() {
    let app = App("two")
    defer { app.stop() }
    let (first, one) = app.ask(request())
    let (second, other) = app.ask(request())
    check(one != nil && other != nil && one!.id != other!.id && app.live.requests.map(\.id) == [one!.id, other!.id], "two the same are two cards, oldest first")
    check(app.live.requests.allSatisfy { $0.answers.isEmpty } && !app.live.answer(one!.id, .allow) && !app.live.answer(other!.id, .deny), "both Open only")
    app.note(.toolDone)
    check(app.live.requests.isEmpty && wait { first.ended && second.ended } && first.output.value == "" && second.output.value == "", "and neither answered")
    let (third, card) = app.ask(request())
    check(card?.answers == [.deny, .allow], "the next one is alone again")
    app.note(.waits) { $0.agent = "a1" }
    check(app.live.requests.first?.answers.isEmpty == true && !app.live.answer(card!.id, .allow), "a subagent's prompt beside it: Open only")
    app.note(.toolDone) { $0.agent = "a1" }
    check(app.live.requests.first?.answers.isEmpty == true, "and it stays that way")
    app.note(.turnDone)
    _ = wait { third.ended }

    // Two sessions, each its own process.
    var a = ClaudeMessage(event: .asks, session: "s1", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
    (a.tool, a.body) = ("Bash", "ls one")
    var b = a
    (b.session, b.pid, b.birth, b.body) = ("s2", getpid(), ClaudeHelper.birth(getpid())!, "ls two")
    let x = app.dial(a), y = app.dial(b)
    let cards = app.live.requests
    check(cards.count == 2 && cards.allSatisfy { $0.answers == [.deny, .allow] } && Set(cards.map(\.session)).count == 2, "two sessions at once can each be answered")
    var got = [UInt8](repeating: 0, count: 4)
    check(app.live.answer(cards.first { $0.body == "ls two" }!.id, .deny) && read(y, &got, 4) == 1 && got[0] == ClaudeAnswer.deny.rawValue, "the answer goes to its own")
    check(read(x, &got, 4) == -1 && errno == EAGAIN && app.live.requests.map(\.body) == ["ls one"], "and only there")
    close(x); close(y)
  }

  static func late() {
    // The app's side is made up here: it answers twice, wrongly, or not at all.
    func run(_ reply: [UInt8]?) -> Helper {
      let folder = folder("late-" + UUID().uuidString.prefix(4)), notes = ClaudeDoor(folder, ClaudeChannel.notes(in: folder), SOCK_DGRAM, room: 1 << 16)!
      let door = ClaudeDoor(folder, ClaudeChannel.requests(in: folder), SOCK_STREAM, room: 0)!
      let helper = Helper(request(), folder)
      var fd: Int32 = -1
      _ = wait { if fd < 0 { fd = accept(door.fd, nil, nil) }; return fd >= 0 }
      settle(0.03)
      if let reply { send(fd, reply, reply.count, 0) }
      close(fd)
      _ = wait { helper.ended }
      notes.close(); door.close()
      return helper
    }
    check(decision(run([3]))?["behavior"] as? String == "allow", "one good answer")
    check(run([3, 3]).output.value == "", "a doubled answer is none")
    check(run([3, 1]).output.value == "", "nor is yes and no")
    check(run([0]).output.value == "" && run([9]).output.value == "" && run([255]).output.value == "", "nor an unknown one")
    check(run([2]).output.value == "", "nor Always without a rule")
    check(run(nil).output.value == "", "nor a closed line, as when Orbit quits or crashes")
    let slow = App("slow")
    defer { slow.stop() }
    let (helper, _) = slow.ask(request())
    settle(0.6)
    check(!helper.ended, "a slow Orbit gives no answer by itself")
  }

  static func strangers() {
    let app = App("strangers")
    defer { app.stop() }
    let fooled = Helper(request(), app.folder, isApp: false)
    check(wait { fooled.ended } && fooled.output.value == "", "a helper that doesn't know the app asks nothing")
    settle()
    check(app.live.requests.isEmpty, "and shows no card")
    app.trusted.value = false
    let (stranger, card) = app.ask(request())
    check(card == nil && wait { stranger.ended } && stranger.output.value == "", "a caller Orbit doesn't know gets no card")
    app.trusted.value = true
    func send(_ bytes: [UInt8]) -> Int32 {
      let fd = ChatChannel.open(ClaudeChannel.requests(in: app.folder), with: { connect($0, $1, $2) })!
      Darwin.send(fd, bytes, bytes.count, 0)
      settle(0.05)
      return fd
    }
    func isShut(_ fd: Int32) -> Bool {
      var room = [UInt8](repeating: 0, count: 4)
      return wait(1) { read(fd, &room, 4) == 0 }
    }
    var good = ClaudeMessage(event: .asks, session: "one", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
    (good.tool, good.body) = ("Bash", "ls")
    let frame = withUnsafeBytes(of: UInt32(good.bytes.count).littleEndian, Array.init) + good.bytes
    for (bytes, what) in [([0, 0, 0, 0], "no length"), ([255, 255, 255, 255], "a huge one"), ([4, 0, 0, 0, 1, 2, 3, 4], "nonsense"), (frame + [0], "more than one message"), (frame + frame, "two requests")] as [([UInt8], String)] {
      let fd = send(bytes)
      check(isShut(fd) && app.live.requests.isEmpty, "\(what) is shut out")
      close(fd)
    }
    var other = good
    other.event = .prompt
    other.tool = nil
    let wrong = send(withUnsafeBytes(of: UInt32(other.bytes.count).littleEndian, Array.init) + other.bytes)
    check(isShut(wrong), "an ordinary event doesn't come this way")
    close(wrong)
    var stale = good
    stale.at -= 5_000_000
    app.note(.prompt)
    let behind = app.dial(stale)
    check(app.live.requests.isEmpty && isShut(behind), "a request older than the session's last event shows nothing")
    close(behind)
    let half = send(Array(frame.prefix(20)))
    check(app.live.requests.isEmpty && !isShut(half), "half a request waits, unseen")
    var idle: [Int32] = [half]
    for _ in 0..<(ClaudeAdapter.requestLimit + 8) { idle.append(send([9])) }
    let (helper, real) = app.ask(request())
    check(real != nil && app.live.answer(real!.id, .allow) && wait { helper.ended }, "and any number of them can't crowd out a real one")
    idle.forEach { close($0) }
    // The same lane never lets a note in, nor the notes a request.
    let fd = ChatChannel.open(ClaudeChannel.notes(in: app.folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!
    Darwin.send(fd, good.bytes, good.bytes.count, 0)
    close(fd)
    app.poll()
    check(app.live.requests.isEmpty, "a request left as a note is no request")
  }

  static func away() {
    let app = App("quit")
    let (helper, card) = app.ask(request())
    check(card != nil, "a card before Orbit quits")
    app.stop()
    check(wait { helper.ended } && helper.output.value == "" && app.live.requests.isEmpty, "quitting leaves the prompt to Claude Code")
    let after = Helper(request(), app.folder)
    check(wait { after.ended } && after.output.value == "", "with Orbit away the helper just ends")
    let empty = Helper(request(), "/nowhere")
    check(wait { empty.ended } && empty.output.value == "", "also when Orbit never ran")
  }

  static func privacy() {
    let app = App("privacy")
    defer { app.stop() }
    app.hub.update { $0.shake = .firm }
    let saved = app.defaults.data(forKey: "OrbitWorkspace.v1")
    let (helper, card) = app.ask(request("Bash", #""command":"secret-command --now""#))
    check(card?.body == "secret-command --now", "the card has it")
    check(app.defaults.data(forKey: "OrbitWorkspace.v1") == saved, "the saved record hasn't")
    app.hub.update { $0.shake = .gentle }
    let whole = "\(app.defaults.persistentDomain(forName: app.name) ?? [:])", record = String(decoding: app.defaults.data(forKey: "OrbitWorkspace.v1") ?? Data(), as: UTF8.self)
    check(!whole.contains("secret-") && !record.contains("secret-") && !record.isEmpty, "not even while the card is open")
    let files = (FileManager.default.enumerator(atPath: app.folder)?.allObjects as? [String]) ?? []
    check(Set(files) == ["notes.sock", "ask.sock"], "and no file holds it: \(files.count) in the folder")
    app.hub.showsAgentProjects = false
    app.poll()
    app.note(.waits)
    check(app.card != nil && app.card?.project == nil, "with folder names off the card has none")
    _ = app.live.answer(card!.id, .deny)
    _ = wait { helper.ended }
  }
}
