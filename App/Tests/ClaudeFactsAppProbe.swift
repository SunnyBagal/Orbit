import AppKit
import os

/// What Orbit learns from Claude Code's hooks and status line: reading them, each fact, each state, and what stays out.
/// Made-up events, sockets in this run's own folder and private suites only. No Claude Code runs here.
@main @MainActor
enum ClaudeFactsAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }

  // MARK: Fixtures

  final class Clock: Sendable {
    private let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_790_000_000))
    var date: Date { now.withLock { $0 } }
    func pass(_ seconds: TimeInterval) { now.withLock { $0 += seconds } }
  }
  final class Counter: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
  }
  final class Gone: Sendable {
    private let list = OSAllocatedUnfairLock(initialState: Set<pid_t>())
    func end(_ pid: pid_t) { list.withLock { _ = $0.insert(pid) } }
    func has(_ pid: pid_t) -> Bool { list.withLock { $0.contains(pid) } }
  }

  final class Requests: Sendable {
    private let list = OSAllocatedUnfairLock(initialState: [ClaudeTokens.Request]())
    func add(_ request: ClaudeTokens.Request) { list.withLock { $0.append(request) } }
    func take() -> [ClaudeTokens.Request] { list.withLock { all in defer { all = [] }; return all } }
  }

  static func folder(_ name: String) -> String {
    mkdir(name, 0o700)
    return name
  }

  /// An adapter on a folder of its own, with a way to leave it notes.
  @MainActor final class Desk {
    let clock = Clock(), wakes = Counter(), gone = Gone(), folder: String, adapter: ClaudeAdapter
    let requests = Requests(), looks = Counter() // the adapter reads its tokens once in every look
    init(_ name: String, projects: Bool = true) {
      folder = ClaudeFactsAppProbe.folder(name)
      adapter = ClaudeAdapter(projects: { projects }, wake: { [wakes] in wakes.add() }, tokens: { [requests, looks] in { _ in looks.add(); return requests.take() } }, folder: folder, isHelper: { _ in true },
                              version: { _ in "2.1.355" }, alive: { [gone] in !gone.has($0.pid) }, clock: { [clock] in clock.date })
      _ = get { [adapter] in await adapter.changes() }
    }
    func message(_ event: ClaudeEvent, _ session: String = "one", pid: Int32 = 501, _ edit: (inout ClaudeMessage) -> Void = { _ in }) -> ClaudeMessage {
      clock.pass(0.01)
      var message = ClaudeMessage(event: event, session: session, at: UInt64(clock.date.timeIntervalSince1970 * 1_000_000), pid: pid, birth: 1_789_990_000_000_000)
      edit(&message)
      return message
    }
    @discardableResult func leave(_ message: ClaudeMessage) -> Bool { ClaudeFactsAppProbe.leave(message.bytes, folder) }
    @discardableResult func say(_ event: ClaudeEvent, _ session: String = "one", pid: Int32 = 501, _ edit: (inout ClaudeMessage) -> Void = { _ in }) -> [AgentReport] {
      clock.pass(2) // the same state is told again after 2 seconds
      leave(message(event, session, pid: pid, edit))
      return changes()
    }
    func changes() -> [AgentReport] { get { [adapter] in await adapter.changes() } }
    func news(commands: Bool = true) -> AgentNews? { get { [adapter] in await adapter.news(commands: commands) } }
    func details(_ session: String = "one") -> AgentDetails? {
      _ = news()
      say(.agentDone, "nobody", pid: 999) // makes the next news come
      return news()?.details[ClaudeAdapter.key(session)]
    }
    func close() { _ = get { [adapter] in await adapter.close() } }
  }

  static func leave(_ bytes: [UInt8], _ folder: String) -> Bool {
    guard let fd = ChatChannel.open(ClaudeChannel.notes(in: folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) }) else { return false }
    defer { close(fd) }
    return send(fd, bytes, bytes.count, 0) == bytes.count
  }

  static func wait(_ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: 5)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005)) }
    return done()
  }
  static func get<T: Sendable>(_ value: @escaping @Sendable () async -> T) -> T {
    var result: T?
    Task { @MainActor in result = await value() }
    _ = wait { result != nil }
    return result!
  }

  static func hook(_ text: String, project: String? = nil) -> ClaudeMessage? {
    (try? ClaudeInput.hook(ClaudeInput(Array(text.utf8)), at: 20, pid: 500, birth: 10, project: project)) ?? nil
  }
  static func refuses(_ text: String) -> Bool {
    do { _ = try ClaudeInput.hook(ClaudeInput(Array(text.utf8)), at: 20, pid: 500, birth: 10); return false } catch { return true }
  }
  /// `rest` starts with a comma.
  static func event(_ name: String, _ rest: String = "") -> String {
    #"{"session_id":"one","transcript_path":"/nowhere/one.jsonl","cwd":"/Users/x/storefront","hook_event_name":"\#(name)"\#(rest)}"#
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    for (name, part) in [("events", events), ("actions", actions), ("status line", status), ("hostile input", hostile), ("messages", messages),
                         ("facts", facts), ("states", states), ("sessions", sessions), ("many", many), ("lost notes", lost), ("away", away),
                         ("helper", helper), ("workspace", workspace), ("other sources", others), ("token reports", reports), ("tokens", tokens), ("days", days), ("commands", commands), ("commands in the app", commandsKept)] as [(String, () throws -> Void)] {
      let before = (passed, failures)
      try part()
      print("PART \(name): \(passed - before.0) passed, \(failures - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS Claude Code's facts, states, sessions and what stays out")
  }

  // MARK: Reading

  static func events() {
    let names: [(String, String, ClaudeEvent)] = [
      ("SessionStart", #","source":"startup""#, .started), ("SessionStart", #","source":"clear""#, .started), ("SessionStart", #","source":"compact""#, .compacted),
      ("UserPromptSubmit", #","prompt":"Secret words""#, .prompt), ("PreToolUse", #","tool_name":"Read""#, .tool),
      ("PostToolUse", #","tool_name":"Read""#, .toolDone), ("PostToolUseFailure", #","tool_name":"Read""#, .toolFailed), ("PostToolBatch", "", .batchDone),
      ("PermissionRequest", #","tool_name":"Bash""#, .asks), ("Notification", #","notification_type":"permission_prompt""#, .waits),
      ("Notification", #","notification_type":"elicitation_dialog""#, .waits), ("Stop", "", .turnDone), ("StopFailure", "", .turnFailed),
      ("Interrupt", "", .interrupted), ("SessionEnd", #","reason":"other""#, .ended), ("SubagentStop", #","agent_id":"a1""#, .agentDone)]
    for (name, rest, expected) in names { check(hook(event(name, rest))?.event == expected, "\(name)\(rest) is \(expected)") }
    check(hook(event("Notification", #","notification_type":"idle_prompt""#)) == nil && !refuses(event("Notification", #","notification_type":"idle_prompt""#)), "an idle reminder says nothing")
    check(hook(event("PreCompact")) == nil && !refuses(event("PreCompact")), "an unknown event says nothing")
    check(hook(event("PermissionRequest", #","tool_name":"Bash","agent_id":"a1""#))?.event == .waits, "a subagent's request isn't one Orbit can answer")
    check(hook(event("PermissionRequest", #","tool_name":"Bash","agent_id":null"#))?.event == .waits, "a subagent field of any kind counts")
    let full = hook(event("PreToolUse", #","session_title":"Checkout page","model":"claude-opus-5-5","context_window":{"context_window_size":200000},"tool_name":"Bash","tool_use_id":"t1","tool_input":{"command":"ls"}"#), project: "/Users/x/shop")
    check(full?.session == "one" && full?.title == "Checkout page" && full?.model == "claude-opus-5-5" && full?.context == 200_000 && full?.use == "t1", "the named fields arrive")
    check(full?.project == "shop" && hook(event("Stop"))?.project == "storefront", "the project's own folder comes before the working folder")
    let secret = hook(event("UserPromptSubmit", #","prompt":"Secret words""#))!, reply = hook(event("Stop", #","last_assistant_message":"Secret words""#))!
    let result = hook(event("PostToolUse", #","tool_name":"Read","tool_input":{"file_path":"/a/b.txt"},"tool_response":{"content":"Secret words"}"#))!
    check([secret, reply, result].allSatisfy { !String(decoding: $0.bytes, as: UTF8.self).contains("Secret") }, "prompts, replies and results go no further")
    check(!String(decoding: full!.bytes, as: UTF8.self).contains("/Users"), "no path in a note")
  }

  static func actions() {
    func action(_ tool: String, _ input: String) -> String? { hook(event("PreToolUse", #","tool_name":"\#(tool)","tool_input":{\#(input)}"#))?.action }
    let cases = [("Bash", #""command":"npm run typecheck","description":"x""#, "Run npm run typecheck"), ("Edit", #""file_path":"/a/src/PaymentStep.tsx","old_string":"Secret""#, "Edit PaymentStep.tsx"),
                 ("Write", #""file_path":"/a/New.swift","content":"Secret""#, "Write New.swift"), ("Read", #""file_path":"/a/README.md""#, "Read README.md"),
                 ("NotebookEdit", #""notebook_path":"/a/b.ipynb""#, "Edit b.ipynb"), ("Grep", #""pattern":"Secret""#, "Search"), ("Glob", #""pattern":"*""#, "Search"),
                 ("WebSearch", #""query":"Secret""#, "Search"), ("TodoWrite", "", "TodoWrite"), ("mcp__shop__list", #""q":"Secret""#, "mcp__shop__list"),
                 ("Bash", #""command":"cat <<E\nsecond\nE""#, "Run cat <<E …"), ("Bash", "", "Run a command"), ("Read", "", "Read a file")]
    for (tool, input, words) in cases { check(action(tool, input) == words, "\(tool) says \(words), not \(action(tool, input) ?? "nothing")") }
    let long = action("Bash", #""command":"\#(String(repeating: "a", count: 9000))""#)
    check(long?.count == 120 && long?.hasSuffix("…") == true, "a long command is shortened")
    check(action("Bash", #""command":"ls \u202Egnp.x\u0007""#) == "Run ls gnp.x", "hidden characters stay out of the line")
    check(hook(event("PreToolUse", #","agent_id":"a1","tool_name":"Bash","tool_input":{"command":"ls"}"#))?.action == nil, "a subagent's command isn't the session's")
  }

  static func status() {
    func read(_ text: String) -> ClaudeMessage? { try? ClaudeInput.status(ClaudeInput(Array(text.utf8)), at: 20, pid: 500, birth: 10) }
    let full = read(#"{"session_id":"one","session_name":"Checkout page","model":{"id":"claude-opus-5-5","display_name":"Opus 5.5"},"workspace":{"current_dir":"/a/b","project_dir":"/a/storefront"},"version":"2.1.355","cost":{"total_cost_usd":1.25},"context_window":{"total_input_tokens":15500,"total_output_tokens":1200,"context_window_size":200000,"used_percentage":8.4,"current_usage":{"input_tokens":8500}},"rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":1790003600},"seven_day":{"used_percentage":41.2,"resets_at":1790100000}}}"#)
    check(full?.title == "Checkout page" && full?.model == "Opus 5.5" && full?.project == "storefront", "name, model and project")
    check(full?.context == 200_000 && full?.contextUsed == 16_700, "the context now is what went in and came out last")
    check(full?.fiveHours == .init(used: 24, resets: 1_790_003_600) && full?.sevenDays == .init(used: 41, resets: 1_790_100_000), "both limits")
    let early = read(#"{"session_id":"one","context_window":{"total_input_tokens":0,"total_output_tokens":0,"context_window_size":200000,"current_usage":null},"rate_limits":null}"#)
    check(early != nil && early?.contextUsed == nil && early?.fiveHours == nil && early?.title == nil, "before the first reply nothing is claimed")
    check(read(#"{"session_id":"one","rate_limits":{"five_hour":{"used_percentage":140}}}"#)?.fiveHours == nil, "an impossible share is left out")
    check(read(#"{"session_name":"x"}"#) == nil, "no session, no message")
  }

  static func hostile() {
    let good = event("PreToolUse", #","tool_name":"Bash","tool_input":{"command":"ls é😀 \ud83d\ude00\n"}"#)
    check(hook(good)?.action == "Run ls é😀 😀", "the good one reads")
    let bytes = Array(good.utf8)
    check((0..<bytes.count).allSatisfy { (try? ClaudeInput.hook(ClaudeInput(Array(bytes.prefix($0))), at: 20, pid: 500, birth: 10)) == nil }, "every cut of it is refused")
    for (text, what) in [("", "nothing"), ("[]", "a list"), ("null", "null"), (good + "x", "words after it"), (good + good, "two in one"),
                         (event("Stop", #","hook_event_name":"SessionEnd""#), "a name twice"), (event("PreToolUse", #","session_id":"two""#), "a session twice"),
                         (event("PreToolUse", #","tool_name":"\ud83d""#), "half a character"), (event("PreToolUse", #","tool_name":"\udc00\ud83d""#), "a character backwards"),
                         (event("PreToolUse", #","tool_name":"\x41""#), "an unknown escape"), (event("PreToolUse", ",\"tool_name\":\"a\nb\""), "a bare line break"),
                         (event("PreToolUse", #","x":\#(String(repeating: "[", count: 5000))"#), "a deep nest"), (event("PreToolUse", #","x":nope"#), "a made-up word"),
                         (event("PreToolUse", #","x":\#(String(repeating: "1", count: 99))"#), "an endless number"),
                         (#"{"hook_event_name":"Stop"}"#, "no session"), (#"{"session_id":"","hook_event_name":"Stop"}"#, "an empty session"), (#"{"session_id":7,"hook_event_name":"Stop"}"#, "a session that's a number")] {
      check(refuses(text), "\(what) is refused")
    }
    var broken = Array(event("PreToolUse", #","tool_name":"AB""#).utf8)
    broken[broken.lastIndex(of: UInt8(ascii: "A"))!] = 0xFF
    check((try? ClaudeInput.hook(ClaudeInput(broken), at: 20, pid: 500, birth: 10)) == nil, "bytes that aren't text are refused")
    let big = event("PostToolUse", #","tool_name":"Read","tool_response":{"content":"\#(String(repeating: "Secret ", count: 700_000))"}"#), start = Date()
    check(hook(big)?.event == .toolDone, "a result of 5 MB is stepped over")
    print("INFO 5 MB in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
  }

  static func messages() {
    var one = ClaudeMessage(event: .asks, session: "one", at: 30, pid: 500, birth: 10)
    (one.agent, one.project, one.model, one.title, one.use, one.action) = ("a", "storefront", "Opus 5.5", "Checkout é😀", "t", "Run ls")
    (one.context, one.contextUsed, one.fiveHours, one.sevenDays) = (200_000, 5, .init(used: 100, resets: 7), .init(used: 0, resets: 0))
    (one.tool, one.body, one.note, one.cut, one.whole) = ("Bash", "ls", "Lists", true, false)
    one.rule = ClaudeRule(tool: "Bash", content: "ls:*", place: .localSettings)
    let bytes = one.bytes
    check(ClaudeMessage(bytes) == one, "a message comes back as it was")
    check((0..<bytes.count).allSatisfy { ClaudeMessage(Array(bytes.prefix($0))) != one }, "no cut of it passes for the whole")
    check(ClaudeMessage(bytes + bytes.prefix(4)) == nil, "a value twice is refused")
    check(ClaudeMessage(bytes + [200, 0, 0]) == nil, "an unknown value is refused")
    check(ClaudeMessage([]) == nil && ClaudeMessage([UInt8](repeating: 0, count: 9)) == nil, "nothing and zeros are refused")
    check(ClaudeMessage([UInt8](repeating: 1, count: ClaudeMessage.askLimit + 1)) == nil, "one that's too long is refused")
    var plain = ClaudeMessage(event: .asks, session: "one", at: 30, pid: 500, birth: 10)
    check(ClaudeMessage(plain.bytes) == nil, "a request without a tool is refused")
    plain.event = .tool
    plain.tool = "Bash"
    check(ClaudeMessage(plain.bytes) == nil, "only a request names a tool to answer for")
    var random = SystemRandomNumberGenerator(), survived = 0
    for _ in 0..<20_000 {
      var bent = bytes
      for _ in 0..<Int.random(in: 1...4, using: &random) { bent[Int.random(in: 0..<bent.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
      if ClaudeMessage(bent) != nil { survived += 1 }
    }
    check(survived < 20_000, "bent messages never crash")
  }

  // MARK: Facts and states

  static func facts() {
    let desk = Desk("facts")
    defer { desk.close() }
    let first = desk.say(.started) { $0.project = "storefront"; $0.model = "claude-opus-5-5[1m]"; $0.context = 1_000_000 }.first
    check(first?.provider == "Claude" && first?.key == ClaudeAdapter.key("one") && first?.process?.pid == 501, "a report names the session and its process")
    check(first?.project?.value == "storefront" && first?.model?.value == "Opus 5.5" && first?.started != nil, "project, model and start")
    check(desk.details()?.title == "storefront" && desk.details()?.context == 1_000_000, "without a name, the title is the folder's")
    desk.say(.status) { $0.title = "Checkout page"; $0.model = "Opus 5.5 (1M)"; $0.contextUsed = 85_000 }
    let named = desk.details()
    check(named?.title == "Checkout page" && named?.model == "Opus 5.5 (1M)" && named?.contextUsed == 85_000, "the status line's name, model and context")
    let turn = desk.say(.prompt).first
    check(abs((turn?.turnStarted?.value ?? .distantPast).timeIntervalSince(desk.clock.date)) < 0.001 && (desk.details()?.turnStarted).map(Double.init) == turn?.turnStarted?.value.timeIntervalSince1970.rounded(.down), "a turn starts at its prompt")
    desk.say(.tool) { $0.use = "t1"; $0.action = "Run npm test"; $0.model = "claude-opus-5-5" }
    check(desk.details()?.action == "Run npm test" && desk.details()?.model == "Opus 5.5 (1M)", "the action, and the display name stays")
    desk.say(.tool) { $0.use = "t2"; $0.action = "Search" }
    desk.say(.toolDone) { $0.use = "t2" }
    check(desk.details()?.action == "Run npm test", "a second tool's end leaves the first")
    desk.say(.toolDone) { $0.use = "t1" }
    check(desk.details()?.action == nil, "no tool, no action")
    let late = desk.message(.tool) { $0.use = "t3"; $0.action = "Search" }
    desk.say(.toolDone) { $0.use = "t3" }
    desk.leave(late)
    _ = desk.changes()
    check(desk.details()?.action == nil, "a note that comes after its own end shows nothing")
    desk.say(.tool) { $0.use = "t4"; $0.action = "Read a.txt" }
    desk.say(.turnDone)
    check(desk.details()?.action == nil && desk.details()?.turnStarted == nil && desk.details()?.title == "Checkout page", "a finished turn has no action")
    check(desk.details()?.input == nil && desk.details()?.output == nil && desk.details()?.rate == nil, "no token count is made up")
    desk.say(.status) { $0.title = "Bad\u{202E} name\n"; $0.contextUsed = 0 }
    check(desk.details()?.title == "Bad name" && desk.details()?.contextUsed == 85_000 && desk.details()?.valid == true, "a hostile name is cleaned, and all of it still counts")
    check(ClaudeAdapter.modelName("claude-haiku-5-5-20261001") == "Haiku 5.5" && ClaudeAdapter.modelName("claude-opus-5") == "Opus 5" && ClaudeAdapter.modelName("my-proxy/x") == "my-proxy/x", "model names")

    let quiet = Desk("facts-2", projects: false)
    defer { quiet.close() }
    let hidden = quiet.say(.started) { $0.project = "storefront" }.first
    check(hidden?.project == nil && quiet.details()?.project == nil && quiet.details()?.title == nil, "with folder names off there are none, not even as a title")
    quiet.say(.status) { $0.fiveHours = .init(used: 24, resets: 1_790_003_600); $0.sevenDays = .init(used: 41, resets: 0) }
    let limits = quiet.news()?.limits ?? []
    check(limits.map(\.window) == ["5 hours", "7 days"] && limits.map(\.used) == [24, 41] && limits[0].resets == Date(timeIntervalSince1970: 1_790_003_600) && limits[1].resets == nil, "limits as Claude Code says them")
    let old = quiet.message(.status) { $0.fiveHours = .init(used: 10, resets: 1_790_003_600) }
    quiet.say(.status, "two", pid: 502) { $0.fiveHours = .init(used: 30, resets: 1_790_003_600) }
    quiet.leave(old)
    _ = quiet.changes()
    check(quiet.news()?.limits.first?.used == 30, "an older word on a limit changes nothing")
    check(quiet.news() == nil, "nothing new, no news")
  }

  static func states() {
    let desk = Desk("states")
    defer { desk.close() }
    // What it says now, also when it had nothing new to say.
    func state(_ reports: [AgentReport]) -> AgentSession.State? {
      reports.last?.state?.value ?? get { [adapter = desk.adapter] in await adapter.snapshot() }?.first { $0.key == ClaudeAdapter.key("one") }?.state?.value
    }
    check(state(desk.say(.status)) == .running, "a status line alone says only that it runs")
    check(state(desk.say(.started)) == .yourTurn, "a new session waits for you")
    check(state(desk.say(.prompt)) == .working, "a prompt starts work")
    check(state(desk.say(.compacted)) == .working, "making room in the context isn't an end")
    check(state(desk.say(.tool)) == .working && state(desk.say(.toolDone)) == .working, "tools are work")
    check(state(desk.say(.waits)) == .waiting, "a prompt in the terminal needs you")
    check(state(desk.say(.toolDone)) == .working, "and then it works again")
    check(state(desk.say(.turnDone)) == .yourTurn, "a finished turn is yours")
    check(state(desk.say(.asks) { ($0.tool, $0.body) = ("Bash", "ls") }) == .yourTurn, "a request that comes as a note, past the check of who asks, changes nothing")
    desk.say(.prompt)
    check(state(desk.say(.interrupted)) == .yourTurn, "so is a stopped one")
    desk.say(.prompt)
    check(state(desk.say(.turnFailed)) == .waiting, "an error needs you")
    desk.say(.prompt)
    check(state(desk.say(.waits) { $0.agent = "a1" }) == .waiting, "a subagent's prompt needs you")
    check(state(desk.say(.tool)) == .waiting, "the session's own work doesn't hide it")
    check(state(desk.say(.waits) { $0.agent = "a2" }) == .waiting && state(desk.say(.toolDone) { $0.agent = "a1" }) == .waiting, "one of two is still open")
    check(state(desk.say(.agentDone) { $0.agent = "a2" }) == .working, "then it works again")
    desk.say(.turnDone)
    check(state(desk.say(.tool) { $0.agent = "a3" }) == .yourTurn, "a subagent in the background isn't your session's turn")
    desk.say(.prompt)
    desk.say(.waits) { $0.agent = "a4" }
    check(state(desk.say(.turnDone)) == .waiting, "a background subagent's prompt outlasts the turn")
    check(state(desk.say(.agentDone) { $0.agent = "a4" }) == .yourTurn, "until it's done")
    let older = desk.message(.prompt)
    desk.say(.turnDone)
    desk.leave(older)
    check(state(desk.changes()) == .yourTurn, "an older note never turns a state back")
    let stop = desk.message(.turnDone), prompt = desk.message(.prompt)
    desk.leave(prompt)
    desk.leave(stop)
    check(state(desk.changes()) == .working, "notes that arrive in the wrong order are read in the right one")
    let end = desk.say(.ended).last
    check(end?.state?.value == .ended && end?.ended?.estimated == false && desk.news()?.details.isEmpty == true, "an end is exact, and takes the details with it")
    check(desk.wakes.value == 0, "no ordinary event wakes Orbit")
    let future = desk.message(.prompt, "later") { $0.at += 60_000_000 }
    desk.leave(future)
    check(desk.changes().isEmpty, "an event from the future is no event")
    var before = desk.message(.prompt, "early")
    before.at = before.birth - 1
    desk.leave(before)
    check(desk.changes().isEmpty, "nor one from before its process")
  }

  static func sessions() {
    let desk = Desk("sessions")
    defer { desk.close() }
    desk.say(.prompt, "one", pid: 501) { $0.title = "First"; $0.project = "same" }
    desk.say(.turnDone, "two", pid: 502) { $0.title = "Second"; $0.project = "same" }
    let both = get { [adapter = desk.adapter] in await adapter.snapshot() } ?? []
    check(Set(both.compactMap(\.key)).count == 2 && Set(both.compactMap(\.state?.value)) == [.working, .yourTurn], "two sessions in one folder stay two")
    let cleared = desk.message(.ended, "one", pid: 501), after = desk.message(.toolDone, "one", pid: 501)
    desk.leave(cleared)
    desk.leave(desk.message(.started, "three", pid: 501))
    let change = desk.changes()
    check(change.contains { $0.key == ClaudeAdapter.key("one") && $0.ended != nil } && change.contains { $0.key == ClaudeAdapter.key("three") && $0.state?.value == .yourTurn }, "/clear ends one and starts the next")
    var stale = after
    stale.at = cleared.at - 1
    desk.leave(stale)
    check(desk.changes().isEmpty, "a late note doesn't bring an ended session back")
    let gone = desk.say(.prompt, "four", pid: 501)
    check(gone.contains { $0.key == ClaudeAdapter.key("three") && $0.ended?.estimated == false } && gone.count == 2, "a process that has a new session has left the old one")
    desk.say(.prompt, "two", pid: 502)
    desk.gone.end(502)
    check(desk.changes().isEmpty, "a process isn't looked up on every check")
    desk.clock.pass(6)
    let killed = desk.changes()
    check(killed.count == 1 && killed[0].ended?.estimated == true && killed[0].key == ClaudeAdapter.key("two"), "a killed session ends, with a guessed time")
    let again = desk.say(.started, "two", pid: 503)
    check(again.last?.process?.pid == 503 && again.last?.state?.value == .yourTurn, "and can be resumed in a new process")
    check(desk.say(.prompt, "ghost", pid: 502).isEmpty, "a process that's gone starts no session")
    check(desk.wakes.value == 0, "still no wake")
  }

  static func many() {
    let desk = Desk("many")
    defer { desk.close() }
    for i in 0..<100 { check(desk.leave(desk.message(.prompt, "s\(i)", pid: Int32(1000 + i)) { $0.project = "p\(i)" }), "note \(i) fits") }
    let start = Date(), reports = desk.changes(), spent = Date().timeIntervalSince(start)
    check(reports.count == 100 && desk.news()?.details.count == 100, "100 sessions in one look")
    print("INFO 100 new sessions in \(Int(spent * 1_000_000)) µs")
    for i in 100..<260 { desk.leave(desk.message(.prompt, "s\(i)", pid: Int32(1000 + i))) }
    _ = desk.changes()
    let all = desk.news()?.details
    check(all?.count == 200 && all?[ClaudeAdapter.key("s199")] != nil && all?[ClaudeAdapter.key("s200")] == nil, "the list has a limit")
    var told = 0
    for i in 0..<20 {
      desk.leave(desk.message(i % 2 == 0 ? .tool : .toolDone, "s1", pid: 1001))
      told += desk.changes().count
    }
    check(told <= 1, "a busy session doesn't repeat itself, but told \(told) times")
    desk.clock.pass(2)
    check(desk.changes().count == 1 && desk.changes().isEmpty, "its last word still comes, once")
  }

  static func lost() {
    let desk = Desk("lost")
    defer { desk.close() }
    desk.say(.prompt)
    var kept = 0
    while kept < 100_000, desk.leave(desk.message(.toolDone)) { kept += 1 }
    print("INFO \(kept) notes fit")
    check(kept > 2000 && kept < 100_000, "there is room for thousands, and an end to it")
    let start = Date()
    let after = desk.changes()
    print("INFO read in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
    check(after.last?.state?.value == .running && desk.details()?.action == nil, "when some may be lost, Orbit says only that it runs")
    check(desk.say(.turnDone).last?.state?.value == .yourTurn, "the next word counts again")
  }

  static func away() {
    let desk = Desk("away")
    let path = ClaudeChannel.notes(in: desk.folder), other = ClaudeChannel.requests(in: desk.folder)
    var info = stat()
    check(lstat(path, &info) == 0 && info.st_mode & 0o777 == 0o600 && lstat(other, &info) == 0 && info.st_mode & 0o777 == 0o600, "both sockets are this person's only")
    let second = Desk("away") // the same folder, as a second copy of Orbit
    check(desk.leave(desk.message(.prompt)) && desk.changes().count == 1, "a second copy doesn't take the place")
    desk.close()
    check(access(path, F_OK) != 0 && access(other, F_OK) != 0, "closing takes both away")
    check(!desk.leave(desk.message(.prompt)) && desk.changes().isEmpty, "and nothing is heard or opened again")
    second.clock.pass(6)
    _ = second.changes()
    check(second.leave(second.message(.prompt)) && second.changes().count == 1, "the other then has it")
    second.close()
    let open = folder("away-open")
    chmod(open, 0o755)
    let refused = ClaudeAdapter(projects: { true }, wake: {}, folder: open, isHelper: { _ in true })
    _ = get { await refused.changes() }
    check(access(ClaudeChannel.notes(in: open), F_OK) != 0, "a folder others can read isn't used")
  }

  /// The helper itself, in this process: its input is a pipe, and the parent is whatever started the probe.
  static func helper() {
    let desk = Desk("helper")
    defer { desk.close() }
    func run(_ arguments: [String], _ text: String, _ folder: String?) -> String {
      var input: [Int32] = [0, 0], output: [Int32] = [0, 0]
      pipe(&input); pipe(&output)
      let bytes = Array(text.utf8), end = input[1]
      Thread.detachNewThread { _ = write(end, bytes, bytes.count); close(end) }
      ClaudeHelper.run(arguments: ["agents-helper"] + arguments, folder: folder, input: input[0], output: output[1], isApp: { _ in true })
      close(output[1])
      let said = FileHandle(fileDescriptor: output[0], closeOnDealloc: true).readDataToEndOfFile()
      var left = [UInt8](repeating: 0, count: 10)
      check(read(input[0], &left, 10) <= 0 || arguments != ["orbit-hook"], "all of the input is read")
      close(input[0])
      return String(decoding: said, as: UTF8.self)
    }
    var got: [UInt8] = []
    let raw = folder("helper-raw"), door = ClaudeDoor(raw, ClaudeChannel.notes(in: raw), SOCK_DGRAM, room: 1 << 16)!
    check(run(["orbit-hook"], event("PreToolUse", #","tool_name":"Bash","tool_input":{"command":"ls"}"#), raw).isEmpty, "it says nothing to Claude Code")
    got = [UInt8](repeating: 0, count: 5000)
    let count = recv(door.fd, &got, got.count, MSG_DONTWAIT), message = count > 0 ? ClaudeMessage(Array(got.prefix(count))) : nil
    check(message?.event == .tool && message?.pid == getppid() && message?.birth == ClaudeHelper.birth(getppid()) && message!.at >= message!.birth, "it leaves one note, from its parent")
    check(run(["orbit-status"], #"{"session_id":"one","session_name":"Name"}"#, raw).isEmpty && recv(door.fd, &got, got.count, MSG_DONTWAIT) > 0, "the status line leaves one too")
    for (arguments, text, what) in [(["orbit-hook"], "{", "half a message"), (["orbit-hook"], event("Notification"), "nothing to say"), (["other"], event("Stop"), "an unknown order"), ([], event("Stop"), "no order")] {
      check(run(arguments, text, raw).isEmpty && recv(door.fd, &got, got.count, MSG_DONTWAIT) < 0, "\(what) leaves none")
    }
    setenv("GROK_SESSION_ID", "x", 1)
    check(run(["orbit-hook"], event("Stop"), raw).isEmpty && recv(door.fd, &got, got.count, MSG_DONTWAIT) < 0, "Grok running the same hooks leaves none")
    unsetenv("GROK_SESSION_ID")
    door.close()
    check(run(["orbit-hook"], event("Stop"), raw).isEmpty && run(["orbit-hook"], event("Stop"), nil).isEmpty, "with Orbit away it just ends")
  }

  // MARK: In the app

  private static func hub(_ adapters: @escaping @MainActor () -> [any AgentAdapter], _ defaults: UserDefaults, open: @escaping () -> Bool = { true }) -> OrbitWorkspace {
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { _ in adapters() }, usage: nil)
    hub.connect(defaults: defaults)
    hub.startDiscovery(pageOpen: open, paused: { false })
    return hub
  }

  /// One look that the adapter really takes. Orbit skips a look while the last one still ends, even when its answer is
  /// already in. The app looks again on its next wake, so this asks until one look has begun, and never for a second.
  private static func look(_ hub: OrbitWorkspace, _ looks: Counter) {
    let before = looks.value
    let begun = wait {
      if looks.value > before { return true }
      hub.pollDiscovery(idle: false)
      return false
    }
    if !begun { check(false, "a look begins") }
  }

  static func workspace() {
    let name = "orbit-claude-facts-" + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
    var isOpen = true
    let desk = Desk("hub"), hub = hub({ [desk.adapter] }, defaults, open: { isOpen })
    defer { hub.stopDiscovery() }
    hub.update { $0.shake = .firm }
    let saved = defaults.data(forKey: "OrbitWorkspace.v1")
    var changes = 0, ticks = 0
    hub.onLibraryChange = { _ in changes += 1 }
    hub.onTelemetry = { ticks += 1 }
    func look() { ClaudeFactsAppProbe.look(hub, desk.looks) }
    desk.leave(desk.message(.prompt) { $0.title = "Secret title"; $0.project = "storefront"; $0.model = "claude-opus-5-5" })
    desk.leave(desk.message(.tool) { $0.use = "t"; $0.action = "Run secret command" })
    look()
    check(wait { hub.agents.details.count == 1 }, "a row and its details come in on a check")
    let row = hub.detected.first
    check(row?.value.state.value == .working && row?.value.provider == "Claude", "the row works")
    check(row.flatMap { hub.agents.details[$0.key]?.title } == "Secret title" && row.flatMap { hub.agents.details[$0.key]?.action } == "Run secret command", "with its title and action")
    check(hub.data.sessions.first { $0.id == row?.key }.flatMap { hub.word($0) } == "Working", "in the page's words")
    check(changes > 0 && ticks > 0, "the pages hear of it")
    changes = 0
    ticks = 0
    for _ in 0..<5 { look(); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    check(changes == 0 && ticks == 0, "and of nothing when nothing changes")
    desk.leave(desk.message(.turnDone))
    look()
    check(wait { hub.detected.values.first?.state.value == .yourTurn && hub.agents.details.values.first?.action == nil }, "your turn")
    check(defaults.data(forKey: "OrbitWorkspace.v1") == saved, "the saved record is the same")
    hub.update { $0.shake = .gentle }
    let whole = defaults.persistentDomain(forName: name).map { "\($0)" } ?? "", record = defaults.data(forKey: "OrbitWorkspace.v1").map { String(decoding: $0, as: UTF8.self) } ?? ""
    check(!record.isEmpty && ![whole, record].contains { $0.contains("ecret") || $0.contains("storefront") }, "and never holds a title, a command or a folder")
    desk.requests.add(.init(session: "one", id: "1", input: 10, output: 20, cache: 5, milliseconds: 0))
    look()
    check(wait { hub.live?.usage.map(\.tokens) == [30] } && hub.live?.usage.first?.provider == "Claude", "the day's tokens reach the page")
    isOpen = false
    desk.leave(desk.message(.prompt))
    desk.leave(desk.message(.tool) { $0.use = "u"; $0.action = "Search" })
    look()
    check(wait { hub.detected.values.first?.state.value == .working } && hub.agents.details.values.first?.action == nil, "with every page closed only the state comes")
    isOpen = true
    look()
    check(wait { hub.agents.details.values.first?.action == "Search" }, "the rest is there once one opens")
    desk.leave(desk.message(.ended))
    look()
    check(wait { hub.detected.values.first?.ended != nil && hub.agents.details.values.first?.title != nil }, "an ended row keeps its title")
    hub.showsRunningAgents = false
    check(hub.agents.details.isEmpty && hub.detected.isEmpty, "switched off, all of it goes")
    check(wait { access(ClaudeChannel.notes(in: desk.folder), F_OK) != 0 }, "and so do the sockets")
  }

  /// Another adapter that knows the same process.
  private actor Other: AgentAdapter {
    nonisolated let source = AgentSource.herdr, looks = Counter()
    private var waiting: [AgentReport] = []
    func say(_ report: AgentReport) { waiting.append(report) }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { looks.add(); defer { waiting = [] }; return waiting }
    func close() async {}
  }

  static func others() {
    let defaults = UserDefaults(suiteName: "orbit-claude-others-" + UUID().uuidString)!
    let desk = Desk("others"), other = Other(), hub = hub({ [desk.adapter, other] }, defaults)
    defer { hub.stopDiscovery() }
    let first = desk.message(.prompt)
    desk.leave(first)
    hub.pollDiscovery(idle: false)
    check(wait { hub.detected.count == 1 }, "Claude Code tells of it first")
    let id = hub.detected.first?.key, process = AgentProcess.ID(pid: first.pid, birth: first.birth)
    func herdr(_ state: AgentSession.State, _ at: Date) {
      _ = get { await other.say(AgentReport(provider: "Claude", process: process, state: Fact(value: state, source: .herdr, at: at))); return true }
      look(hub, other.looks)
      look(hub, other.looks) // it begins only after the first has ended, so that one's answer is in
    }
    herdr(.waiting, desk.clock.date + 1)
    check(hub.detected.count == 1 && hub.detected.first?.key == id && hub.detected.first?.value.reporter == .herdr, "Herdr joins the same row, and can show it")
    check(hub.detected.first?.value.state.value == .waiting, "the newer word counts")
    desk.clock.pass(2)
    desk.leave(desk.message(.tool))
    look(hub, desk.looks)
    check(wait { hub.detected.first?.value.state.value == .working } && hub.detected.first?.value.reporter == .herdr, "whoever says it")
    herdr(.running, desk.clock.date + 1)
    check(hub.detected.first?.value.state.value == .working, "Herdr going away doesn't take Claude Code's word")
  }

  // MARK: Commands

  static func commands() {
    let desk = Desk("commands")
    defer { desk.close() }
    func tell(_ rest: String, _ name: String = "PreToolUse") {
      desk.clock.pass(0.5)
      guard var message = hook(event(name, rest)) else { return check(false, "\(name) reads") }
      (message.at, message.pid, message.birth) = (UInt64(desk.clock.date.timeIntervalSince1970 * 1_000_000), 501, 1_789_990_000_000_000)
      check(message.bytes.count <= ClaudeMessage.noteLimit && desk.leave(message), "a note of \(message.bytes.count) bytes fits")
      _ = desk.changes()
    }
    func run(_ id: String, _ command: String = "ls", _ more: String = "") { tell(#","tool_name":"Bash","tool_use_id":"\#(id)","tool_input":{"command":"\#(command)"}\#(more)"#) }
    func done(_ id: String, _ name: String = "PostToolUse", _ more: String = "") { tell(#","tool_name":"Bash","tool_use_id":"\#(id)","tool_input":{"command":"ls"}\#(more)"#, name) }
    var last: [AgentCommand] { ClaudeFactsAppProbe.get { [adapter = desk.adapter] in await adapter.commands("one") } }
    desk.say(.prompt)
    run("a", "npm run build\\n  && npm test")
    check(last.map(\.text) == ["npm run build\n  && npm test"] && last[0].ended == nil && !last[0].failed && !last[0].cut, "a running command, whole")
    check(desk.news(commands: false)?.commands.isEmpty == true, "it isn't in the news while no page shows it")
    check(desk.news(commands: false) == nil && desk.news()?.commands[ClaudeAdapter.key("one")]?.map(\.id) == ["a"], "it is once one does")
    done("a")
    check(last.map(\.id) == ["a"] && last[0].ended.map { abs($0.timeIntervalSince(desk.clock.date)) < 0.001 } == true && !last[0].failed, "it ended well")
    check(desk.news()?.commands[ClaudeAdapter.key("one")]?.first?.ended != nil, "which is news")
    run("b"); done("b", "PostToolUseFailure", #","error":"Secret output","is_interrupt":false"#)
    check(last.last?.failed == true && last.last?.ended != nil, "Claude Code said it failed")
    run("c"); done("c", "PostToolUseFailure", #","error":"x","is_interrupt":true"#)
    run("d"); done("d", "PostToolUse", #","tool_response":{"stdout":"Secret output","backgroundTaskId":"b1"}"#)
    check(last.map(\.id) == ["a", "b"], "one that was stopped, or lives on in the background, is neither ok nor failed")
    run("e"); tell("", "PostToolBatch")
    check(last.map(\.id) == ["a", "b"], "one that was refused goes when its batch is over")
    run("f"); run("g"); tell("", "PostToolBatch"); done("g")
    check(last.map(\.id) == ["a", "b", "g"], "an end that arrives after its batch still counts")
    run("h"); done("h"); run("i")
    check(last.map(\.id) == ["b", "g", "h", "i"], "three that ended, and all that run")
    for i in 0..<10 { run("p\(i)") }
    check(last.filter { $0.ended == nil }.count == 8 && last.last?.id == "p9" && last.filter { $0.ended != nil }.count == 3, "at most 8 run")
    tell(#","agent_id":"x","tool_name":"Bash","tool_use_id":"z","tool_input":{"command":"ls"}"#)
    tell(#","tool_name":"Read","tool_use_id":"y","tool_input":{"file_path":"/a"}"#)
    check(!last.contains { ["y", "z"].contains($0.id) }, "no other tool, and no subagent's")
    desk.say(.turnDone)
    check(last.map(\.id) == ["b", "g", "h"], "the turn's end leaves those that ended")
    run("j", #"ls \u202Egnp.x \u001b[8m"#)
    check(last.last?.text == "ls ⟨U+202E⟩gnp.x ⟨U+1B⟩[8m", "hidden characters show by number")
    run("k", String(repeating: "é", count: 3900))
    check(last.last?.cut == true && (last.last?.text.count ?? 0) > 1000 && last.last?.text.allSatisfy { $0 == "é" } == true, "a long one is cut between characters, and says so")
    run("l", String(repeating: #"\u200B"#, count: 1000))
    check(last.last?.cut == true && (last.last?.text.count ?? 9999) <= 4000, "one that grows is cut too")
    let raw = hook(event("PostToolUse", #","tool_name":"Bash","tool_use_id":"q","tool_input":{"command":"ls"},"tool_response":{"stdout":"Secret output"}"#))!
    let error = hook(event("PostToolUseFailure", #","tool_name":"Bash","tool_use_id":"q","error":"Secret output""#))!
    let batch = hook(event("PostToolBatch", #","tool_calls":[{"tool_name":"Bash","tool_response":"Secret output"}]"#))!
    check([raw, error, batch].allSatisfy { !String(decoding: $0.bytes, as: UTF8.self).contains("ecret") }, "no output leaves the helper")
    desk.say(.compacted)
    check(!last.isEmpty, "making room in the context keeps them")
    desk.say(.started)
    check(last.isEmpty, "a new start begins empty")
    run("m"); done("m")
    desk.say(.ended)
    check(last.isEmpty && desk.news()?.commands.isEmpty == true, "the session's end takes them")
    desk.say(.prompt, "two", pid: 502)
    check(desk.wakes.value == 0, "no command wakes Orbit")
  }

  /// Nothing of a command is ever saved, and it goes with the source.
  static func commandsKept() {
    let name = "orbit-claude-commands-" + UUID().uuidString, defaults = UserDefaults(suiteName: name)!
    let desk = Desk("kept"), hub = hub({ [desk.adapter] }, defaults, open: { false })
    hub.pollDiscovery(idle: false)
    _ = wait { access(ClaudeChannel.notes(in: desk.folder), F_OK) == 0 }
    var changes = 0
    desk.leave(desk.message(.prompt))
    // A look is skipped while the last one runs, so look until it's there. A new row does change the page.
    check(wait { hub.pollDiscovery(idle: false); return hub.detected.count == 1 }, "the row is there before its commands")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
    hub.onLibraryChange = { _ in changes += 1 }
    hub.onTelemetry = { changes += 1 }
    for i in 0..<3 { desk.leave(desk.message(.tool) { $0.use = "u\(i)"; $0.action = "Run secret"; $0.body = "secret-command" }) }
    check(wait { hub.pollDiscovery(idle: false); return get { [adapter = desk.adapter] in await adapter.commands("one") }.count == 3 }, "Orbit has read all three")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
    check(desk.wakes.value == 0 && changes == 0, "with the page closed a command changes nothing on the main thread")
    hub.update { $0.shake = .firm }
    let record = defaults.data(forKey: "OrbitWorkspace.v1").map { String(decoding: $0, as: UTF8.self) } ?? "", whole = "\(defaults.persistentDomain(forName: name) ?? [:])"
    let files = (try? FileManager.default.contentsOfDirectory(atPath: desk.folder)) ?? []
    check(!record.isEmpty && !record.contains("ecret") && !whole.contains("ecret") && Set(files) == ["notes.sock", "ask.sock"], "no command in the saved record, the settings or a file")
    hub.stopDiscovery()
    check(wait { get { [adapter = desk.adapter] in await adapter.commands("one") }.isEmpty }, "closing the source drops them")
  }

  // MARK: Tokens

  static let place = ClaudeTokens.Place(port: 23_456, secret: "orbit-abc")

  static func event(_ values: [(String, String)]) -> String {
    #"{"timeUnixNano":"1","body":{"stringValue":"claude_code.api_request"},"attributes":["# + values.map { #"{"key":"\#($0.0)","value":\#($0.1)}"# }.joined(separator: ",") + "]}"
  }
  static func export(_ events: String...) -> String {
    #"{"resourceLogs":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"claude-code"}}]},"scopeLogs":[{"scope":{"name":"x"},"logRecords":["# + events.joined(separator: ",") + "]}]}]}"
  }
  static func request(_ number: Int = 1, _ more: [(String, String)] = []) -> [(String, String)] {
    [("user.email", #"{"stringValue":"x@example.com"}"#), ("session.id", #"{"stringValue":"one"}"#), ("event.name", #"{"stringValue":"api_request"}"#),
     ("event.sequence", #"{"intValue":\#(number)}"#), ("event.timestamp", #"{"stringValue":"2026-12-23T00:00:0\#(number % 10).000Z"}"#),
     ("input_tokens", #"{"intValue":"30"}"#), ("output_tokens", #"{"intValue":500}"#), ("cache_read_tokens", #"{"stringValue":"9000"}"#),
     ("cache_creation_tokens", #"{"doubleValue":70}"#), ("duration_ms", #"{"intValue":10000}"#), ("query_source", #"{"stringValue":"repl_main_thread"}"#)] + more
  }
  static func post(_ body: String, secret: String = "orbit-abc", line: String = "POST /v1/logs HTTP/1.1", length: Int? = nil, more: String = "") -> [UInt8] {
    Array("\(line)\r\nHost: 127.0.0.1\r\nauthorization: Bearer \(secret)\r\nContent-Length: \(length ?? body.utf8.count)\r\n\(more)\r\n\(body)".utf8)
  }

  static func reports() throws {
    func read(_ text: String) -> [ClaudeTokens.Request]? { try? ClaudeTokens.requests(ClaudeInput(Array(text.utf8))) }
    let one = read(export(event(request())))?.first
    check(one?.session == "one" && one?.input == 100 && one?.output == 500 && one?.cache == 9000, "input holds what was read new, cache what was read again")
    check(one?.rate == 50, "500 tokens in 10 seconds is 50 a second")
    check(read(export(event(request(1, [("agent_id", #"{"stringValue":"a"}"#)]))))?.first?.rate == nil, "a subagent's speed isn't the session's")
    check(read(export(event(request(1, [("request_status", #"{"stringValue":"cancelled"}"#)]))))?.first?.rate == nil, "nor is a guess")
    check(read(export(event([("event.name", #"{"stringValue":"user_prompt"}"#), ("session.id", #"{"stringValue":"one"}"#), ("prompt", #"{"stringValue":"Secret"}"#)])))?.isEmpty == true, "other events are stepped over")
    check(read(export(event(request().filter { $0.0 != "output_tokens" })))?.isEmpty == true, "half a count is none")
    check(read(export(event(request().map { $0.0 == "input_tokens" ? ($0.0, #"{"intValue":-5}"#) : $0 })))?.isEmpty == true, "nor is a negative one")
    check(read("{}")?.isEmpty == true && read(#"{"resourceLogs":7}"#)?.isEmpty == true && read("{") == nil && read("[]x") == nil, "odd and broken reports")
    let body = export(event(request())), whole = post(body)
    check(ClaudeTokens.body(whole, place) == .whole(Array(body.utf8)), "a whole report")
    check((0..<whole.count).allSatisfy { ClaudeTokens.body(Array(whole.prefix($0)), place) == .partial }, "every cut of it waits for more")
    let chunked = Array("POST /v1/logs HTTP/1.1\r\nAuthorization: Bearer orbit-abc\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n".utf8)
    check(ClaudeTokens.body(chunked, place) == .whole(Array("abcde".utf8)) && (0..<chunked.count).allSatisfy { ClaudeTokens.body(Array(chunked.prefix($0)), place) == .partial }, "one in pieces")
    func refused(_ bytes: [UInt8], _ code: String) -> Bool { if case .refused(let why) = ClaudeTokens.body(bytes, place) { why.hasPrefix(code) } else { false } }
    check(refused(post(body, secret: "orbit-abd"), "401") && refused(post(body, secret: ""), "401") && refused(post(body, secret: "orbit-abc1"), "401"), "a wrong secret")
    check(refused(post(body, line: "GET /v1/logs HTTP/1.1"), "404") && refused(post(body, line: "POST /v1/traces HTTP/1.1"), "404"), "another address")
    check(refused(post(body, length: 5 << 20), "413") && refused(post(body, length: 3), "400") && refused(post(body, more: "Content-Length: 3\r\n"), "400"), "a length that's too long, wrong or there twice")
    check(refused(post(body, more: "Transfer-Encoding: chunked\r\n"), "400") && refused(post(body, more: "Content-Encoding: gzip\r\n"), "415"), "two lengths, and packed")
    check(refused([UInt8](repeating: 65, count: 17 << 10), "431"), "a head without an end")

    // The same through a socket. Probes can't use the network, so it's one in the folder.
    let path = folder("tokens") + "/t.sock"
    let door = ChatChannel.open(path, with: { bind($0, $1, $2) })!, reader = ClaudeTokens(place, on: door)!
    func call(_ bytes: [UInt8]) -> Int32 {
      let fd = ChatChannel.open(path, with: { connect($0, $1, $2) })!
      send(fd, bytes, bytes.count, 0)
      return fd
    }
    func answer(_ fd: Int32) -> String {
      var room = [UInt8](repeating: 0, count: 400)
      let count = read_(fd, &room, 400)
      return count > 0 ? String(decoding: room.prefix(count), as: UTF8.self) : ""
    }
    let now = Date(), first = call(whole)
    check(reader.drain(at: now).count == 1 && answer(first).hasPrefix("HTTP/1.1 200 OK"), "a report is read and answered")
    let again = call(whole)
    check(reader.drain(at: now).isEmpty && answer(again).hasPrefix("HTTP/1.1 200 OK"), "sent twice, it counts once")
    let wrong = call(post(body, secret: "x"))
    check(reader.drain(at: now).isEmpty && answer(wrong).hasPrefix("HTTP/1.1 401"), "a stranger's counts for nothing")
    let next = post(export(event(request(2)))), slow = call(Array(next.prefix(300)))
    check(reader.drain(at: now).isEmpty, "half a report waits")
    send(slow, Array(next.dropFirst(300)), next.count - 300, 0)
    check(reader.drain(at: now).count == 1, "until the rest is there")
    let idle = (0..<60).map { _ in call([80]) }
    _ = reader.drain(at: now)
    _ = reader.drain(at: now)
    let last = call(post(export(event(request(3)))))
    check(reader.drain(at: now + 1).count == 1, "idle callers don't keep a real one out")
    ([first, again, wrong, slow, last] + idle).forEach { Darwin.close($0) }
  }
  private static func read_(_ fd: Int32, _ room: inout [UInt8], _ count: Int) -> Int { Darwin.read(fd, &room, count) }

  static func tokens() {
    let desk = Desk("used")
    defer { desk.close() }
    func used(_ session: String = "one", input: Int = 100, output: Int, ms: Int = 10_000, main: Bool = true) {
      desk.requests.add(.init(session: session, id: UUID().uuidString, input: input, output: output, cache: 1000, milliseconds: ms, isMain: main))
    }
    desk.say(.prompt)
    used(output: 500)
    used(output: 100, ms: 1000, main: false)
    let details = desk.details()
    check(details?.input == 200 && details?.output == 600 && details?.cache == 2000 && details?.valid == true, "requests add up, a subagent's too")
    check(details?.rate == 50, "the rate is the session's last own request")
    desk.say(.turnDone)
    check(desk.details()?.rate == nil && desk.details()?.output == 600, "no rate without a turn, and the counts stay")
    _ = desk.news()
    used("unknown", output: 40)
    _ = desk.changes()
    let news = desk.news()
    check(news?.spent == 140 && news?.details[ClaudeAdapter.key("unknown")] == nil, "a session Orbit doesn't know counts for the day only")
    check(desk.wakes.value == 0, "tokens never wake Orbit")
  }

  static func days() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Kolkata")!
    let file = URL(fileURLWithPath: folder("usage") + "/usage.json"), start = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 23, minute: 59))!
    func text() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }
    var log = AgentUsageLog(file, calendar: calendar)
    log.add(5, "Claude", at: start)
    check((try? JSONSerialization.jsonObject(with: Data(text().utf8)) as? [NSDictionary]) == [["day": "2026-11-01", "provider": "Claude", "tokens": 5]], "a day, a provider and a count")
    log.add(7, "Claude", at: start + 30)
    check(!text().contains("12"), "it's written at most once a minute")
    log.add(1, "Claude", at: start + 61)
    log.add(9, "Codex", at: start + 62)
    log.save(at: start + 63)
    check(log.usage(at: start + 63).map(\.tokens) == [12, 1, 9] && Set(log.usage(at: start).map(\.day)).count == 2, "midnight starts a new day")
    var info = stat()
    check(stat(file.path, &info) == 0 && info.st_mode & 0o777 == 0o600, "the file is this person's only")
    var again = AgentUsageLog(file, calendar: calendar)
    check(again.usage(at: start + 63) == log.usage(at: start + 63), "it's the same after a restart")
    let later = calendar.date(byAdding: .day, value: 30, to: start)!
    check(again.usage(at: later).map(\.tokens) == [1, 9], "a day is gone after 30")
    again.add(3, "Claude", at: later)
    check(!text().contains("2026-11-01"), "from the file too")
    for bad in ["", "{}", "[{\"day\":\"2026-02-31\",\"provider\":\"x\",\"tokens\":1}]", "[{\"day\":\"2026-11-30\",\"provider\":\"x\",\"tokens\":-1}]"] {
      try? Data(bad.utf8).write(to: file)
      check(AgentUsageLog(file, calendar: calendar).usage(at: later).isEmpty, "a broken file counts nothing")
    }
    var none = AgentUsageLog(nil, calendar: calendar)
    none.add(4, "Claude", at: start)
    check(none.usage(at: start).map(\.tokens) == [4], "without a file it counts in memory")
  }
}
