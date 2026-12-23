import AppKit
import Darwin

/// Replies through the Herdr adapter, against a stand-in core on a private socket. Synthetic processes and text only.
@main
@MainActor
enum HerdrReplyAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  static func main() async throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    await verifySent()
    await verifyStates()
    await verifySession()
    await verifyRefusals()
    await verifySilence()
    await verifyText()
    await verifyPresses()
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS Herdr reply: sent, states, session, refusals, silence, text, presses")
  }

  // MARK: Stand-ins

  private final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
      get { lock.withLock { stored } }
      set { lock.withLock { stored = newValue } }
    }
    func edit(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
  }

  /// A core that answers each request line. Nil stays silent, "" hangs up.
  private final class Core: @unchecked Sendable {
    let path: String
    let listed: Shared<String> // the terminal in `events.subscribe`
    let looked: Shared<String?> // the result of `terminal.get`
    let answer = Shared<String?>(#""result":{"status":"idle","turn":3,"started":true}"#)
    let onLook = Shared<@Sendable () -> Void>({}), onSend = Shared<@Sendable () -> Void>({})
    let sends = Shared([[String: Any]]())
    let methods = Shared([String]())
    let feed = Shared<Int32>(-1) // the connection that carries the events
    let hungUp = Shared(0) // connections that carried a send and then closed
    private let listener: Int32

    init(_ path: String, _ terminal: String) {
      self.path = path
      listed = Shared(terminal)
      looked = Shared(terminal)
      unlink(path)
      listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
      let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      precondition(bound == 0 && listen(listener, 8) == 0, "stand-in socket: errno \(errno)")
      Thread.detachNewThread { [self] in
        while true {
          let fd = accept(listener, nil, nil)
          guard fd >= 0 else { return }
          var on: Int32 = 1
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
          Thread.detachNewThread { [self] in serve(fd) }
        }
      }
    }

    private func serve(_ fd: Int32) {
      var line = [UInt8](), chunk = [UInt8](repeating: 0, count: 4096), sent = false
      while true {
        let count = Darwin.read(fd, &chunk, chunk.count)
        guard count > 0 else { break }
        for byte in chunk[..<count] {
          guard byte == 10 else { line.append(byte); continue }
          let request = (try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]) ?? [:]
          line = []
          let method = request["method"] as? String ?? "?", id = request["id"] as? Int ?? 0
          methods.edit { $0.append(method) }
          let body: String?
          switch method {
          case "hello": body = #""result":{"generation":1}"#
          case "events.subscribe":
            feed.value = fd
            body = #""result":{"channel":null,"seq":10,"terminals":[\#(listed.value)]}"#
          case "terminal.get":
            body = looked.value.map { $0.hasPrefix("\"error\"") ? $0 : #""result":\#($0)"# }
            onLook.value()
          default:
            sent = true
            sends.edit { $0.append(request["params"] as? [String: Any] ?? [:]) }
            onSend.value()
            body = answer.value
          }
          if body == "" { shutdown(fd, SHUT_RDWR); continue }
          guard let body else { continue }
          let bytes = Array((#"{"jsonrpc":"2.0","id":\#(id),"# + body + "}\n").utf8)
          _ = Darwin.write(fd, bytes, bytes.count)
        }
      }
      if sent { hungUp.edit { $0 += 1 } }
      Darwin.close(fd)
    }
  }

  private nonisolated static let base = 1_800_000_000.0
  private nonisolated static func time(_ seconds: Double) -> Date { Date(timeIntervalSince1970: base + seconds) }
  private static func ms(_ seconds: Double) -> Int { Int((base + seconds) * 1000) }
  private static func process(_ pid: pid_t, _ name: String = "claude", tty: dev_t? = 1, birth: Double = 10) -> AgentProcess {
    AgentProcess(id: .init(pid: pid, birth: UInt64((base + birth) * 1_000_000)), parent: 1, terminal: tty, name: name)
  }

  private static func terminal(_ word: String?, address: String = "t2", root: pid_t = 20, front: pid_t = 20, app: String = "claude-code",
                               at since: Double? = 50, live: Bool = true, records: String = "{}") -> String {
    let status = word.map { #"{"app":"\#(app)","state":"\#($0)","msg":"SECRET-MSG"}"# } ?? "null"
    return #"{"address":"\#(address)","state":"\#(live ? "live" : "finished")","pid":\#(root),"title":"SECRET-TITLE","foreground":{"pid":\#(front),"cwd":"/work/alpha"},"status":\#(status),"records":\#(records),"status_ms":\#(since.map { "\(ms($0))" } ?? "null"),"finished_ms":null}"#
  }

  private struct World {
    let core: Core
    let adapter: HerdrAdapter
    let table: Shared<[pid_t: AgentProcess]>
    var session: AgentSession
    func reply(_ text: String = "next") async -> AgentReply { await adapter.reply(text, to: session) }
    /// The answer, and whether any text left Orbit.
    func tried(_ text: String = "next") async -> (AgentReply, Bool) {
      let before = core.sends.value.count
      let reply = await reply(text)
      return (reply, core.sends.value.count > before)
    }
  }

  private static var made = 0
  /// One Claude in pane t2, resting since second 50.
  private static func world(_ word: String? = "idle") async -> World {
    made += 1
    let core = Core("reply\(made).sock", terminal(word))
    let table = Shared([pid_t(20): process(20)])
    let adapter = HerdrAdapter(projects: { true }, socket: core.path, window: "none.sock",
      processes: HerdrProcesses(find: { table.value[$0] }, group: { _ in [] }), raise: {}, clock: { time(100) })
    _ = await adapter.snapshot()
    return World(core: core, adapter: adapter, table: table, session: session())
  }
  private static func session(_ state: AgentSession.State = .yourTurn, source: AgentSource = .herdr, at: Double = 50) -> AgentSession {
    AgentSession(id: UUID(), provider: "Claude", process: process(20).id,
      state: Fact(value: state, source: source, at: time(at)), started: Fact(value: time(10), source: .scan, at: time(50)))
  }
  private static func refused(_ got: (AgentReply, Bool), _ why: AgentReply.Refusal) -> Bool { got.0 == .refused(why) && !got.1 }
  private static func until(_ ok: () -> Bool) async {
    for _ in 0..<400 where !ok() { try? await Task.sleep(for: .milliseconds(5)) }
  }

  // MARK: Cases

  private static func verifySent() async {
    let w = await world()
    let got = await w.reply("first line\nsecond \"line\" 👩‍💻")
    let sent = w.core.sends.value
    check("sent once", got == .sent && sent.count == 1)
    check("to that pane, only while idle", sent.first?["terminal"] as? String == "t2" && sent.first?["if"] as? String == "idle")
    check("never forced, no other field", Set(sent.first?.keys.map { $0 } ?? []) == ["terminal", "text", "if"])
    check("the text arrives whole, its line break as text", sent.first?["text"] as? String == "first line\nsecond \"line\" 👩‍💻 ")
    check("a fresh look comes just before it", w.core.methods.value.suffix(3) == ["hello", "terminal.get", "terminal.send"])
    await until { w.core.hungUp.value == 1 }
    check("and Orbit hangs up after it", w.core.hungUp.value == 1)
    // A command for Claude Code, and any other agent: nothing is even asked.
    let asked = w.core.methods.value.count
    for text in ["/clear", "!rm x", "  /clear", "\n!ls", "/", "!"] {
      let got = await w.reply(text)
      check("refused: a command, \(text.debugDescription)", got == .refused(.command) && w.core.sends.value.count == 1)
    }
    // To Swift "!" and a mark on it are one other character. To Claude Code it's still a command.
    for mark in ["\u{1F3FB}", "\u{301}", "\u{200D}", "\u{FE0F}", "\u{20E3}", "\u{338}", "\u{E0061}"] {
      for text in ["!" + mark + "; touch x", "/" + mark + "clear", " \n!" + mark] {
        let got = await w.reply(text)
        check("refused: a command, \(text.unicodeScalars.map { String($0.value, radix: 16) })", got == .refused(.command) && w.core.sends.value.count == 1)
      }
    }
    for mark in ["\u{FEFF}", "\u{200B}", "\u{2060}", "\u{AD}", "\u{FE0F}", "\u{A0}", "\u{3000}", "\u{2800}"] {
      for text in [mark + "/clear", mark + "! touch x", " " + mark + "hello"] {
        let got = await w.reply(text)
        check("refused: a sign first that can't be seen, \(text.unicodeScalars.map { String($0.value, radix: 16) })", got == .refused(.text) && w.core.sends.value.count == 1)
      }
    }
    // Alone they end the session.
    for word in ["exit", "quit", ":q", ":q!", ":wq", ":wq!"] {
      for text in [word, " " + word + " ", "\n" + word + "\r\n", word + "\u{200B}"] {
        let got = await w.reply(text)
        check("refused: a word that ends it, \(text.debugDescription)", got == .refused(.command) && w.core.sends.value.count == 1)
      }
    }
    // A stroke at the end makes the Return a new line, so the text would stay unsent.
    for text in ["hi \\", "hi \\\u{200B}"] {
      let got = await w.reply(text)
      check("refused: a stroke at the end, \(text.debugDescription)", got == .refused(.text) && w.core.sends.value.count == 1)
    }
    for text in ["Exit", "exit now", "hi \\ ", "hi \\\n", "how do I quit?", "a\\b", "hello\nexit", "ok!", "a /b", "é!", "👍🏽 go", "1️⃣ first", "«oui»", "नहीं"] { check("may go: \(text)", AgentReply.refusal(text, for: w.session) == nil) }
    for agent in ["Codex", "Gemini", "claude", ""] {
      let row = AgentSession(id: UUID(), provider: agent, process: w.session.process, state: w.session.state, started: w.session.started)
      check("refused: a reply to \(agent.debugDescription)", await w.adapter.reply("go on", to: row) == .refused(.agent) && w.core.sends.value.count == 1)
    }
    check("and Herdr hears nothing of them", w.core.methods.value.count == asked)
    check("a slash inside a text is fine", await w.reply("see a/b!") == .sent)
    var text = ""
    dump(w.adapter, to: &text)
    check("nothing of it is kept", !text.contains("second"))
  }

  /// Orbit's row still says Your turn, and Herdr says something else at the moment of the press.
  private static func verifyStates() async {
    let w = await world()
    let looks: [(String, String, AgentReply.Refusal)] = [
      ("working", terminal("working"), .notYourTurn), ("error", terminal("error"), .notYourTurn),
      ("a permission question", terminal("blocked"), .asks), ("an unknown word", terminal("dancing"), .notYourTurn),
      ("no word", terminal(nil), .notYourTurn), ("another program's word", terminal("idle", app: "other-tool"), .notYourTurn),
      ("done while a helper works", terminal("done", records: #"{"a":{"state":"working"}}"#), .unsure),
      ("done while a helper asks", terminal("done", records: #"{"a":{"state":"blocked"}}"#), .asks),
      ("done in a turn Orbit's row hasn't seen", terminal("done", at: 51), .moved),
      ("a helper's permission question", terminal("idle", records: #"{"a/b":{"state":"working"},"a":{"state":"blocked","kind":"permission"}}"#), .asks),
      ("a word with no time", terminal("idle", at: nil), .moved), ("a word from before the process", terminal("idle", at: 5), .moved),
      ("a turn Orbit's row hasn't seen", terminal("idle", at: 51), .moved),
      ("another pane's answer", terminal("idle", address: "t3"), .gone),
    ]
    for (name, look, why) in looks {
      w.core.looked.value = look
      check("refused: " + name, refused(await w.tried(), why))
    }
    for word in ["idle", "done"] {
      w.core.looked.value = terminal(word, records: #"{"a":{"state":"done"}}"#)
      check("\(word): a helper that is done doesn't stop it", await w.reply() == .sent)
    }
    check("done: Herdr has no such condition, and is never forced",
          Set(w.core.sends.value.last?.keys.map { $0 } ?? []) == ["terminal", "text"])
    w.core.looked.value = terminal("idle", records: #"{"a":{"state":"working"}}"#)
    check("idle: a helper at work doesn't stop it, as Herdr checks idle itself",
          await w.reply() == .sent && w.core.sends.value.last?["if"] as? String == "idle")
  }

  private static func verifySession() async {
    var w = await world()
    for (name, row) in [("a row that says working", session(.working)), ("a row that needs you", session(.waiting)),
                        ("a row that only runs", session(.running)), ("a row another source speaks for", session(source: .t3code))] {
      w.session = row
      check("refused: " + name, refused(await w.tried(), .moved))
    }
    w.session = session()
    w.session.ended = Fact(value: time(60), source: .herdr, at: time(60))
    check("refused: an ended row", refused(await w.tried(), .gone))
    w.session = session()
    w.session.process = nil
    check("refused: a row without a process", refused(await w.tried(), .gone))

    // Herdr said that the pane finished, its program is still going, and another answer still calls it live.
    let over = await world(), told = Array((#"{"jsonrpc":"2.0","method":"event","params":{"seq":11,"type":"finished","terminal":"t2","data":{"finished_ms":\#(ms(80))}}}"# + "\n").utf8)
    _ = Darwin.write(over.core.feed.value, told, told.count)
    try? await Task.sleep(for: .milliseconds(50))
    _ = await over.adapter.changes()
    let looks = over.core.methods.value.count
    check("refused: a pane that Herdr called finished", refused(await over.tried(), .gone))
    check("and Herdr isn't asked again", over.core.methods.value.count == looks)

    w.session = session()
    let core = w.core, table = w.table
    let next = process(20, birth: 60)
    core.onLook.value = { table.value[20] = next } // dies during the look, its number used again
    check("refused: a reused process number", refused(await w.tried(), .gone))
    table.value[20] = process(20)
    core.onLook.value = { table.value[20] = nil }
    check("refused: the agent quit", refused(await w.tried(), .gone))
    table.value = [20: process(20), 21: process(21)]
    core.onLook.value = {}
    core.looked.value = terminal("idle", front: 21)
    check("refused: another agent in that pane", refused(await w.tried(), .gone))
    table.value[21] = process(21, "zsh")
    check("refused: a shell in front", refused(await w.tried(), .gone))
    core.looked.value = terminal("idle", live: false)
    check("refused: a finished pane", refused(await w.tried(), .gone))
    core.looked.value = #""error":{"code":-32000,"message":"no terminal t2","data":{"kind":"not_found"}}"#
    check("refused: a pane that closed", refused(await w.tried(), .gone))
  }

  /// The state changes between the look and the send: Herdr's own check, made as it types, has the last word.
  private static func verifyRefusals() async {
    for word in ["idle", "done"] { await verifyRefusals(word) }
  }

  private static func verifyRefusals(_ word: String) async {
    let w = await world(word)
    let kinds: [(String, AgentReply)] = [
      ("blocked", .refused(.asks)), ("status_mismatch", .refused(.notYourTurn)), ("finished", .refused(.gone)),
      ("not_found", .refused(.gone)), ("unavailable", .unknown), ("something_new", .unknown),
    ]
    for (kind, expected) in kinds {
      w.core.answer.value = #""error":{"code":-32000,"message":"SECRET","data":{"kind":"\#(kind)"}}"#
      let before = w.core.sends.value.count
      check("\(word), then Herdr says \(kind)", await w.reply() == expected && w.core.sends.value.count == before + 1)
    }
    w.core.answer.value = ""
    let before = w.core.sends.value.count
    check("\(word), then Herdr goes away mid-send: unknown, one try", await w.reply() == .unknown && w.core.sends.value.count == before + 1)
  }

  private static func verifySilence() async {
    let w = await world()
    w.core.looked.value = nil
    var start = Date()
    check("a silent Herdr gets no text", refused(await w.tried(), .silent) && Date().timeIntervalSince(start) < 3)
    w.core.looked.value = terminal("idle")
    w.core.answer.value = nil
    start = Date()
    let held = await w.reply()
    await until { w.core.hungUp.value == 1 }
    let took = Date().timeIntervalSince(start)
    check("a send Herdr holds is hung up on, so it can't go in later", held == .unknown && took > 8 && took < 12 && w.core.hungUp.value == 1)
    let table = w.table
    w.core.onSend.value = { table.value[20] = nil }
    start = Date()
    check("and at once when the agent goes", await w.reply() == .unknown && Date().timeIntervalSince(start) < 2)
    table.value[20] = process(20)
    w.core.onSend.value = {}
    let adapter = w.adapter, row = w.session
    let waiting = Task { await adapter.reply("next", to: row) }
    let before = w.core.sends.value.count
    await until { w.core.sends.value.count == before + 1 }
    start = Date()
    await adapter.close()
    check("or when agents are switched off", await waiting.value == .unknown && Date().timeIntervalSince(start) < 2)
    check("and nothing goes out after that", refused(await w.tried(), .silent))
    let nobody = HerdrAdapter(projects: { true }, socket: "nobody.sock", window: "nobody.sock", raise: {})
    check("no Herdr", await nobody.reply("next", to: session()) == .refused(.silent))
  }

  private static func verifyText() async {
    let w = await world()
    for (name, text) in [("empty", ""), ("blank", " \n\t"), ("4,001 characters", String(repeating: "a", count: 4001)),
                         ("one letter with 4,000 marks", "a" + String(repeating: "\u{301}", count: 4000)),
                         ("escape", "a\u{1B}[201~\rb"), ("a Return press", "a\rb"), ("control-C", "a\u{3}"), ("a tab", "a\tb"), ("null", "a\0b"),
                         ("delete", "a\u{7F}"), ("a C1 control", "a\u{9B}1mb"), ("a direction override", "a\u{202E}b"),
                         ("a direction isolate", "a\u{2066}b"), ("a direction mark", "a\u{200F}b"), ("a line separator", "a\u{2028}b")] {
      let asked = w.core.methods.value.count
      check("refused text: " + name, refused(await w.tried(text), .text) && w.core.methods.value.count == asked)
    }
    for blank in ["", " ", "\n", " \r\n ", "\u{3000}"] {
      check("nothing to send: " + blank.debugDescription, AgentReply.text(blank) == nil)
    }
    let good: [(String, String, String?)] = [
      ("4,000 characters", String(repeating: "é", count: 4000), nil),
      ("4,000 of four bytes each, more than a socket holds", String(repeating: "😀", count: 4000), nil),
      ("Windows line breaks", "a\r\nb", "a\nb"), ("joined emoji and Hebrew", "👩‍💻 שלום", nil),
      ("words that look like a request", #"","if":null,"force":true,"x":""#, nil),
      // Without a space behind it Claude Code would open a menu there, and the Return would pick from that.
      ("an emoji shortcut", "status :bug", nil), ("one on a line of its own", "see:\n:bu", nil), ("a file's name", "look at @ma", nil),
    ]
    for (name, text, expected) in good {
      let got = await w.reply(text), sent = w.core.sends.value.last
      check("sent text: " + name, got == .sent && (sent?["text"] as? String) == (expected ?? text) + " " && sent?.count == 3)
    }
  }

  private static func verifyPresses() async {
    let w = await world()
    let adapter = w.adapter, row = w.session
    let core = w.core
    core.answer.value = nil // the first is still on its way
    let first = Task { await adapter.reply("one", to: row) }
    await until { core.sends.value.count == 1 }
    let start = Date()
    check("a second press meanwhile is refused at once", await adapter.reply("two", to: row) == .refused(.busy) && Date().timeIntervalSince(start) < 1)
    first.cancel()
    check("a cancelled one hangs up", await first.value == .unknown)
    await until { core.hungUp.value == 1 }
    check("one text in all, never repeated", core.sends.value.count == 1 && core.hungUp.value == 1)
    core.answer.value = #""result":{"status":"idle","turn":3,"started":true}"#
    let later = terminal("working", at: 70)
    core.onSend.value = { [weak core] in core?.looked.value = later }
    let one = await adapter.reply("one", to: row), two = await adapter.reply("one", to: row)
    check("a second press after it went in is refused", one == .sent && two == .refused(.notYourTurn) && core.sends.value.count == 2)
  }
}
