import AppKit
import CryptoKit
import os

/// Codex's sessions through its shared server: the connection, each fact and state, every rule of a card, and what stays out.
/// The server is made up and runs in this process, on sockets in this run's own folder. No Codex, no real folder.
@main @MainActor
enum CodexLiveAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }

  final class Box<Value: Sendable>: Sendable {
    private let held: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { held = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { get { held.withLock { $0 } } set { held.withLock { $0 = newValue } } }
    func edit(_ change: @Sendable (inout Value) -> Void) { held.withLock { change(&$0) } }
  }

  // MARK: The made-up server

  final class Caller: Sendable {
    let fd: Int32
    let refuses = Box<Set<String>>([]), joined = Box<Set<String>>([]), heard = Box<[String]>([])
    init(_ fd: Int32) { self.fd = fd }
    private let line = DispatchQueue(label: "made-up server")
    /// In order, off the main thread: a socket holds only 8 KB, and the reader may be the one that calls this.
    func put(_ bytes: [UInt8]) { line.async { [self] in write(bytes) } }
    func end() {
      let done = DispatchSemaphore(value: 0)
      line.async { done.signal() }
      _ = done.wait(timeout: .now() + 0.2) // what was said before the goodbye still arrives
      shutdown(fd, SHUT_RDWR)
    }
    private func write(_ bytes: [UInt8]) {
      var sent = 0
      while sent < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
        guard count > 0 else { return }
        sent += count
      }
    }
    func say(_ text: String) { put(Server.frame(Array(text.utf8))) }
  }

  final class Server: Sendable {
    let home: String, path: String
    private let door: Int32
    let callers = Box<[Caller]>([]), threads = Box<[String: String]>([:]), answers = Box<[String]>([])
    let version = Box("0.179.0"), silent = Box(false), claims = Box<String?>(nil), shuts = Box(false), head = Box<String?>(nil), limits = Box<String?>(nil)
    /// Requests still open, sent again to whoever joins.
    let open = Box<[(thread: String, text: String)]>([])

    /// `name` is short: a socket's path has little room.
    init(_ name: String, home: String? = nil) {
      let base = ProcessInfo.processInfo.environment["TMPDIR"]!
      self.home = home ?? base + "h" + name
      path = base + "s" + name
      let control = self.home + "/app-server-control"
      mkdir(self.home, 0o700); mkdir(control, 0o700)
      unlink(path); unlink(control + "/app-server-control.sock")
      symlink(path, control + "/app-server-control.sock")
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let chars = path.utf8CString
      precondition(chars.count <= 104, "the run's folder is too deep for a socket")
      withUnsafeMutableBytes(of: &address.sun_path) { room in chars.withUnsafeBytes { room.copyMemory(from: $0) } }
      let door = socket(AF_UNIX, SOCK_STREAM, 0)
      let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(door, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
      precondition(bound == 0 && listen(door, 16) == 0)
      chmod(path, 0o600)
      self.door = door
      Thread.detachNewThread { [self] in
        while true {
          let fd = accept(door, nil, nil)
          guard fd >= 0 else { return }
          var on: Int32 = 1
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
          let caller = Caller(fd)
          callers.edit { $0.append(caller) }
          Thread.detachNewThread { [self] in serve(caller) }
        }
      }
    }

    func stop() {
      shutdown(door, SHUT_RDWR); Darwin.close(door)
      unlink(path)
      hangUp()
    }
    func hangUp() { callers.value.forEach { $0.end() }; callers.value = [] }

    static func frame(_ body: [UInt8], first: UInt8 = 0x81) -> [UInt8] {
      switch body.count {
      case ..<126: [first, UInt8(body.count)] + body
      case ..<65_536: [first, 126] + withUnsafeBytes(of: UInt16(body.count).bigEndian, Array.init) + body
      default: [first, 127] + withUnsafeBytes(of: UInt64(body.count).bigEndian, Array.init) + body
      }
    }

    private func serve(_ caller: Caller) {
      var room: [UInt8] = [], part = [UInt8](repeating: 0, count: 65_536)
      func more() -> Bool {
        let count = Darwin.read(caller.fd, &part, part.count)
        guard count > 0 else { return false }
        room += part.prefix(count)
        return true
      }
      let end = Array("\r\n\r\n".utf8)
      while room.firstRange(of: end) == nil { guard more() else { return } }
      let range = room.firstRange(of: end)!, ask = String(decoding: room[..<range.lowerBound], as: UTF8.self)
      room.removeFirst(range.upperBound)
      let key = ask.components(separatedBy: "\r\n").first { $0.hasPrefix("Sec-WebSocket-Key: ") }!.dropFirst(19)
      let proof = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
      caller.put(Array((head.value ?? "HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\nsec-websocket-accept: \(proof)\r\n\r\n").utf8))
      while true {
        while room.count < 14 { if room.count >= 2, room.count >= 6 + Int(room[1] & 127) { break }; guard more() else { return } }
        let small = Int(room[1] & 127), extra = small == 126 ? 2 : small == 127 ? 8 : 0
        let size = extra == 0 ? small : room[2..<(2 + extra)].reduce(0) { $0 << 8 | Int($1) }
        while room.count < 6 + extra + size { guard more() else { return } }
        let mask = Array(room[(2 + extra)..<(6 + extra)])
        let body = room[(6 + extra)..<(6 + extra + size)].enumerated().map { $1 ^ mask[$0 & 3] }
        let kind = room[0] & 15
        room.removeFirst(6 + extra + size)
        if kind == 1 { hear(caller, String(decoding: body, as: UTF8.self)) } else { caller.heard.edit { $0.append("frame \(kind)") } }
      }
    }

    private func hear(_ caller: Caller, _ text: String) {
      let all = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
      guard let method = all["method"] as? String else { return answers.edit { $0.append(text) } }
      caller.heard.edit { $0.append(method) }
      guard let id = all["id"] as? Int, !silent.value else { return }
      let params = all["params"] as? [String: Any], thread = params?["threadId"] as? String ?? ""
      func reply(_ result: String) { caller.say(#"{"id":\#(id),"result":\#(result)}"#) }
      switch method {
      case "initialize":
        let list = (params?["capabilities"] as? [String: Any])?["optOutNotificationMethods"] as? [String] ?? []
        caller.refuses.value = Set(list)
        reply(#"{"userAgent":"orbit/\#(version.value) (Mac OS 27.3.0; arm64) unknown (orbit; 1)","codexHome":\#(CodexMessage.json(claims.value ?? home)),"platformFamily":"unix","platformOs":"macos"}"#)
      case "thread/loaded/list": reply(#"{"data":\#(CodexMessage.json(threads.value.keys.sorted())),"nextCursor":null}"#)
      case "thread/read", "thread/resume":
        guard let body = threads.value[thread], method == "thread/read" || !shuts.value else { return caller.say(#"{"error":{"code":-32600,"message":"no such thread"},"id":\#(id)}"#) }
        if method == "thread/resume" {
          if params?["excludeTurns"] as? Bool != true || params?.count != 2 { caller.heard.edit { $0.append("LOUD") } }
          caller.joined.edit { $0.insert(thread) }
        }
        reply(#"{"thread":\#(body),"model":"m","sandbox":{"type":"readOnly"},"instructionSources":["SECRET"]}"#)
        if method == "thread/resume" { for one in open.value where one.thread == thread { caller.say(one.text) } }
      case "thread/unsubscribe":
        caller.joined.edit { $0.remove(thread) }
        reply(#"{"status":"unsubscribed"}"#)
      case "account/rateLimits/read": if let limits = limits.value { reply(limits) } else { caller.say(#"{"error":{"code":-32600,"message":"no account"},"id":\#(id)}"#) }
      default: break
      }
    }

    /// As the server does: a thread's own events only to those who joined, and none that were refused.
    func tell(_ method: String, _ params: String, thread: String? = nil) {
      for caller in callers.value where !caller.refuses.value.contains(method) && thread.map(caller.joined.value.contains) ?? true {
        caller.say(#"{"method":"\#(method)","params":\#(params)}"#)
      }
    }
    func status(_ id: String, _ status: String) {
      let new = #""status":\#(status)"#
      threads.edit { all in
        guard let old = all[id], let range = old.range(of: #""status":\{[^}]*\}"#, options: .regularExpression) else { return }
        all[id] = old.replacingCharacters(in: range, with: new)
      }
      tell("thread/status/changed", #"{"threadId":"\#(id)",\#(new)}"#)
    }
    func ask(_ number: String, _ method: String, _ params: String, thread: String) {
      let text = #"{"method":"\#(method)","id":\#(number),"params":\#(params)}"#
      open.edit { $0.append((thread, text)) }
      for caller in callers.value where caller.joined.value.contains(thread) { caller.say(text) }
    }
    func resolve(_ number: String, thread: String) {
      open.edit { $0.removeAll { $0.text.contains(#""id":\#(number),"#) } }
      tell("serverRequest/resolved", #"{"threadId":"\#(thread)","requestId":\#(number)}"#, thread: thread)
    }
  }

  nonisolated static let idle = #"{"type":"idle"}"#, busy = #"{"type":"active","activeFlags":[]}"#, waits = #"{"type":"active","activeFlags":["waitingOnApproval"]}"#
  nonisolated static let folder = "/Users/x/storefront"
  nonisolated static func thread(_ id: String, _ status: String = idle, name: String? = "Checkout page", parent: String? = nil, created: Int = 1_790_000_000, rest: String = "") -> String {
    #"{"id":"\#(id)","sessionId":"\#(parent ?? id)","parentThreadId":\#(parent.map(CodexMessage.json) ?? "null"),"preview":"SECRET prompt","ephemeral":false,"modelProvider":"openai","model":"gpt-6.1","createdAt":\#(created),"status":\#(status),"cwd":"\#(folder)","cliVersion":"0.179.0","name":\#(name.map(CodexMessage.json) ?? "null"),"turns":[]\#(rest)}"#
  }
  /// A turn ID as Codex makes them, for that time.
  nonisolated static func turn(_ date: Date, _ tail: Int = 1) -> String {
    let time = String(format: "%012llx", Int(date.timeIntervalSince1970 * 1000))
    return "\(time.prefix(8))-\(time.dropFirst(8))-7000-8000-\(String(format: "%012x", tail))"
  }
  nonisolated static func item(_ body: String, _ id: String, thread: String = "one", turn: String, start: Int, end: Int? = nil) -> String {
    #"{"item":{\#(body),"id":"\#(id)","startedAtMs":\#(start),"completedAtMs":\#(end.map(String.init) ?? "null")},"threadId":"\#(thread)","turnId":"\#(turn)",\#(end.map { #""completedAtMs":\#($0)"# } ?? #""startedAtMs":\#(start)"#)}"#
  }
  nonisolated static func run(_ command: String, _ actions: String = #"[{"type":"unknown","command":"x"}]"#) -> String {
    #""type":"commandExecution","command":\#(CodexMessage.json(command)),"cwd":"\#(folder)","status":"inProgress","commandActions":\#(actions),"aggregatedOutput":"SECRET output""#
  }
  nonisolated static func usage(_ total: (Int, Int, Int), _ last: (Int, Int, Int), thread: String = "one", turn: String) -> String {
    func count(_ n: (Int, Int, Int)) -> String { #"{"totalTokens":\#(n.0 + n.2),"inputTokens":\#(n.0),"cachedInputTokens":\#(n.1),"cacheWriteInputTokens":0,"outputTokens":\#(n.2),"reasoningOutputTokens":0}"# }
    return #"{"threadId":"\#(thread)","turnId":"\#(turn)","tokenUsage":{"total":\#(count(total)),"last":\#(count(last)),"modelContextWindow":258400}}"#
  }

  // MARK: Orbit's side

  @MainActor final class Desk {
    let server: Server, adapter: CodexAdapter
    let ahead = Box(0.0), wakes = Box(0), showing = Box(true)
    var reports: [NativeKey: AgentReport] = [:], last = AgentNews()
    init(_ server: Server, _ others: [Server] = [], look: Bool = true) {
      self.server = server
      adapter = CodexAdapter([server.home] + others.map(\.home), projects: { [showing] in showing.value }, wake: { [wakes] in wakes.edit { $0 += 1 } },
                             clock: { [ahead] in Date(timeIntervalSinceNow: ahead.value) })
      if look { self.look(); self.look() }
    }
    var now: Date { Date(timeIntervalSinceNow: ahead.value) }
    @discardableResult func look() -> [AgentReport] {
      settle(0.02)
      let new = get { [adapter] in await adapter.changes() }
      for report in new { reports[report.key!] = report }
      if let news = get({ [adapter] in await adapter.news() }) { last = news }
      return new
    }
    /// A check without a page open: Orbit asks for changes only, and for news when it's called. Gives how often it was.
    func glance() -> Int {
      let before = wakes.value
      settle(0.05)
      for _ in 0..<2 { for report in get({ [adapter] in await adapter.changes() }) { reports[report.key!] = report } }
      settle(0.02)
      return wakes.value - before
    }
    func key(_ id: String = "one") -> NativeKey { CodexAdapter.key(id, in: server.home) }
    func state(_ id: String = "one") -> AgentSession.State? { reports[key(id)]?.state?.value }
    func details(_ id: String = "one") -> AgentDetails? { last.details[key(id)] }
    var card: AgentAsk? { last.asks.first }
    func close() { _ = get { [adapter] in await adapter.close() }; server.stop() }
  }

  static func wait(_ seconds: TimeInterval = 3, _ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002)) }
    return done()
  }
  static func settle(_ seconds: TimeInterval = 0.05) { _ = wait(seconds) { false } }
  static func get<T: Sendable>(_ value: @escaping @Sendable () async -> T) -> T {
    var result: T?
    Task { @MainActor in result = await value() }
    _ = wait(10) { result != nil }
    return result!
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    signal(SIGPIPE, SIG_IGN)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    for (name, part) in [("words", words), ("messages", messages), ("connection", wire), ("facts", facts), ("states", states), ("quiet joining", joins), ("commands", commands), ("times", times),
                         ("cards", cards), ("open only", openOnly), ("links", links), ("guards", guards), ("floods", floods), ("the end of a card", ends), ("calls", calls), ("late and doubled", late), ("a number used twice", reused), ("restart", restart),
                         ("two homes", homes), ("many", many), ("silence", silence), ("workspace", workspace), ("one row each", once), ("the switch", connect)] as [(String, () throws -> Void)] {
      let before = (passed, failures)
      try part()
      print("PART \(name): \(passed - before.0) passed, \(failures - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS Codex's sessions, requests and what stays out")
  }

  // MARK: Reading

  static func words() {
    for (command, plain) in [
      ("/bin/zsh -lc 'npm run build'", "npm run build"), (#"/bin/zsh -lc "npm run build""#, "npm run build"), ("bash -lc ls", "bash -lc ls"), ("/tmp/evil/zsh -lc 'x'", "/tmp/evil/zsh -lc 'x'"), ("/opt/homebrew/bin/bash -lc 'x'", "/opt/homebrew/bin/bash -lc 'x'"), ("/bin/bash -lc ls", "ls"), ("/bin/bash -c 'a && b'", "a && b"),
      (#"/bin/zsh -lc 'echo '"'"'hi'"'"''"#, "echo 'hi'"), (#"/bin/zsh -lc 'it'\''s'"#, "it's"), (#"/bin/zsh -lc "a \"b\" \$c""#, #"a "b" $c"#),
      // Any other shape stays whole.
      // To Swift a quote and a mark on it are one other character. To the shell the quote ends there, and the rest runs.
      ("/bin/zsh -lc 'ls '\u{301}; touch x '", "/bin/zsh -lc 'ls '\u{301}; touch x '"), ("/bin/zsh -lc \"ls \"\u{1F3FB}; touch x \"", "/bin/zsh -lc \"ls \"\u{1F3FB}; touch x \""), ("/bin/zsh -lc 'ls '\u{200D}\n'x'", "/bin/zsh -lc 'ls '\u{200D}\n'x'"),
      ("/bin/zsh -lc \"a\\\nb\"", "/bin/zsh -lc \"a\\\nb\""), ("/bin/zsh -lc 'ls é'", "ls é"), ("/bin/zsh -lc \"ls 'e\u{301}'\"", "ls 'e\u{301}'"),
      ("/bin/zsh -lc 'npm test' extra", "/bin/zsh -lc 'npm test' extra"), (#"/bin/zsh -lc "$(rm x)""#, #"/bin/zsh -lc "$(rm x)""#), ("/bin/zsh -lc 'open", "/bin/zsh -lc 'open"),
      ("/bin/zsh -lc \"echo \\\"\u{E33}\\\" ; touch made ; echo \\\"x'\\\"\"", "echo \"\u{E33}\" ; touch made ; echo \"x'\""), // each quote as the shell reads it
      ("/bin/zsh -lc =ls", "/bin/zsh -lc =ls"), ("/bin/zsh -lc ''=ls", "/bin/zsh -lc ''=ls"), ("/bin/zsh -lc a=b", "a=b"), // zsh would look for ls
      ("/bin/zsh -lc ls; rm x", "/bin/zsh -lc ls; rm x"), ("npm test", "npm test"), ("/bin/zsh -lc ''", "/bin/zsh -lc ''"), ("evil -lc 'x'", "evil -lc 'x'"),
    ] { check(CodexAdapter.plain(command) == plain, "the command inside \(command)") }
    check(CodexAdapter.version("orbit/0.179.0 (Mac OS 27.3.0; arm64) unknown") == "0.179.0" && CodexAdapter.version("x") == nil, "the server's version")
    check([300, 10_080, 60, 1440, 90].map(CodexAdapter.window) == ["5 hours", "7 days", "1 hour", "1 day", "90 minutes"], "the names of the limits")
    let now = Date()
    check(CodexAdapter.start(of: turn(now), before: now) == Int(now.timeIntervalSince1970 * 1000), "a turn's start is in its ID")
    check(CodexAdapter.start(of: turn(now + 60), before: now) == nil && CodexAdapter.start(of: UUID().uuidString, before: now) == nil && CodexAdapter.start(of: "x", before: now) == nil, "no start from any other ID")
    func item(_ body: String) -> String? { CodexMessage(Array(#"{"method":"item/started","params":{"item":{"id":"i",\#(body)}}}"#.utf8))?.item.flatMap(CodexAdapter.words) }
    for (body, words) in [
      (run("/bin/zsh -lc 'cargo test'"), "Run cargo test"), (run("/bin/zsh -lc 'a\nb'"), "Run a …"), (run("cat x", #"[{"type":"read","command":"cat x","name":"limiter.rs","path":"/a/limiter.rs"}]"#), "Read limiter.rs"),
      (run("rg x", #"[{"type":"search","command":"rg x","query":"SECRET","path":null}]"#), "Search"), (run("ls", #"[{"type":"listFiles","command":"ls","path":null}]"#), "List files"),
      (run("rg x && rm y", #"[{"type":"search","command":"rg x"},{"type":"unknown","command":"rm y"}]"#), "Run rg x && rm y"),
      (#""type":"fileChange","changes":[{"path":"/a/b/limiter.rs","kind":{"type":"update","move_path":null},"diff":"SECRET"}]"#, "Edit limiter.rs"),
      (#""type":"fileChange","changes":[{"path":"/a/new.rs","kind":{"type":"add"},"diff":""},{"path":"/a/c","kind":{"type":"delete"},"diff":""}]"#, "Write new.rs and 1 more"),
      (#""type":"mcpToolCall","server":"s","tool":"find_issue","arguments":{"q":"SECRET"}"#, "find_issue"), (#""type":"webSearch","query":"SECRET""#, "Search"),
    ] as [(String, String)] { check(item(body) == words, "the words \(words), not \(item(body) ?? "nothing")") }
    check(item(#""type":"agentMessage","text":"SECRET""#) == nil && item(#""type":"reasoning","summary":["SECRET"]"#) == nil && item(#""type":"later""#) == nil, "a message isn't an action")
  }

  static func messages() {
    func read(_ text: String) -> CodexMessage? { CodexMessage(Array(text.utf8)) }
    let secrets = [
      #"{"method":"item/completed","params":{"item":{"type":"agentMessage","id":"m","text":"SECRET"},"threadId":"one","turnId":"t","completedAtMs":5}}"#,
      #"{"method":"item/started","params":{"item":{"type":"userMessage","id":"u","content":[{"type":"text","text":"SECRET"}]},"threadId":"one","turnId":"t"}}"#,
      #"{"method":"item/completed","params":{"item":{\#(run("ls")),"id":"c"},"threadId":"one"}}"#,
      #"{"id":3,"result":{"thread":\#(thread("one"))}}"#,
      #"{"method":"item/fileChange/patchUpdated","params":{"threadId":"one","turnId":"t","itemId":"i","changes":[{"path":"/a","kind":{"type":"add"},"diff":"SECRET"}]}}"#,
      #"{"method":"turn/completed","params":{"threadId":"one","turn":{"id":"t","items":[{"type":"agentMessage","id":"m","text":"SECRET"}]}}}"#,
    ]
    for text in secrets { check(read(text).map { !String(reflecting: $0).contains("SECRET") } == true, "no message text is kept: \(text.prefix(60))") }
    check(read(#"{"id":"7","method":"x","params":{}}"#)?.id == .text("7") && read(#"{"id":7,"method":"x","params":{}}"#)?.id == .number(7), "a number and a text stay apart")
    check(CodexMessage.ID.text("a\"b").json == #""a\"b""# && CodexMessage.ID.number(0).json == "0", "an ID goes back as it came")
    for text in ["", "{", "[]", "null", "7", #"{"method":"x"} x"#, #"{"method":"a","method":"b"}"#, #"{"method":"x","params":{"threadId":"a","threadId":"b"}}"#, #"{"params":{}}"#,
                 #"{"method":"x","params":{"cwd":"\ud800"}}"#, #"{"method":"x","params":"# + String(repeating: "[", count: 5000), "\u{0}"] { check(read(text) == nil, "refused: \(text.prefix(40))") }
    let odd = read(#"{"method":"thread/tokenUsage/updated","params":{"threadId":7,"tokenUsage":{"total":{"totalTokens":1e300,"inputTokens":-1,"cachedInputTokens":0,"outputTokens":0},"last":[],"modelContextWindow":"x"},"status":{"type":"later"}}}"#)
    check(odd != nil && odd?.total == nil && odd?.last == nil && odd?.room == nil && odd?.status == nil && odd?.threadID == nil, "values that can't be are left out")
    let more = read(#"{"method":"r","id":0,"params":{"threadId":"one","newThing":{"a":1},"nothing":null}}"#)
    check(more?.others == ["newThing"], "what Orbit doesn't know is noticed")
  }

  // MARK: The connection

  static func wire() {
    func pipe(_ name: String, _ set: (Server) -> Void = { _ in }) -> (Server, CodexPipe, Caller) {
      let server = Server(name)
      set(server)
      let pipe = CodexPipe(CodexAdapter.socket(in: server.home)!)!
      _ = wait { server.callers.value.count == 1 }
      settle(0.03)
      return (server, pipe, server.callers.value[0])
    }
    func texts(_ pipe: CodexPipe) -> [String] {
      var all: [String] = [], quiet = 0
      while quiet < 30 { settle(0.004); let new = pipe.read().map { String(decoding: $0, as: UTF8.self) }; all += new; quiet = new.isEmpty ? quiet + 1 : 0 }
      return all
    }
    // The system's own name service is another user's program on every Mac. Orbit hangs up before it says a word.
    let other = "/var/run/mDNSResponder", joined = ChatChannel.open(other, with: { Darwin.connect($0, $1, $2) })
    var user = uid_t.max, group = gid_t.max
    check(joined.map { getpeereid($0, &user, &group) } == 0 && user != getuid(), "another user's program can be reached")
    if let joined { Darwin.close(joined) }
    check(CodexPipe(other) == nil, "but nothing is asked of it")

    var (server, line, caller) = pipe("w1")
    check(!line.send(Array("early".utf8)) && line.isOpen, "nothing is said before the way is open")
    _ = texts(line)
    check(line.send(Array(#"{"method":"hi"}"#.utf8)), "then it's sent")
    let long = String(repeating: "x", count: 70_000)
    check(line.send(Array(#"{"method":"\#(long)"}"#.utf8)) && wait { caller.heard.value.count == 2 } && caller.heard.value == ["hi", long], "short and long ones arrive whole")
    caller.say("a"); caller.say(String(repeating: "b", count: 300)); caller.say(long)
    check(texts(line).map(\.count) == [1, 300, 70_000], "all three lengths are read")
    for byte in Server.frame(Array("slow".utf8)) { caller.put([byte]); check(line.isOpen, "half a message waits"); _ = byte }
    check(texts(line) == ["slow"], "a message in pieces")
    caller.say(String(repeating: "c", count: CodexPipe.messageLimit + 1)); caller.say("next")
    var got: [String] = []
    _ = wait { got += line.read().map { String(decoding: $0, as: UTF8.self) }; return !got.isEmpty }
    check(got == ["next"], "one that's far too long is dropped, the next one isn't")
    caller.put(Server.frame(Array("one ".utf8), first: 0x01) + Server.frame(Array("message".utf8), first: 0x80)); caller.say("after")
    check(texts(line) == ["after"], "a message in parts is dropped, the next one isn't")
    caller.put(Server.frame(Array("p".utf8), first: 0x89)); caller.say("z")
    check(texts(line) == ["z"] && wait { caller.heard.value.last == "frame 10" }, "a ping is answered")
    caller.put(Server.frame([], first: 0x88))
    check(texts(line).isEmpty && !line.isOpen, "a goodbye ends it")
    server.stop()
    for (i, (bytes, what)) in [(Server.frame([1], first: 0x82), "bytes instead of text"), ([0x81, 0x81, 0, 0, 0, 0, 1], "a masked message"), (Server.frame([97], first: 0xC1), "an extension nobody agreed on"),
                          (Server.frame([97], first: 0x80), "an end without a start"), ([0x81, 127, 255, 0, 0, 0, 0, 0, 0, 0], "an impossible length"), ([0x89, 126, 1, 0], "a ping that's too long")].enumerated() {
      (server, line, caller) = pipe("x\(i)")
      _ = texts(line)
      caller.put(bytes)
      check(texts(line).isEmpty && !line.isOpen, "\(what) ends it")
      server.stop()
    }
    for (i, head) in ["HTTP/1.1 200 OK\r\n\r\n", "HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: wrong\r\n\r\n", String(repeating: "x", count: 20_000)].enumerated() {
      (server, line, caller) = pipe("y\(i)") { $0.head.value = head }
      check(texts(line).isEmpty && !line.isOpen, "a wrong greeting ends it: \(head.prefix(30).debugDescription)")
      server.stop()
    }
    let gone = Server("w2")
    gone.stop()
    check(CodexAdapter.socket(in: gone.home) == nil, "a link to nothing is no server")
    chmod(ProcessInfo.processInfo.environment["TMPDIR"]!, 0o700)
    let file = gone.home + "/file"
    FileManager.default.createFile(atPath: file, contents: Data())
    unlink(gone.home + "/app-server-control/app-server-control.sock"); symlink(file, gone.home + "/app-server-control/app-server-control.sock")
    check(CodexAdapter.socket(in: gone.home) == nil, "a file is no server")
  }

  // MARK: Facts

  static func facts() {
    let server = Server("f")
    server.threads.value = ["one": thread("one")]
    server.limits.value = #"{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","primary":{"usedPercent":28,"windowDurationMins":300,"resetsAt":\#(Int(Date().timeIntervalSince1970) + 3600)},"secondary":{"usedPercent":61,"windowDurationMins":10080,"resetsAt":null},"credits":null},"rateLimitsByLimitId":null,"accountId":"SECRET"}"#
    let desk = Desk(server)
    defer { desk.close() }
    check(desk.state() == .yourTurn && desk.details()?.title == "Checkout page" && desk.details()?.project == "storefront" && desk.details()?.model == "gpt-6.1", "title, project and model of a session that was there before")
    check(desk.reports[desk.key()]?.process == nil && desk.reports[desk.key()]?.started?.value == Date(timeIntervalSince1970: 1_790_000_000), "it began when Codex says, and names no process")
    check(desk.details()?.input == nil && desk.details()?.rate == nil && desk.details()?.contextUsed == nil && desk.details()?.turnStarted == nil, "nothing is made up before Codex says it")
    check(desk.last.limits.map(\.window) == ["5 hours", "7 days"] && desk.last.limits.map(\.used) == [28, 61] && desk.last.limits[0].resets != nil && desk.last.limits[1].resets == nil, "the limits as reported")
    let start = Date(timeIntervalSinceNow: -10), at = Int(start.timeIntervalSince1970 * 1000), first = turn(start)
    server.status("one", busy)
    desk.look()
    check(desk.state() == .working, "working")
    server.tell("item/completed", item(#""type":"reasoning","summary":["SECRET"]"#, "r", turn: first, start: at + 100, end: at + 1500), thread: "one")
    server.tell("item/started", item(run("/bin/zsh -lc 'cargo test'"), "c1", turn: first, start: at + 2000), thread: "one")
    desk.look()
    check(desk.details()?.action == "Run cargo test" && desk.details()?.turnStarted == at / 1000, "the action and the turn's start")
    check(desk.reports[desk.key()]?.turnStarted?.value == Date(timeIntervalSince1970: Double(at) / 1000), "the row has the turn's start too")
    server.tell("item/completed", item(run("/bin/zsh -lc 'cargo test'"), "c1", turn: first, start: at + 2000, end: at + 4000), thread: "one")
    server.tell("thread/tokenUsage/updated", usage((1000, 600, 50), (1000, 600, 50), turn: first), thread: "one")
    desk.look()
    check(desk.details()?.action == nil, "a tool that ended is no action")
    check(desk.details()?.input == 400 && desk.details()?.cache == 600 && desk.details()?.output == 50, "input is what was read new, the cache apart")
    check(desk.details()?.context == 258_400 && desk.details()?.contextUsed == 1050 && desk.last.spent == 1050, "the context, and what was used")
    check(desk.details()?.rate == nil, "no rate for a request whose start Orbit can't be sure of")
    // The next request to the model: from the tool's end at 4000 to its reply at 6000, 80 tokens.
    server.tell("item/completed", item(#""type":"agentMessage","text":"SECRET""#, "m", turn: first, start: at + 5000, end: at + 6000), thread: "one")
    server.tell("thread/tokenUsage/updated", usage((3000, 2000, 130), (2000, 1400, 80), turn: first), thread: "one")
    desk.look()
    check(desk.details()?.rate == 40 && desk.last.spent == 2080 && desk.details()?.input == 1000 && desk.details()?.contextUsed == 2080, "real tokens over real time: \(desk.details()?.rate ?? -1)")
    server.status("one", idle)
    desk.look()
    check(desk.state() == .yourTurn && desk.details()?.rate == nil && desk.details()?.turnStarted == nil && desk.details()?.output == 130, "at rest the numbers stay, the rate and the clock go")
    // A whole turn whose first request Orbit sees from its start: 2 s, 100 tokens.
    let next = turn(start + 5, 2), then = at + 5000
    server.status("one", busy)
    desk.look()
    server.tell("item/started", item(run("ls"), "c2", turn: next, start: then + 2000), thread: "one")
    server.tell("item/completed", item(run("ls"), "c2", turn: next, start: then + 2000, end: then + 2500), thread: "one")
    server.tell("thread/tokenUsage/updated", usage((5000, 4000, 230), (2000, 2000, 100), turn: next), thread: "one")
    desk.look()
    check(desk.details()?.rate == 50 && desk.last.spent == 2100, "the turn's first request counts from the turn's start: \(desk.details()?.rate ?? -1)")
    // A turn whose first request left no times: the second isn't taken for the first.
    let third = turn(start + 8, 3)
    server.status("one", idle); server.status("one", busy)
    server.tell("thread/tokenUsage/updated", usage((5100, 4000, 240), (100, 0, 10), turn: third), thread: "one")
    server.tell("item/started", item(run("ls"), "c3", turn: third, start: at + 9000), thread: "one")
    server.tell("thread/tokenUsage/updated", usage((5200, 4000, 250), (100, 0, 10), turn: third), thread: "one")
    desk.look()
    check(desk.details()?.rate == nil, "no rate from a start that isn't its own")
    server.tell("item/started", item(#""type":"fileChange","changes":[{"path":"\#(folder)/src/limiter.rs","kind":{"type":"update","move_path":null},"diff":"SECRET"}]"#, "e", turn: third, start: then + 3000), thread: "one")
    server.tell("thread/name/updated", #"{"threadId":"one","threadName":"New name"}"#)
    server.tell("thread/settings/updated", #"{"threadId":"one","threadSettings":{"model":"gpt-6.1-mini","cwd":"/","collaborationMode":{"settings":{"developer_instructions":"SECRET"}}}}"#, thread: "one")
    server.tell("account/rateLimits/updated", #"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":29,"windowDurationMins":300,"resetsAt":null},"secondary":null}}"#)
    server.tell("account/rateLimits/updated", #"{"rateLimits":{"limitId":"codex_other","primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":null},"secondary":null}}"#)
    desk.look()
    check(desk.details()?.action == "Edit limiter.rs" && desk.details()?.title == "New name" && desk.details()?.model == "gpt-6.1-mini" && desk.reports[desk.key()]?.model?.value == "gpt-6.1-mini", "a new name, model and action")
    check(Dictionary(uniqueKeysWithValues: desk.last.limits.map { ($0.window, $0.used) }) == ["5 hours": 29, "7 days": 61], "a sparse update changes only what it has, and another limit nothing")
    server.tell("thread/name/updated", #"{"threadId":"one"}"#)
    desk.look()
    check(desk.details()?.title == "storefront", "without a name, the folder's")
    desk.showing.value = false
    desk.look()
    check(desk.details()?.project == nil && desk.details()?.title == nil && desk.reports[desk.key()]?.project == nil, "folder names switched off")
    desk.showing.value = true
    server.tell("thread/name/updated", CodexMessage.json(["x"]).replacingOccurrences(of: #"["x"]"#, with: #"{"threadId":"one","threadName":"A\u202Eb\nc\#(String(repeating: "d", count: 300))"}"#))
    desk.look()
    check(desk.details()?.valid == true && desk.details()?.title?.count == 120 && desk.details()?.title?.hasPrefix("Ab c") == true, "a hostile name becomes one plain line")
    check(!String(reflecting: desk.last).contains("SECRET") && !String(reflecting: desk.reports).contains("SECRET"), "nothing of what was said is anywhere")
    check(desk.wakes.value == 0, "none of it woke Orbit")
  }

  static func states() {
    let server = Server("s")
    server.threads.value = ["one": thread("one", busy), "side": thread("side", busy, rest: "").replacingOccurrences(of: #""ephemeral":false"#, with: #""ephemeral":true"#)]
    let desk = Desk(server)
    defer { desk.close() }
    check(desk.state() == .working && desk.state("side") == nil, "one that worked before Orbit came, and a passing one stays out")
    server.status("one", waits); desk.look()
    check(desk.state() == .waiting, "needs you")
    server.status("one", busy); desk.look()
    check(desk.state() == .working, "and works on")
    server.status("one", #"{"type":"active","activeFlags":["waitingOnUserInput"]}"#); desk.look()
    check(desk.state() == .waiting, "a question needs you too")
    server.status("one", #"{"type":"systemError"}"#); desk.look()
    check(desk.state() == .waiting, "so does an error")
    server.status("one", #"{"type":"later"}"#); desk.look()
    check(desk.state() == .waiting, "a state Orbit doesn't know changes nothing")
    server.status("one", idle)
    check(desk.look().count == 1 && desk.state() == .yourTurn, "your turn")
    check(desk.look().isEmpty, "nothing new, nothing said")
    // A new session, and a helper of the first one.
    server.threads.edit { $0["two"] = thread("two", name: "Second"); $0["kid"] = thread("kid", busy, name: "Helper", parent: "one") }
    server.tell("thread/started", #"{"thread":\#(thread("two", name: "Second"))}"#)
    server.tell("thread/started", #"{"thread":\#(thread("kid", busy, name: "Helper", parent: "one"))}"#)
    desk.look()
    check(desk.state("two") == .yourTurn && desk.state("kid") == nil && desk.details("kid") == nil, "a new session gets a row, a helper doesn't")
    server.status("kid", waits); desk.look()
    check(desk.state() == .waiting, "a helper that asks makes its session need you")
    server.status("kid", idle); desk.look()
    check(desk.state() == .yourTurn, "until it's answered")
    // One that was opened again is only known by its state.
    server.threads.edit { $0["old"] = thread("old", busy, name: "Old") }
    server.status("old", busy)
    desk.look(); desk.look()
    check(desk.state("old") == .working && desk.details("old")?.title == "Old", "one that's opened again")
    server.status("two", #"{"type":"notLoaded"}"#)
    server.tell("thread/closed", #"{"threadId":"two"}"#)
    server.threads.edit { $0["two"] = nil }
    desk.look()
    check(desk.state("two") == .ended && desk.reports[desk.key("two")]?.ended?.estimated == false && desk.last.details[desk.key("two")] == nil, "ended when Codex lets go of it")
    let end = desk.reports[desk.key("two")]!.ended!.value
    server.threads.edit { $0["two"] = thread("two") }
    server.status("two", busy)
    desk.look(); desk.look()
    check(desk.state("two") == .working && desk.reports[desk.key("two")]!.started!.value > end, "back again, as a new run")
    check(get { [adapter = desk.adapter] in await adapter.snapshot() }?.count == 3, "all that's true now")
    server.stop()
    desk.look(); desk.ahead.value = 100; desk.look()
    check(desk.state() == .ended && desk.state("old") == .ended && desk.reports[desk.key()]?.ended?.estimated == true, "without a server its sessions are over")
    check(get { [adapter = desk.adapter] in await adapter.snapshot() }?.isEmpty == true, "and there are none")
  }

  static func joins() {
    let server = Server("j")
    server.threads.value = ["one": thread("one"), "two": thread("two", busy)]
    let desk = Desk(server)
    defer { desk.close() }
    let callers = server.callers.value
    check(callers.count == 2, "two connections")
    check(callers.allSatisfy { $0.joined.value == ["two"] }, "only the one that works is joined")
    server.status("one", busy); desk.look()
    server.status("two", idle); desk.look(); settle()
    check(callers.allSatisfy { $0.joined.value == ["one"] }, "joined when it works, left when it rests")
    let said = Set(callers.flatMap(\.heard.value))
    check(said == ["initialize", "initialized", "thread/loaded/list", "account/rateLimits/read", "thread/read", "thread/resume", "thread/unsubscribe"], "Orbit says nothing else, and joins without the history: \(said.sorted())")
    let used = Set(CodexMessage.wanted), quiet = callers.map(\.refuses.value)
    check(quiet[0].isDisjoint(with: used) && quiet[1].isSuperset(of: used) && quiet.allSatisfy { !$0.contains("serverRequest/resolved") }, "the second connection refuses all facts")
    for stream in ["item/agentMessage/delta", "item/reasoning/textDelta", "item/reasoning/summaryTextDelta", "item/commandExecution/outputDelta", "item/plan/delta", "item/fileChange/outputDelta", "turn/completed", "command/exec/outputDelta", "thread/realtime/transcript/delta"] {
      check(quiet.allSatisfy { $0.contains(stream) }, "refused: \(stream)")
    }
    for i in 0..<200 { server.tell("item/started", item(run("ls \(i)"), "c\(i)", turn: turn(Date()), start: 1), thread: "one") }
    settle(0.2)
    check(desk.wakes.value == 0, "200 events don't wake Orbit")
    desk.look()
    check(desk.details()?.action == "Run ls 199" && desk.wakes.value == 0, "they wait for the check")
    server.ask("0", command, params("ls"), thread: "one")
    check(wait { desk.wakes.value == 1 }, "a request wakes it, once")
    settle()
    check(desk.wakes.value == 1, "and only once")
    _ = get { [adapter = desk.adapter] in await adapter.rest() }
    settle()
    check(server.callers.value.allSatisfy { recv($0.fd, nil, 0, MSG_PEEK | MSG_DONTWAIT) == 0 }, "behind a locked screen Orbit hangs up")
    server.callers.value = []
    desk.look(); desk.look()
    check(desk.state() == .working && server.callers.value.count == 2 && desk.last.asks.count == 1, "then it connects again, and the open request is back")
    // 105 tokens, then 900 while Orbit is away, then a request of 110.
    server.tell("thread/tokenUsage/updated", usage((100, 0, 5), (100, 0, 5), turn: turn(Date())), thread: "one"); desk.look()
    let first = desk.last.spent
    _ = get { [adapter = desk.adapter] in await adapter.rest() }
    desk.look(); desk.look()
    server.tell("thread/tokenUsage/updated", usage((1100, 0, 15), (100, 0, 10), turn: turn(Date())), thread: "one"); desk.look()
    check(first == 105 && desk.last.spent == 110, "tokens used while Orbit was away aren't counted: \(first), \(desk.last.spent)")
  }

  static func commands() {
    let desk = waiting("c0") { $0.threads.edit { $0["kid"] = thread("kid", busy, parent: "one") } }, now = Int(Date().timeIntervalSince1970 * 1000) - 9000, one = turn(Date())
    func say(_ id: String, _ text: String, _ status: String = "inProgress", source: String = "agent", at: Int = 0, thread: String = "one") {
      let isOver = status != "inProgress"
      desk.server.tell(isOver ? "item/completed" : "item/started", item(#""type":"commandExecution","command":\#(CodexMessage.json("/bin/zsh -lc '\(text)'")),"cwd":"\#(folder)","status":"\#(status)","source":"\#(source)","commandActions":[],"aggregatedOutput":"SECRET output""#, id, thread: thread, turn: one, start: now + at, end: isOver ? now + at : nil), thread: thread)
    }
    var list: [AgentCommand] { desk.look(); return desk.last.commands[desk.key()] ?? [] }
    say("a", "cargo test"); say("mine", "echo typed", source: "userShell"); say("write", "x", source: "unifiedExecInteraction"); say("kids", "ls", thread: "kid")
    var all = list
    check(all.map(\.text) == ["cargo test"] && all.first?.ended == nil && all.first?.failed == false && all.first?.cut == false && abs((all.first?.started.timeIntervalSince1970 ?? 0) * 1000 - Double(now)) < 2, "a running command and its start, only the agent's own")
    check(desk.last.commands.count == 1, "none for a helper")
    say("a", "cargo test", "failed", source: "unifiedExecStartup", at: 2000)
    all = list
    check(all.count == 1 && all.first?.failed == true && all.first?.ended.map { abs($0.timeIntervalSince1970 * 1000 - Double(now + 2000)) < 2 } == true, "it failed, because Codex says so")
    say("no", "rm x"); say("no", "rm x", "declined", at: 1)
    check(list.map(\.id) == ["a"], "a refused one goes")
    for (i, id) in ["b", "c", "d"].enumerated() { say(id, "step \(id)", at: 2100 + i); say(id, "step \(id)", "completed", at: 2200 + i) }
    say("e", "sleep 1", at: 3000); say("f", "sleep 2", at: 3001)
    all = list
    check(all.map(\.id) == ["b", "c", "d", "e", "f"] && all.map(\.failed) == Array(repeating: false, count: 5) && all.filter { $0.ended == nil }.map(\.id) == ["e", "f"], "every running one and the last three that ended, oldest first")
    for i in 0..<9 { say("r\(i)", "wait \(i)", at: 3010 + i) }
    check(list.map(\.id) == ["b", "c", "d"] + (1..<9).map { "r\($0)" }, "at most the newest eight that run")
    say("g", "echo \u{202E}" + String(repeating: "x", count: 9000), at: 3002)
    check(wait { list.last?.cut == true } && list.last.map { $0.cut && !$0.text.unicodeScalars.contains(where: \.isHidden) } == true, "a long one says it's cut, and nothing in it is hidden")
    check(desk.wakes.value == 0 && !String(reflecting: desk.last).contains("SECRET"), "no wake for any of them, and no output")
    desk.server.status("one", idle)
    check(list.map(\.id) == ["b", "c", "d"], "when the turn ends, those without an end go and the last three stay")
    desk.close()
  }

  /// Codex names a command before it asks about it. Its time counts from the answer, or isn't known.
  static func times() {
    // In a deep folder little of a cut path is shown, so its length alone doesn't give it away.
    let deep = folder + String(repeating: "/" + String(repeating: "p", count: 60), count: 3)
    for (i, name) in ["b", String(repeating: "a/", count: 4000) + "b"].enumerated() {
      let desk = waiting("g\(i + 5)") { $0.threads.edit { $0["one"] = $0["one"]!.replacingOccurrences(of: #""cwd":"\#(folder)""#, with: #""cwd":"\#(deep)""#) } }
      desk.server.tell("item/started", item(#""type":"fileChange","changes":[{"path":"\#(deep)/\#(name)","kind":{"type":"update","move_path":null},"diff":""}]"#, "f", turn: turn(Date()), start: 1), thread: "one")
      let card = asked(desk, "0", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1}"#)
      check(card != nil && card?.answers.contains(.allow) == (i == 0), i == 0 ? "a whole path in a deep folder can be allowed" : "one that was cut can't")
      desk.close()
    }
    let desk = waiting("t0"), begun = turn(Date())
    defer { desk.close() }
    func now() -> Int { Int(Date().timeIntervalSince1970 * 1000) }
    func start(_ id: String) {
      desk.server.tell("item/started", item(run("/bin/zsh -lc './\(id)'"), id, turn: begun, start: now() - 5000), thread: "one")
      desk.look()
    }
    func end(_ id: String) -> AgentCommand? {
      desk.server.tell("item/completed", item(run("./\(id)").replacingOccurrences(of: "inProgress", with: "completed"), id, turn: begun, start: 1, end: now()), thread: "one")
      _ = wait { desk.look(); return one(id)?.ended != nil }
      return one(id)
    }
    func one(_ id: String) -> AgentCommand? { desk.last.commands[desk.key()]?.first { $0.id == id } }
    start("a")
    let card = asked(desk, "0", params("./a", item: "a"))
    check(one("a").map { $0.asked && $0.time(at: Date()) == nil } == true, "while you are asked, no time")
    check(card.map { desk.adapter.answer($0.id, .allow) } == true, "Allow")
    desk.server.resolve("0", thread: "one"); desk.server.status("one", busy); desk.look()
    check(one("a")?.time(at: Date()).map { $0 < 2 } == true, "it runs from the answer")
    let a = end("a")
    check(a?.time(at: Date()).map { $0 < 2 } == true && a.map { $0.ended!.timeIntervalSince($0.started) > 4 } == true, "and that is how long it took")
    start("b")
    _ = asked(desk, "1", params("./b", item: "b"))
    desk.server.resolve("1", thread: "one"); desk.server.status("one", busy); desk.look()
    let b = end("b")
    check(b?.ended != nil && b?.asked == true && b?.time(at: Date()) == nil, "answered in the terminal: no time")
    start("c")
    let c = end("c")
    check(c?.asked == false && c?.time(at: Date()).map { $0 > 4 && $0 < 8 } == true, "nobody was asked: from its start")
  }

  // MARK: Requests

  nonisolated static let command = "item/commandExecution/requestApproval", edit = "item/fileChange/requestApproval"
  nonisolated static let choices = #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["npm","run","build"]}},"cancel"]"#
  nonisolated static func params(_ text: String?, _ rest: String = "", offers: String? = choices, thread: String = "one", item: String = "c", cwd: String = folder) -> String {
    #"{"kind":"command","threadId":"\#(thread)","turnId":"t","itemId":"\#(item)","startedAtMs":\#(Int(Date().timeIntervalSince1970 * 1000) - 2000),"environmentId":"local","reason":"Builds it","command":\#(text.map { CodexMessage.json("/bin/zsh -lc '\($0)'") } ?? "null"),"cwd":"\#(cwd)","commandActions":[],"proposedExecpolicyAmendment":["npm"]\#(offers.map { #","availableDecisions":\#($0)"# } ?? "")\#(rest)}"#
  }
  /// A session that waits, with whatever is asked.
  static func waiting(_ name: String, _ set: (Server) -> Void = { _ in }) -> Desk {
    let server = Server(name)
    server.threads.value = ["one": thread("one", busy)]
    set(server)
    let desk = Desk(server)
    settle(0.02)
    return desk
  }
  static func asked(_ desk: Desk, _ number: String, _ body: String, thread: String = "one") -> AgentAsk? { asked(desk, number, command, body, thread: thread) }
  static func asked(_ desk: Desk, _ number: String, _ method: String, _ body: String, thread: String = "one") -> AgentAsk? {
    let old = Set(desk.last.asks.map(\.id))
    desk.server.status(thread, waits)
    desk.server.ask(number, method, body, thread: thread)
    settle(0.03)
    desk.look()
    return desk.last.asks.first { !old.contains($0.id) }
  }
  static func said(_ desk: Desk) -> [String] { settle(0.04); defer { desk.server.answers.value = [] }; return desk.server.answers.value }

  static func cards() {
    let desk = waiting("c")
    defer { desk.close() }
    let card = asked(desk, "0", params("npm run build"))
    check(card?.kind == .command && card?.tool == "commandExecution" && card?.body == "npm run build" && card?.note == "Codex says: “Builds it”" && card?.project == "storefront" && card?.provider == "Codex", "the card says what is asked")
    check(card?.answers == [.allow, .deny, .always] && card?.always == "Commands that start with “npm run build”, in every project that uses this Codex folder, and outside Codex’s sandbox", "its answers, and the exact rule")
    check(card.map { abs($0.asked.timeIntervalSinceNow + 2) < 1 } == true && card?.key == desk.key() && desk.state() == .waiting, "the clock starts when Codex asked, on the session's row")
    check(desk.adapter.answer(card!.id, .allow) && said(desk) == [#"{"id":0,"result":{"decision":"accept"}}"#], "allow")
    desk.look()
    check(desk.last.asks.isEmpty && desk.state() == .working && desk.reports[desk.key()]?.state?.estimated == true, "sent, which is only likely working")
    desk.server.resolve("0", thread: "one"); desk.server.status("one", busy); desk.look()
    check(desk.reports[desk.key()]?.state?.estimated == false, "until Codex says so")
    let second = asked(desk, "1", params("npm run build"))!
    check(desk.adapter.answer(second.id, .deny) && said(desk) == [#"{"id":1,"result":{"decision":"cancel"}}"#], "no, as Codex offers it")
    desk.server.resolve("1", thread: "one"); desk.server.status("one", busy); desk.look()
    let third = asked(desk, #""a\"b""#, params("npm run build"))!
    check(desk.adapter.answer(third.id, .always) && said(desk) == [#"{"id":"a\"b","result":{"decision":{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["npm","run","build"]}}}}"#], "always sends back that rule and no other")
    desk.server.resolve(#""a\"b""#, thread: "one"); desk.server.status("one", busy); desk.look()
    let fourth = asked(desk, "3", params("npm test", offers: #"["accept","decline","cancel"]"#))!
    check(fourth.answers == [.allow, .deny] && fourth.always == nil && desk.adapter.answer(fourth.id, .deny) && said(desk) == [#"{"id":3,"result":{"decision":"decline"}}"#], "no Always without a rule, and decline when it's offered")
    desk.server.resolve("3", thread: "one"); desk.server.status("one", busy); desk.look()
    // Files are named only by the item before.
    let changes = #"[{"path":"\#(folder)/src/a.rs","kind":{"type":"update","move_path":null},"diff":"SECRET"},{"path":"\#(folder)/b.rs","kind":{"type":"delete"},"diff":""},{"path":"c","kind":{"type":"add"},"diff":""},{"path":"\#(folder)/d","kind":{"type":"update","move_path":"\#(folder)/e"},"diff":""}]"#
    desk.server.tell("item/started", item(#""type":"fileChange","changes":\#(changes)"#, "f", turn: turn(Date()), start: 1), thread: "one")
    let files = asked(desk, "4", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1,"reason":null,"grantRoot":null}"#)
    check(files?.kind == .edit && files?.body == "src/a.rs\nDelete b.rs\nAdd c\nMove d to e" && files?.answers == [.allow, .deny] && files?.note == nil, "all files, and what happens to each: \(files?.body ?? "")")
    check(files.map { abs($0.asked.timeIntervalSinceNow) < 2 } == true, "a time that can't be becomes now")
    check(files.map { desk.adapter.answer($0.id, .deny) } == true && said(desk) == [#"{"id":4,"result":{"decision":"decline"}}"#], "no to files")
    desk.server.resolve("4", thread: "one"); desk.server.status("one", busy); desk.look()
    let below = asked(desk, "5", params("ls", cwd: folder + "/api"))
    check(below?.place == "Runs in “api”." && below?.note == "Codex says: “Builds it”" && below?.answers.contains(.allow) == true, "another folder is named")
    check(!String(reflecting: desk.last).contains("SECRET"), "no contents of files")
  }

  static func openOnly() {
    let hidden = "\u{202E}", long = String(repeating: "a", count: 9000)
    let cases: [(String, String, String, (Server) -> Void)] = [
      ("a cut command", command, params(long), { _ in }), ("a long command", command, params(String(repeating: "ab ", count: 1500)), { _ in }),
      ("a hidden character", command, params("ls " + hidden + "x"), { _ in }), ("no command", command, params(nil), { _ in }),
      ("input for a program that runs", command, params("ls").replacingOccurrences(of: #""kind":"command""#, with: #""kind":"writeStdin""#), { _ in }),
      ("network access", command, params("ls", #","networkApprovalContext":{"host":"a.example"}"#), { _ in }), ("more rights", command, params("ls", #","additionalPermissions":{"fileSystem":{}}"#), { _ in }),
      ("a part of a command", command, params("ls", #","approvalId":"x""#), { _ in }), ("something new", command, params("ls", #","later":1"#), { _ in }),
      ("another machine", command, params("ls").replacingOccurrences(of: #""environmentId":"local""#, with: #""environmentId":"far""#), { _ in }),
      ("a folder with a hidden character", command, params("ls", cwd: "/tmp/" + hidden), { _ in }), ("no answers offered", command, params("ls", offers: "[]"), { _ in }),
      ("files Orbit wasn't told of", edit, #"{"threadId":"one","turnId":"t","itemId":"never","startedAtMs":1,"reason":null,"grantRoot":null}"#, { _ in }),
      ("a question", "item/tool/requestUserInput", #"{"threadId":"one","turnId":"t","itemId":"q","questions":[{"question":"SECRET"}]}"#, { _ in }),
      ("a form", "mcpServer/elicitation/request", #"{"threadId":"one","turnId":"t","message":"SECRET"}"#, { _ in }),
      ("an untested version", command, params("ls"), { $0.version.value = "0.181.0" }),
    ]
    for (i, (what, method, body, set)) in cases.enumerated() {
      let desk = waiting("o\(i)", set), card = asked(desk, "0", method, body)
      check(card != nil && card?.answers.isEmpty == true && card?.always == nil, "only Open for \(what)")
      check(card.map { ask in [.allow, .deny, .always].allSatisfy { !desk.adapter.answer(ask.id, $0) } } == true && said(desk).isEmpty, "and no answer goes out for \(what)")
      check(!String(reflecting: desk.last).contains("SECRET") && card.map { !$0.body.isEmpty && !$0.body.unicodeScalars.contains(where: \.isHidden) } == true, "the card shows no more than it may for \(what)")
      desk.close()
    }
    // Why it only opens is said, also behind what is said about the place.
    for (i, (cwd, before)) in [(folder, ""), (folder + "/api", "Runs in “api”. ")].enumerated() {
      let desk = waiting("u\(i)") { $0.version.value = "0.181.0" }, card = asked(desk, "0", params("ls", cwd: cwd))
      check(card?.place == before + "Soltro hasn’t been tried with Codex “0.181.0” yet, so you can only open this." && card?.answers.isEmpty == true, "an untested version is named: \(card?.place ?? "")")
      desk.close()
    }
    // Rules that can't be shown whole, or more than one.
    for (i, offers) in [#"["accept","cancel",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["a"]}},{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["b"]}}]"#, #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["a\u202E"]}}]"#,
                        #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["a\", once. \""]}}]"#, #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["a'b"]}}]"#, #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["a\nb"]}}]"#,
                        #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":[]}}]"#, #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["a"],"more":1}}]"#,
                        #"["accept",{"applyNetworkPolicyAmendment":{"network_policy_amendment":{"host":"a","action":"allow"}}}]"#, #"["accept","acceptForSession"]"#, #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["a",1]}}]"#].enumerated() {
      let desk = waiting("r\(i)"), card = asked(desk, "0", params("ls", offers: offers))
      check(card?.answers.contains(.allow) == true && card?.answers.contains(.always) == false && card?.always == nil && card.map { !desk.adapter.answer($0.id, .always) } == true, "no Always for \(offers)")
      desk.close()
    }
    let spaced = waiting("q"), card = asked(spaced, "0", params("ls", offers: #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["git","commit -m"]}}]"#))
    check(card?.always == "Commands that start with “git 'commit -m'”, in every project that uses this Codex folder, and outside Codex’s sandbox", "where each word of a rule ends can be seen")
    spaced.close()
    let path = waiting("q2"), found = asked(path, "0", params("ls", offers: #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["=ls","-l"]}}]"#))
    check(found?.always == "Commands that start with “'=ls' -l”, in every project that uses this Codex folder, and outside Codex’s sandbox", "a word that zsh would take for a path stands in quotes: \(found?.always ?? "")")
    path.close()
    // Not for a person, or not Orbit's: no card, and above all no reply.
    let desk = waiting("n") { $0.threads.edit { $0["two"] = thread("two") } }
    for (number, method) in [("5", "item/tool/call"), ("6", "account/chatgptAuthTokens/refresh"), ("7", "attestation/generate"), ("8", "later/request")] { desk.server.ask(number, method, #"{"threadId":"one"}"#, thread: "one") }
    for caller in desk.server.callers.value { caller.say(#"{"method":"\#(command)","id":9,"params":\#(params("ls", thread: "two"))}"#); caller.say(#"{"method":"\#(command)","id":10,"params":\#(params("ls", thread: "nobody"))}"#) }
    desk.look()
    check(desk.last.asks.isEmpty && said(desk).isEmpty, "no card and no reply for what isn't Orbit's")
    // Two at once, also from a helper.
    let one = asked(desk, "0", params("ls"))!
    check(!one.answers.isEmpty, "one alone can be answered")
    _ = asked(desk, "1", params("rm x", item: "d"))
    check(desk.last.asks.count == 2 && desk.last.asks.allSatisfy(\.answers.isEmpty) && !desk.adapter.answer(one.id, .allow) && said(desk).isEmpty, "two at once can only be opened")
    desk.server.resolve("1", thread: "one"); desk.look()
    check(desk.last.asks.count == 1 && desk.card?.answers.isEmpty == true, "also when the other one is gone")
    desk.close()
    let family = waiting("k") { $0.threads.edit { $0["kid"] = thread("kid", busy, parent: "one") } }
    let kid = asked(family, "0", params("ls", thread: "kid"), thread: "kid")
    check(kid?.key == family.key() && kid?.answers.isEmpty == true, "a helper's request is on its session's row, and only opens")
    let own = asked(family, "1", params("ls"))
    check(own?.answers.isEmpty == true, "the session's own beside it too")
    family.close()
  }

  static func ends() {
    func gone(_ name: String, _ what: String, _ act: (Desk) -> Void) {
      let desk = waiting(name), card = asked(desk, "0", params("ls"))!, before = desk.wakes.value
      act(desk)
      settle(0.05); desk.look()
      check(desk.last.asks.isEmpty && !desk.adapter.answer(card.id, .allow) && said(desk).isEmpty, "the card goes \(what)")
      if what.contains("answered") { check(desk.wakes.value == before + 1, "and that wakes Orbit once") }
      desk.close()
    }
    gone("e1", "when it's answered in the terminal") { $0.server.resolve("0", thread: "one") }
    gone("e2", "when the server hangs up") { $0.server.open.value = []; $0.server.hangUp() }
    gone("e3", "when the turn ends") { $0.server.status("one", idle) }
    gone("e4", "when the session is closed") { $0.server.tell("thread/closed", #"{"threadId":"one"}"#) }
    gone("e5", "when Orbit's sources close") { desk in _ = get { [adapter = desk.adapter] in await adapter.close() }; desk.last.asks = [] }
    // The answer reaches Orbit's socket, but no check has read it yet.
    let desk = waiting("e6"), card = asked(desk, "0", params("ls"))!
    desk.server.resolve("0", thread: "one"); usleep(50_000)
    check(!desk.adapter.answer(card.id, .allow) && said(desk).isEmpty, "an answer given a moment ago beats Orbit's")
    let other = asked(desk, "1", params("ls"))!
    desk.server.resolve("7", thread: "one"); desk.server.resolve(#""1""#, thread: "one"); desk.look()
    check(desk.card?.id == other.id, "another number ends another request, and a text isn't a number")
    desk.close()

    let again = waiting("e7"), first = asked(again, "0", params("ls"))
    for caller in again.server.callers.value where caller.joined.value.contains("one") { caller.say(again.server.open.value[0].text) }
    again.look()
    check(first != nil && again.last.asks.map(\.id) == [first!.id] && again.card?.answers.isEmpty == false, "the same request told twice is one card")
    again.showing.value = false; again.look()
    check(again.card != nil && again.card?.project == nil, "with folder names off the card has none")
    again.server.open.value = []
    again.server.tell("thread/closed", #"{"threadId":"one"}"#); again.look()
    again.server.status("one", waits)
    for _ in 0..<3 { again.look() }
    check(again.last.details[again.key()] != nil && again.last.asks.isEmpty, "a session that is opened again doesn't bring back its old card")
    again.close()

    let late = waiting("e8") { $0.shuts.value = true }
    check(late.server.callers.value.allSatisfy(\.joined.value.isEmpty), "a server that lets nobody in")
    // It isn't asked again and again: after 5 seconds, then 10, 20 and 40, then once a minute.
    func tries() -> Int { settle(0.02); return late.server.callers.value.map { $0.heard.value.count { $0 == "thread/resume" } }.max() ?? 0 }
    for _ in 0..<20 { late.look() }
    check(tries() == 1, "a refused session waits: asked \(tries()) times in 20 checks")
    var times: [Int] = []
    for second in 1...200 { // the real time that goes by meanwhile comes on top, so a wait can look a little shorter
      let before = tries()
      late.ahead.value = Double(second); late.look()
      if tries() > before { times.append(second) }
    }
    check(zip(zip([0] + times, times).map { $1 - $0 }, [5, 10, 20, 40, 60, 60]).allSatisfy { $0 <= $1 + 1 && $0 >= $1 * 4 / 5 } && times.count == 6, "longer each time: after \(times) seconds")
    late.server.shuts.value = false
    for step in [230.0, 262] { late.ahead.value = step; late.look() }
    check(late.server.callers.value.filter { $0.joined.value == ["one"] }.count == 2, "is asked again")
    late.close()
  }

  /// Where a command or an edit really lands, when the card comes and when Allow is pressed.
  static func links() {
    let base = ProcessInfo.processInfo.environment["TMPDIR"]! + "links", home = String(cString: getpwuid(getuid())!.pointee.pw_dir)
    for part in ["", "/project", "/project/src", "/out"] { mkdir(base + part, 0o700) }
    let project = String(cString: realpath(base + "/project", nil)), out = String(cString: realpath(base + "/out", nil))
    let shown = out.hasPrefix(home + "/") ? "~" + out.dropFirst(home.count) : out
    symlink(out, project + "/away"); symlink("away", project + "/twice"); symlink("src", project + "/turn"); symlink(out + "/b", project + "/file")
    func change(_ path: String, to: String? = nil, _ kind: String = "update") -> String { #"{"path":\#(CodexMessage.json(path)),"kind":{"type":"\#(kind)","move_path":\#(to.map(CodexMessage.json) ?? "null")},"diff":""}"# }
    func desk(_ name: String) -> Desk { waiting(name) { server in server.threads.edit { $0["one"] = $0["one"]!.replacingOccurrences(of: folder, with: project) } } }
    var n = 0
    func see(_ cwd: String?, _ files: [String], _ words: String?, _ isFree: Bool, _ what: String) {
      n += 1
      let desk = desk("y\(n)")
      if cwd == nil { desk.server.tell("item/started", item(#""type":"fileChange","changes":[\#(files.joined(separator: ","))]"#, "f", turn: turn(Date()), start: 1), thread: "one") }
      let card = cwd.map { asked(desk, "0", params("touch here", cwd: $0)) } ?? asked(desk, "0", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1,"reason":"In src.","grantRoot":null}"#)
      check(card?.place == words && card?.answers.contains(.allow) == isFree && card?.answers.isEmpty == !isFree, "\(what): \(card?.place ?? "nothing")")
      check(cwd != nil || card?.note == "Codex says: “In src.”", "\(what): the agent's words are marked as its own")
      if !isFree { check(card.map { !desk.adapter.answer($0.id, .allow) } == true && said(desk).isEmpty, "\(what): and nothing is sent") }
      desk.close()
    }
    see(project, [], nil, true, "the project")
    see(project + "/turn", [], "Runs in “src”.", true, "a link inside")
    see(project + "/away", [], "Runs in “\(shown)”, outside the project.", false, "a link out")
    see(project + "/twice", [], "Runs in “\(shown)”, outside the project.", false, "a link to a link")
    see(project + "/src/../../out", [], "Soltro can’t tell where this really runs.", false, "a way back up")
    see(nil, [change(project + "/src/a")], nil, true, "a file")
    see(nil, [change(project + "/src/a"), change(project + "/twice/n", "add")], "Really changes “\(shown)/n”, outside the project.", false, "one of two files through links")
    see(nil, [change(project + "/file")], "Really changes “\(shown)/b”, outside the project.", false, "a file that is a link")
    see(nil, [change(project + "/src/a", to: project + "/away/a")], "Really changes “\(shown)/a”, outside the project.", false, "a move out")
    see(nil, [change("/etc/c", "add")], "Really changes “/private/etc/c”, outside the project.", false, "a file elsewhere")
    see(nil, [change(project + "/a\nDelete b")], "Soltro can’t tell which file this really changes.", false, "a name of two lines")
    // To Swift a slash and a sign that joins it are one character. To the system the slash is still there.
    for mark in ["\u{1F3FB}", "\u{301}", "\u{200D}", "\u{FE0F}", "\u{20E3}", "\u{E0061}"] {
      let code = "⟨U+" + String(mark.unicodeScalars.first!.value, radix: 16, uppercase: true) + "⟩"
      let edits = desk("ye\(n)"), folders = desk("yf\(n)")
      n += 1
      edits.server.tell("item/started", item(#""type":"fileChange","changes":[\#(change(project + "/away/" + mark + "x"))]"#, "f", turn: turn(Date()), start: 1), thread: "one")
      let file = asked(edits, "0", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1,"reason":"In src.","grantRoot":null}"#)
      check(file?.answers == [] && file?.place?.hasPrefix("Really changes “\(shown)/") == true && file?.place?.hasSuffix(", outside the project.") == true && file.map { !edits.adapter.answer($0.id, .allow) } == true && said(edits).isEmpty, "\(code) behind a link's slash: \(file?.place ?? "nothing")")
      mkdir(out + "/" + mark + "f", 0o700)
      let work = asked(folders, "0", params("touch here", cwd: project + "/away/" + mark + "f"))
      check(work?.answers == [] && work?.place?.hasSuffix(", outside the project.") == true && work.map { !folders.adapter.answer($0.id, .allow) } == true && said(folders).isEmpty, "\(code) in a work folder behind a link: \(work?.place ?? "nothing")")
      edits.close(); folders.close()
    }
    // Another disk inside the project, as every Mac has one at /dev.
    let whole = waiting("yd") { server in server.threads.edit { $0["one"] = $0["one"]!.replacingOccurrences(of: #""cwd":"\#(folder)""#, with: #""cwd":"/""#) } }
    let disk = asked(whole, "0", params("touch here", cwd: "/dev"))
    check(disk?.place == "Runs in “dev”, on another disk that is mounted inside the project." && disk?.answers == [] && disk.map { !whole.adapter.answer($0.id, .allow) } == true && said(whole).isEmpty, "a disk inside the project: \(disk?.place ?? "nothing")")
    whole.close()
    // The project's own folder is another one by then, though its name and all in it look the same.
    mkdir(out + "/src", 0o700)
    for (i, cwd) in [project, project + "/src"].enumerated() {
      let moved = desk("ym\(i)"), card = asked(moved, "0", params("touch here", cwd: cwd))
      check(card?.answers.contains(.allow) == true, "it can be allowed at first")
      rename(project, project + "-was"); symlink(out, project)
      check(card.map { !moved.adapter.answer($0.id, .allow) } == true && said(moved).isEmpty, "not once the project's folder was swapped for a link")
      moved.look()
      check(moved.card?.answers.isEmpty == true && moved.card?.place == "The project’s folder is another one since this request came.", "and the card says so: \(moved.card?.place ?? "nothing")")
      unlink(project); rename(project + "-was", project)
      moved.close()
    }
    let turning = desk("yt"), card = asked(turning, "0", params("touch here", cwd: project + "/turn"))
    check(card?.answers.contains(.allow) == true, "it can be allowed at first")
    unlink(project + "/turn"); symlink(out, project + "/turn")
    check(card.map { !turning.adapter.answer($0.id, .allow) } == true && said(turning).isEmpty, "not when the link has turned since")
    turning.look()
    check(turning.card?.answers.isEmpty == true && turning.card?.place == "Runs in “\(shown)”, outside the project.", "and the card says so")
    turning.close()
  }

  /// Two guards that a planted bug once got past.
  static func guards() {
    let family = waiting("g1") { $0.threads.edit { $0["kid"] = thread("kid", busy, parent: "one") } }, own = asked(family, "0", params("ls"))!
    check(own.answers.contains(.allow), "a session's request can be answered while its helper works")
    family.server.status("kid", waits); settle(0.03)
    check(!family.adapter.answer(own.id, .allow) && !family.adapter.answer(own.id, .deny) && said(family).isEmpty, "not once the helper waits too, whatever it asks")
    family.look()
    check(family.last.asks.count == 1 && family.card?.answers.isEmpty == true, "the card only opens then")
    family.server.status("kid", busy); family.look()
    check(family.card?.answers.contains(.allow) == true, "and has its answers again after")
    family.close()
    let files = waiting("g2"), long = folder + "/" + String(repeating: "a/", count: 4000) + "b"
    files.server.tell("item/started", item(#""type":"fileChange","changes":[{"path":"\#(long)","kind":{"type":"update","move_path":null},"diff":""}]"#, "f", turn: turn(Date()), start: 1), thread: "one")
    let cut = asked(files, "0", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1}"#)
    check(cut != nil && cut?.answers.isEmpty == true && !files.adapter.answer(cut!.id, .allow) && said(files).isEmpty, "an edit whose path was cut only opens")
    files.close()
    for (i, change) in [#"{"path":"\#(folder)/a","kind":{"type":"update","move_path":"\#(long)"},"diff":""}"#, #"{"path":"\#(folder)/a","kind":{"type":"later"},"diff":""}"#].enumerated() {
      let desk = waiting("g\(i + 3)")
      desk.server.tell("item/started", item(#""type":"fileChange","changes":[\#(change)]"#, "f", turn: turn(Date()), start: 1), thread: "one")
      check(asked(desk, "0", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1}"#)?.answers.isEmpty == true, "so does \(i == 0 ? "a move to one" : "a change Orbit doesn't know")")
      desk.close()
    }
  }

  /// A lot of output comes before a request, and it has to show all the same.
  static func floods() {
    for (i, (count, size)) in [(40, 100_000), (12, 1_000_000), (3000, 2000)].enumerated() {
      // Another session asks, and Orbit joins that one only when it has read so far.
      let desk = waiting("f\(i)") { $0.threads.edit { $0["two"] = thread("two") } }, text = String(repeating: "SECRET ", count: size / 7)
      for n in 0..<count { desk.server.tell("item/completed", item(run("ls \(n)", "[]").replacingOccurrences(of: "SECRET output", with: text), "c\(n)", turn: turn(Date()), start: 1, end: 2), thread: "one") }
      desk.server.status("two", waits)
      desk.server.ask("0", command, params("npm run build", thread: "two"), thread: "two")
      var checks = 0
      let start = Date()
      while desk.last.asks.isEmpty, checks < 40 { desk.look(); checks += 1 }
      print("INFO \(count) x \(size) bytes: a card after \(checks) checks, \(Int(Date().timeIntervalSince(start) * 1000)) ms")
      check(desk.card?.answers.contains(.allow) == true && checks <= 8, "after \(count) outputs of \(size) bytes the card is there: \(checks) checks")
      desk.close()
    }
    // One that never stops can't hold Orbit.
    let desk = waiting("fx"), card = asked(desk, "0", params("ls"))!, going = Box(true), callers = desk.server.callers.value
    let wave = Server.frame(Array((#"{"method":"item/completed","params":"# + item(run("ls"), "c", turn: turn(Date()), start: 1, end: 2).replacingOccurrences(of: "SECRET output", with: String(repeating: "x", count: 20_000)) + "}").utf8))
    for caller in callers { Thread.detachNewThread { while going.value { caller.put(wave); usleep(20) } } }
    settle(0.1)
    let start = Date()
    desk.look()
    let took = Date().timeIntervalSince(start), press = Date()
    let sent = desk.adapter.answer(card.id, .allow), pressed = Date().timeIntervalSince(press)
    check(took < 1.2 && pressed < 1, "a flood holds a check \(Int(took * 1000)) ms and a click \(Int(pressed * 1000)) ms")
    check(!sent, "and a click that can't see whether it was answered already sends nothing")
    going.value = false
    desk.close()
  }

  /// With no page open, news comes only after a wake. A card that no wake tells of would stay wrong for a minute.
  static func calls() {
    let idles = waiting("w1")
    _ = asked(idles, "0", params("ls"))
    check(idles.glance() == 0, "an open card that stays the same doesn't wake Orbit")
    idles.server.status("one", idle)
    check(idles.glance() == 1 && idles.glance() == 0, "a card that goes with its turn wakes Orbit, once")
    idles.close()
    let locked = waiting("w2")
    _ = asked(locked, "0", params("ls"))
    locked.server.open.value = []
    _ = get { [adapter = locked.adapter] in await adapter.rest() }
    check(locked.glance() == 1, "a card that went behind a locked screen wakes Orbit at the first check")
    locked.look()
    check(locked.last.asks.isEmpty, "and is gone")
    locked.close()
    for version in CodexAdapter.tested.sorted() {
      let tried = waiting("v" + version.suffix(3)) { $0.version.value = version }, card = asked(tried, "0", params("ls"))
      check(card?.answers == [.allow, .deny, .always] && card?.place == nil && tried.adapter.answer(card!.id, .allow), "\(version) was tried, so it's answered")
      tried.close()
    }
    let untested = waiting("w3") { $0.version.value = "0.181.0" }
    untested.server.ask("0", command, params("ls"), thread: "one")
    check(untested.glance() == 1 && untested.glance() == 0, "a request found by a check wakes Orbit, once")
    untested.close()
    let files = waiting("w4"), early = asked(files, "0", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1}"#)
    files.server.tell("item/started", item(#""type":"fileChange","changes":[{"path":"\#(folder)/a","kind":{"type":"update","move_path":null},"diff":""}]"#, "f", turn: turn(Date()), start: 1), thread: "one")
    check(early?.answers.isEmpty == true && files.glance() == 1, "a card that reads differently wakes Orbit")
    files.look()
    check(files.card?.id == early?.id && files.card?.answers.contains(.allow) == true, "and can then be answered as it reads now")
    files.close()
    let pressed = waiting("w5"), card = asked(pressed, "0", params("ls"))!, before = pressed.wakes.value
    check(pressed.adapter.answer(card.id, .allow) && pressed.wakes.value == before + 1, "an answer wakes Orbit, so the card goes at once")
    pressed.server.resolve("0", thread: "one")
    check(pressed.glance() == 0, "and Codex's word that it's settled doesn't again")
    pressed.close()
  }

  static func late() {
    let desk = waiting("l"), first = asked(desk, "0", params("ls"))!
    check(desk.adapter.answer(first.id, .allow) && !desk.adapter.answer(first.id, .allow) && !desk.adapter.answer(first.id, .deny) && said(desk).count == 1, "one answer, however often it's pressed")
    desk.server.resolve("0", thread: "one")
    let next = asked(desk, "1", params("ls"))!
    check(next.id != first.id && !desk.adapter.answer(first.id, .allow) && said(desk).isEmpty && desk.last.asks.map(\.id) == [next.id], "a late one doesn't reach the same command asked again")
    check(!desk.adapter.answer(UUID(), .allow) && said(desk).isEmpty, "nor does one for a card that never was")
    // The files change under the card.
    desk.server.resolve("1", thread: "one")
    func changes(_ name: String) -> String { #"[{"path":"\#(folder)/\#(name)","kind":{"type":"update","move_path":null},"diff":""}]"# }
    desk.server.tell("item/started", item(#""type":"fileChange","changes":\#(changes("a"))"#, "f", turn: turn(Date()), start: 1), thread: "one")
    let files = asked(desk, "2", edit, #"{"threadId":"one","turnId":"t","itemId":"f","startedAtMs":1}"#)!
    desk.server.tell("item/fileChange/patchUpdated", #"{"threadId":"one","turnId":"t","itemId":"f","changes":\#(changes("b"))}"#, thread: "one"); settle(0.03)
    check(files.body == "a" && !desk.adapter.answer(files.id, .allow) && said(desk).isEmpty, "a yes counts only for what was on the card")
    desk.look()
    check(desk.card?.body == "b" && desk.adapter.answer(desk.card!.id, .allow) && said(desk).count == 1, "the new files need a yes of their own")
    desk.close()
  }

  /// Its number stands for another request while the first is open.
  static func reused() {
    let desk = waiting("lr"), first = asked(desk, "0", params("ls"))!
    let second = asked(desk, "0", params("rm x", item: "d"))
    check(!desk.adapter.answer(first.id, .allow) && !desk.adapter.answer(first.id, .deny) && said(desk).isEmpty, "nothing is sent for the first")
    check(desk.last.asks.count == 1 && second?.body == "rm x" && second?.answers == [] && !desk.adapter.answer(second!.id, .allow) && said(desk).isEmpty, "its card goes, and the other one only opens")
    desk.server.resolve("0", thread: "one"); desk.server.status("one", busy); desk.look()
    let third = asked(desk, "0", params("ls"))
    check(third?.answers.contains(.allow) == true && desk.adapter.answer(third!.id, .allow) && said(desk).count == 1, "once that's over the number is free again")
    desk.close()
    // It comes just before the click, and what it asks isn't Orbit's at all.
    let click = waiting("ls"), card = asked(click, "0", params("ls"))!
    for caller in click.server.callers.value where caller.joined.value.contains("one") { caller.say(#"{"method":"later/request","id":0,"params":{"threadId":"one"}}"#) }
    usleep(50_000)
    check(!click.adapter.answer(card.id, .allow) && said(click).isEmpty, "also when it comes a moment before the click")
    click.close()
  }

  static func restart() {
    let desk = waiting("t"), old = asked(desk, "0", params("rm old"))!
    desk.server.stop()
    // The same numbers again, before Orbit has noticed anything.
    let again = Server("t")
    again.threads.value = ["one": thread("one", waits)]
    again.open.value = [("one", #"{"method":"\#(command)","id":0,"params":\#(params("rm new"))}"#)]
    check(!desk.adapter.answer(old.id, .allow), "an old yes isn't sent after a restart")
    settle()
    check(again.answers.value.isEmpty, "the new server hears nothing of it")
    desk.look(); desk.ahead.value = 6; desk.look(); desk.look()
    check(desk.card?.body == "rm new" && desk.card?.id != old.id && desk.state() == .waiting, "the new server's request 0 is a card of its own")
    check(!desk.adapter.answer(old.id, .allow) && again.answers.value.isEmpty, "the old card still answers nothing")
    check(desk.adapter.answer(desk.card!.id, .allow) && wait { again.answers.value.count == 1 }, "the new one does")
    _ = get { [adapter = desk.adapter] in await adapter.close() }
    again.stop()
    // A new server without that session.
    let empty = waiting("u")
    empty.server.stop()
    let bare = Server("u")
    empty.look(); empty.ahead.value = 6; empty.look(); empty.look()
    check(empty.state() == .ended && bare.callers.value.count == 2, "a session the new server doesn't have is over")
    _ = get { [adapter = empty.adapter] in await adapter.close() }
    bare.stop()
    // Someone else's folder.
    let wrong = Server("v")
    wrong.threads.value = ["one": thread("one", busy)]
    wrong.claims.value = "/somewhere/else"
    let lost = Desk(wrong)
    check(lost.reports.isEmpty && wrong.callers.value.count == 1, "a server of another folder is left alone")
    lost.close()
  }

  static func homes() {
    let a = Server("a1"), b = Server("b1")
    for server in [a, b] { server.threads.value = ["one": thread("one", busy, name: server.home.hasSuffix("a1") ? "In A" : "In B")] }
    let desk = Desk(a, [b])
    let inA = CodexAdapter.key("one", in: a.home), inB = CodexAdapter.key("one", in: b.home)
    check(desk.reports.count == 2 && desk.last.details[inA]?.title == "In A" && desk.last.details[inB]?.title == "In B", "the same ID in two folders is two sessions")
    for (server, text) in [(a, "ls a"), (b, "ls b")] { server.status("one", waits); server.ask("0", command, params(text), thread: "one") }
    settle(0.05); desk.look()
    let cards = Dictionary(uniqueKeysWithValues: desk.last.asks.map { ($0.key, $0) })
    check(cards[inA]?.body == "ls a" && cards[inB]?.body == "ls b" && cards.values.allSatisfy { !$0.answers.isEmpty }, "both have a request 0")
    check(cards[inB].map { desk.adapter.answer($0.id, .allow) } == true && wait { b.answers.value.count == 1 } && a.answers.value.isEmpty, "the answer goes to the right one")
    a.stop(); desk.look(); desk.ahead.value = 6; desk.look()
    check(desk.reports[inA]?.state?.value == .ended && desk.reports[inB]?.state?.value != .ended, "one server ends without the other")
    _ = get { [adapter = desk.adapter] in await adapter.close() }
    b.stop()
  }

  static func many() {
    let server = Server("m")
    server.threads.value = Dictionary(uniqueKeysWithValues: (0..<100).map { ("t\($0)", thread("t\($0)", $0 < 50 ? busy : idle, name: "Session \($0)")) })
    let start = Date(), desk = Desk(server)
    _ = wait { desk.look(); return desk.reports.count == 100 && server.callers.value.allSatisfy { $0.joined.value.count == 50 } }
    check(desk.reports.count == 100 && desk.details("t99")?.title == "Session 99" && server.callers.value.allSatisfy { $0.joined.value.count == 50 }, "100 sessions, the 50 that work joined")
    print(String(format: "  100 sessions known after %.2f s", -start.timeIntervalSinceNow))
    for round in 0..<20 { for i in 0..<50 { server.tell("item/started", item(run("step \(round)"), "c\(round)", thread: "t\(i)", turn: turn(Date()), start: 1), thread: "t\(i)") } }
    let read = Date()
    desk.look()
    print(String(format: "  1000 events read in %.0f ms", -read.timeIntervalSinceNow * 1000))
    check((0..<50).allSatisfy { desk.details("t\($0)")?.action == "Run step 19" } && desk.wakes.value == 0, "1000 events, no wake")
    server.threads.edit { for i in 100..<260 { $0["t\(i)"] = thread("t\(i)") } }
    for i in 100..<260 { server.tell("thread/started", #"{"thread":\#(thread("t\(i)"))}"#) }
    desk.look()
    check(desk.reports.count == CodexAdapter.threadLimit, "no more than the limit")
    desk.close()
  }

  static func silence() {
    let mute = Server("z")
    mute.silent.value = true
    let desk = Desk(mute, look: false)
    func timed(_ act: () -> Void) -> Double { let start = Date(); act(); return -start.timeIntervalSinceNow }
    let first = timed { desk.look() }, second = timed { desk.look() }
    check(first < 0.5 && second < 0.1, String(format: "a server that says nothing holds a check up once, for a moment: %.2f, %.2f s", first, second))
    check(get { [adapter = desk.adapter] in await adapter.snapshot() } == nil && desk.reports.isEmpty, "and Orbit can't tell, which isn't none")
    desk.ahead.value = 31; desk.look()
    check(wait { recv(mute.callers.value[0].fd, nil, 0, MSG_PEEK | MSG_DONTWAIT) == 0 }, "after 30 s it hangs up")
    mute.silent.value = false; mute.threads.value = ["one": thread("one")]
    desk.look()
    check(desk.reports.isEmpty && mute.callers.value.count == 1, "and waits before it tries again")
    desk.ahead.value = 40; desk.look(); desk.look()
    check(desk.state() == .yourTurn, "then all is well")
    desk.close()
    // Closed while a call is out.
    let slow = Server("zz")
    slow.silent.value = true
    let closing = Desk(slow, look: false), done = Box(0)
    Task.detached { [adapter = closing.adapter] in _ = await adapter.changes(); done.edit { $0 += 1 } }
    Task.detached { [adapter = closing.adapter] in await adapter.close(); done.edit { $0 += 1 } }
    check(wait(1) { done.value == 2 }, "close comes back while a call is out")
    settle(); closing.look(); settle()
    check(slow.callers.value.allSatisfy { recv($0.fd, nil, 0, MSG_PEEK | MSG_DONTWAIT) == 0 } && closing.reports.isEmpty, "and nothing is asked after it")
    slow.stop()
  }

  // MARK: The app

  static var hub: OrbitWorkspace?
  static func workspace() {
    let server = Server("p")
    server.threads.value = ["one": thread("one", busy)]
    let locked = Box(false), changes = Box(0)
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { projects in
      [CodexAdapter([server.home], projects: projects, wake: { Task { @MainActor in Self.hub?.ask(only: .codex) } })]
    }, usage: nil)
    Self.hub = hub
    let suite = "orbit-codex-live-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    hub.connect(defaults: defaults)
    hub.startDiscovery(pageOpen: { false }, paused: { locked.value })
    hub.onLive = { changes.edit { $0 += 1 } }
    func poll() { hub.pollDiscovery(idle: false); settle(0.15) }
    poll(); poll()
    let row = hub.detected.first
    check(row?.value.provider == "Codex" && row?.value.state.value == .working && row.map { hub.agents.details[$0.key]?.title } == "Checkout page", "a row with its details")
    let now = Date()
    server.tell("thread/tokenUsage/updated", usage((100, 50, 5), (100, 50, 5), turn: turn(now)), thread: "one")
    server.status("one", waits)
    server.ask("0", command, params("npm run build"), thread: "one")
    check(wait { hub.live?.requests.count == 1 }, "a request comes without a check")
    let card = hub.live?.requests.first
    check(card?.session == row?.key && card?.answers == [.allow, .deny, .always] && changes.value == 1, "on that row")
    check(hub.live?.usage.map(\.tokens) == [105] && hub.live?.usage.first?.provider == "Codex", "the day's tokens")
    locked.value = true
    check(card.map { hub.live?.answer($0.id, .allow) } == false && server.answers.value.isEmpty, "nothing is answered behind a locked screen")
    locked.value = false
    check(card.map { hub.live?.answer($0.id, .allow) } == true && wait { server.answers.value.count == 1 } && hub.live?.requests.isEmpty == true, "then it is, once")
    let saved = defaults.dictionaryRepresentation().values.map { ($0 as? Data).map { String(decoding: $0, as: UTF8.self) } ?? String(describing: $0) }.joined()
    check(!["Checkout page", "npm run build", "storefront", "gpt-6.1"].contains { saved.contains($0) }, "none of it is in the saved record")
    hub.stopDiscovery()
    check(wait { server.callers.value.allSatisfy { recv($0.fd, nil, 0, MSG_PEEK | MSG_DONTWAIT) == 0 } } && hub.live?.requests.isEmpty == true, "switched off, it hangs up")
    server.stop()
    defaults.removePersistentDomain(forName: suite)
  }

  /// Stands in for Herdr: it reports the terminal's process, and can show its pane.
  actor Pane: AgentAdapter, AgentJumping {
    nonisolated let source = AgentSource.herdr
    let process: AgentProcess.ID
    private(set) var opened: [AgentProcess.ID?] = []
    init(_ process: AgentProcess.ID) { self.process = process }
    func snapshot() async -> [AgentReport]? { [report] }
    func changes() async -> [AgentReport] { [report] }
    func open(_ session: AgentSession) async -> Bool { opened.append(session.process); return true }
    func bringForward() async -> Bool { true }
    func close() async {}
    private var report: AgentReport { AgentReport(provider: "Codex", process: process, state: Fact(value: .working, source: .herdr, at: Date())) }
  }

  /// A terminal on a connected server and its session on that server's list are one row. This process is the terminal: it holds Orbit's own connection.
  static func once() {
    let here = AgentSnapshot.Session(id: AgentSnapshot.process(getpid())!.id, agent: "Codex", host: nil)
    let other = AgentSnapshot.Session(id: AgentSnapshot.process(getppid())!.id, agent: "Codex", host: nil)
    let place = FileManager.default.currentDirectoryPath
    func at(_ place: String, _ id: String) -> String { thread(id, busy).replacingOccurrences(of: folder, with: place) }
    func hub(_ server: Server, _ pane: Pane? = nil) -> OrbitWorkspace {
      let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: {
        [CodexAdapter([server.home], projects: $0, wake: {})] + (pane.map { [$0] } ?? [])
      }, usage: nil)
      hub.connect(defaults: UserDefaults(suiteName: "orbit-codex-once")!)
      hub.startDiscovery(pageOpen: { false }, paused: { false })
      return hub
    }
    func poll(_ hub: OrbitWorkspace) { hub.pollDiscovery(idle: false); settle(0.15) }
    func scan(_ hub: OrbitWorkspace, _ sessions: [AgentSnapshot.Session]) {
      CodexClients.shared.look(at: sessions)
      hub.applyDiscovery(AgentSnapshot(sessions: sessions), at: Date())
    }
    func rows(_ hub: OrbitWorkspace) -> [String] {
      hub.detected.values.filter { $0.ended == nil }.map { ($0.key == nil ? "" : "session ") + ($0.process == here.id ? "here" : $0.process == nil ? "" : "other") }.sorted()
    }

    // Only the scan knows the terminal.
    let server = Server("n1")
    server.threads.value = ["one": at("/elsewhere", "one")]
    let plain = hub(server)
    scan(plain, [here])
    check(rows(plain) == ["here"], "before Orbit is connected, the scan's row: \(rows(plain))")
    poll(plain); poll(plain)
    for _ in 0..<3 { scan(plain, [here]) }
    check(rows(plain) == ["session "], "connected, the session shows once, and nothing is claimed about its terminal: \(rows(plain))")
    scan(plain, [here, other])
    check(rows(plain) == ["other", "session "], "a terminal that isn't on that server keeps its row: \(rows(plain))")
    server.threads.value = [:]
    server.tell("thread/closed", #"{"threadId":"one"}"#)
    poll(plain); scan(plain, [here])
    check(rows(plain) == ["here"], "with no session on the list for this terminal, its row is there: \(rows(plain))")
    plain.stopDiscovery(); settle()
    server.stop()

    // Herdr has the terminal in a pane.
    let second = Server("n2"), pane = Pane(here.id)
    func rests(_ id: String) -> String { at(place, id).replacingOccurrences(of: busy, with: idle) }
    second.threads.value = ["one": rests("one")]
    let both = hub(second, pane)
    poll(both); poll(both)
    for _ in 0..<3 { scan(both, [here]) }
    check(rows(both) == ["here", "session "], "the same folder proves nothing, so both show: \(rows(both))")
    check(both.detected.filter { $0.value.process == nil && $0.value.ended == nil }.allSatisfy { both.openTitle($0.key) != "Open pane" }, "and the session has no Open pane")
    // Such as a program that is no terminal and holds the session, while the terminal stands at a menu.
    for ahead in [115.0, 10, 4000, 90_000] {
      CodexClients.shared.skip(ahead); scan(both, [here])
      check(rows(both) == ["here", "session "] && both.detected.filter { $0.value.key != nil && $0.value.ended == nil }.allSatisfy { $0.value.process == nil && both.openTitle($0.key) != "Open pane" }, "nor does any time that passes: \(rows(both))")
    }
    let next = rests("two")
    second.threads.edit { $0["two"] = next }
    second.tell("thread/started", #"{"thread":\#(next)}"#)
    poll(both)
    check(rows(both) == ["here", "session ", "session "], "a second session has its own row: \(rows(both))")
    second.threads.edit { $0["one"] = nil }
    second.tell("thread/closed", #"{"threadId":"one"}"#)
    poll(both); scan(both, [here]); scan(both, [here])
    check(rows(both) == ["here", "session "], "when the first one goes, the other still opens nothing: \(rows(both))")
    both.stopDiscovery(); settle()
    second.stop()

    // The rule by itself.
    let third = Server("n3")
    third.threads.value = ["one": at(place, "one")]
    let desk = Desk(third), path = CodexAdapter.socket(in: third.home)!, key = desk.key(), now = Fact(value: AgentSession.State.working, source: .herdr, at: Date())
    let start = Fact(value: Date(), source: AgentSource.herdr, at: Date())
    let session = AgentSession(id: UUID(), provider: "Codex", key: key, reporter: .codex, state: now, started: start)
    let herdr = AgentSession(id: UUID(), provider: "Codex", process: here.id, reporter: .herdr, state: now, started: start)
    let bare = AgentSession(id: UUID(), provider: "Codex", process: here.id, state: now, started: start)
    func after(_ rows: [AgentSession], _ act: (CodexClients, (Double, [NativeKey], [AgentSnapshot.Session]) -> Void) -> Void) -> [AgentSession] {
      let clients = CodexClients(server: { $0.birth <= 2 ? $1.first : CodexClients.server(of: $0, among: $1) }) // two of them are made up
      act(clients) { ahead, listed, terminals in
        clients.skip(ahead)
        clients.list([path: listed], for: ObjectIdentifier(clients))
        clients.look(at: terminals)
      }
      return clients.once(rows)
    }
    func kept(_ listed: [NativeKey], _ rows: [AgentSession]) -> [UUID] {
      after(rows) { _, step in step(0, listed, [here]); step(130, listed, [here]); step(90_000, listed, [here]) }.map(\.id)
    }
    let gone = AgentSnapshot.Session(id: AgentProcess.ID(pid: getpid(), birth: 1), agent: "Codex", host: nil)
    let alone = after([herdr, session]) { _, step in step(0, [key], [here]); step(130, [key], [here]); step(90_000, [key], [here]) }
    check(alone.map(\.id) == [herdr.id, session.id] && alone[1].process == nil && alone[1].terminal == nil && alone[1].reporter == .codex, "one pane and one session, for however long: both rows, and the session's has no terminal")
    check(kept([key], [bare, session]) == [session.id], "a row that only the scan knows goes")
    check(after([bare, session]) { _, step in step(0, [key], [here, gone]); step(1, [key], [here]) }.map(\.id) == [bare.id, session.id], "not while the session may be one that a closed terminal left")
    check(after([bare, session]) { _, step in step(0, [key], [here, gone]); step(1, [key], [here]); step(130, [key], [here]) }.map(\.id) == [session.id], "after that it goes")
    let twin = AgentSession(id: UUID(), provider: "Codex", process: here.id, state: now, started: start)
    check(kept([key], [bare, twin]) == [bare.id, twin.id], "two terminals and one session on the list: both terminals stay")
    var ended = bare
    ended.ended = Fact(value: Date(), source: .scan, at: Date())
    let more = [1, 2].map { AgentSession(id: UUID(), provider: "Codex", process: .init(pid: getpid(), birth: $0), state: now, started: start) }
    check(after([ended] + more + [session]) { _, step in step(0, [key], [here] + more.map { .init(id: $0.process!, agent: "Codex", host: nil) }) }.map(\.id) == (more + [session]).map(\.id), "an ended terminal's row goes, also with more terminals than sessions")
    let clients = CodexClients()
    clients.list(["/private/tmp/another": [key]], for: ObjectIdentifier(clients)); clients.look(at: [here])
    check(clients.once([bare, session]).map(\.id) == [bare.id, session.id], "a terminal on another server keeps its row")
    let claude = AgentSession(id: UUID(), provider: "Claude", process: here.id, state: now, started: start)
    check(kept([key], [claude, session]) == [claude.id, session.id], "another agent's row is never touched")
    desk.close()
    UserDefaults(suiteName: "orbit-codex-once")!.removePersistentDomain(forName: "orbit-codex-once")
  }

  static func connect() {
    let suite = "orbit-codex-switch-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let setup = CodexConnect(defaults: defaults), server = Server("g"), folder = URL(fileURLWithPath: server.home, isDirectory: true)
    var changes = 0
    setup.onChange = { changes += 1 }
    check(setup.folders.isEmpty && !setup.isOn(folder) && setup.adapter(projects: { true }) == nil, "off by default, and then there is no adapter")
    check(get { await setup.words(folder) } == nil && server.callers.value.isEmpty, "and nothing is asked")
    check(!setup.set(URL(fileURLWithPath: server.home + "/nothing"), on: true) && changes == 0, "only a folder can be switched on")
    check(setup.set(folder, on: true) && setup.set(folder, on: true) && changes == 1 && setup.isOn(folder), "on, once")
    let adapter = setup.adapter(projects: { true })!
    _ = get { await adapter.changes() }
    check(get { await setup.words(folder) } == "Connected." && CodexConnect(defaults: defaults).isOn(folder), "it says so, and stays on")
    _ = get { await adapter.close() }
    setup.set(folder, on: false)
    check(changes == 2 && setup.folders.isEmpty && setup.adapter(projects: { true }) == nil, "off again")
    check(CodexConnect.explanation.joined().contains("whole text of the commands") && CodexConnect.explanation.joined().contains("every project") && CodexConnect.explanation.joined().contains("outside Codex’s sandbox"), "the words say what Orbit reads and where a rule counts")
    server.stop()
    defaults.removePersistentDomain(forName: suite)
  }
}
