import AppKit
import CryptoKit
import os

/// Codex's messages read cheaply must mean what they always meant. What each made-up case gave when every message was read in full,
/// on 9b5e7d4, is written at the end of this file: the rows, their order, the commands, the limits, the requests and their answers.
/// The server is made up and runs in this process, on sockets in this run's own folder. No Codex, no real folder.
@main @MainActor
enum CodexReadingAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }
  /// Against what 9b5e7d4 gave.
  static func same(_ name: String, _ got: String) {
    if got == before[name] { passed += 1; return }
    failures += 1
    print("MISS \(name) isn't as before\nGOT <<\(name)>>\n\(got)\nEND")
  }

  final class Box<Value: Sendable>: Sendable {
    private let held: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { held = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { get { held.withLock { $0 } } set { held.withLock { $0 = newValue } } }
    func edit(_ change: @Sendable (inout Value) -> Void) { held.withLock { change(&$0) } }
  }

  // MARK: The made-up server

  /// It answers what Orbit asks, and says what a case tells it to say, byte for byte.
  final class Server: Sendable {
    let home: String
    private let path: String, door: Int32
    private let line = DispatchQueue(label: "made-up server")
    private let callers = Box<[(fd: Int32, quiet: Bool)]>([]) // quiet: the connection that refuses everything but requests
    let threads: [String: String], answers = Box<[String]>([]), joins = Box(0)

    init(_ name: String, _ threads: [String: String]) {
      let base = ProcessInfo.processInfo.environment["TMPDIR"]!
      (home, path, self.threads) = (base + "r" + name, base + "q" + name, threads)
      let control = home + "/app-server-control"
      mkdir(home, 0o700); mkdir(control, 0o700)
      symlink(path, control + "/app-server-control.sock")
      var address = sockaddr_un()
      address.sun_family = sa_family_t(AF_UNIX)
      let chars = path.utf8CString
      precondition(chars.count <= 104, "the run's folder is too deep for a socket")
      withUnsafeMutableBytes(of: &address.sun_path) { room in chars.withUnsafeBytes { room.copyMemory(from: $0) } }
      let door = socket(AF_UNIX, SOCK_STREAM, 0)
      let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(door, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
      precondition(bound == 0 && listen(door, 8) == 0)
      chmod(path, 0o600)
      self.door = door
      Thread.detachNewThread { [self] in
        while true {
          let fd = accept(door, nil, nil)
          guard fd >= 0 else { return }
          var on: Int32 = 1
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
          Thread.detachNewThread { [self] in serve(fd) }
        }
      }
    }

    func stop() {
      shutdown(door, SHUT_RDWR); Darwin.close(door)
      callers.value.forEach { shutdown($0.fd, SHUT_RDWR) }
      unlink(path)
    }

    private func put(_ fd: Int32, _ bytes: [UInt8]) {
      var sent = 0
      while sent < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress! + sent, bytes.count - sent, 0) }
        guard count > 0 else { return }
        sent += count
      }
    }
    private func say(_ fd: Int32, _ body: [UInt8]) {
      let head: [UInt8] = switch body.count {
      case ..<126: [0x81, UInt8(body.count)]
      case ..<65_536: [0x81, 126] + withUnsafeBytes(of: UInt16(body.count).bigEndian, Array.init)
      default: [0x81, 127] + withUnsafeBytes(of: UInt64(body.count).bigEndian, Array.init)
      }
      line.async { [self] in put(fd, head + body) }
    }
    /// A request goes to both connections, as Codex sends it. Anything else goes only to the one that didn't refuse it.
    func tell(_ body: [UInt8], both: Bool) { for caller in callers.value where both || !caller.quiet { say(caller.fd, body) } }

    private func serve(_ fd: Int32) {
      var room: [UInt8] = [], part = [UInt8](repeating: 0, count: 65_536)
      func more() -> Bool {
        let count = Darwin.read(fd, &part, part.count)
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
      put(fd, Array("HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: \(proof)\r\n\r\n".utf8))
      while true {
        while room.count < 14 { if room.count >= 2, room.count >= 6 + Int(room[1] & 127) { break }; guard more() else { return } }
        let small = Int(room[1] & 127), extra = small == 126 ? 2 : small == 127 ? 8 : 0
        let size = extra == 0 ? small : room[2..<(2 + extra)].reduce(0) { $0 << 8 | Int($1) }
        while room.count < 6 + extra + size { guard more() else { return } }
        let mask = Array(room[(2 + extra)..<(6 + extra)]), kind = room[0] & 15
        let body = room[(6 + extra)..<(6 + extra + size)].enumerated().map { $1 ^ mask[$0 & 3] }
        room.removeFirst(6 + extra + size)
        if kind == 1 { hear(fd, String(decoding: body, as: UTF8.self)) }
      }
    }

    private func hear(_ fd: Int32, _ text: String) {
      let all = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
      guard let method = all["method"] as? String else { return answers.edit { $0.append(text) } }
      guard let id = all["id"] as? Int else { return }
      let params = all["params"] as? [String: Any], thread = params?["threadId"] as? String ?? ""
      func reply(_ result: String) { say(fd, Array(#"{"id":\#(id),"result":\#(result)}"#.utf8)) }
      switch method {
      case "initialize":
        let refused = (params?["capabilities"] as? [String: Any])?["optOutNotificationMethods"] as? [String] ?? []
        callers.edit { $0.append((fd, refused.contains("item/started"))) }
        reply(#"{"userAgent":"orbit/0.180.0 (Mac OS)","codexHome":\#(CodexMessage.json(home))}"#)
      case "thread/loaded/list": reply(#"{"data":\#(CodexMessage.json(threads.keys.sorted()))}"#)
      case "thread/read", "thread/resume":
        guard let body = threads[thread] else { return say(fd, Array(#"{"error":{"code":-32600,"message":"no such thread"},"id":\#(id)}"#.utf8)) }
        reply(#"{"thread":\#(body)}"#)
        if method == "thread/resume" { joins.edit { $0 += 1 } }
      case "thread/unsubscribe": reply(#"{"status":"unsubscribed"}"#)
      default: say(fd, Array(#"{"error":{"code":-32600,"message":"no account"},"id":\#(id)}"#.utf8))
      }
    }
  }

  // MARK: Made-up messages

  nonisolated static let folder = "/Users/x/storefront", active = #"{"type":"active","activeFlags":[]}"#, waits = #"{"type":"active","activeFlags":["waitingOnApproval"]}"#
  nonisolated static let clock = Date(timeIntervalSince1970: Double(Int(Date().timeIntervalSince1970))) // it stands still in each case
  nonisolated static func ms(_ ago: Double) -> Int { Int((clock.timeIntervalSince1970 - ago) * 1000) }
  nonisolated static func turn(_ ago: Double, _ tail: Int = 1) -> String {
    let time = String(format: "%012llx", ms(ago))
    return "\(time.prefix(8))-\(time.dropFirst(8))-7000-8000-\(String(format: "%012x", tail))"
  }
  nonisolated static func thread(_ id: String, _ status: String = active, parent: String? = nil) -> String {
    #"{"id":"\#(id)","parentThreadId":\#(parent.map(CodexMessage.json) ?? "null"),"preview":"SECRET","ephemeral":false,"model":"gpt-6.1","createdAt":\#(ms(3600) / 1000),"status":\#(status),"cwd":"\#(folder)","name":"Page \#(id)","turns":[]}"#
  }
  static func note(_ method: String, _ params: String) -> String { #"{"method":"\#(method)","params":\#(params)}"# }
  static func status(_ id: String, _ status: String) -> String { note("thread/status/changed", #"{"threadId":"\#(id)","status":\#(status)}"#) }
  static func step(_ id: String, _ command: String, ended: String? = nil, thread: String = "one", ago: Double = 5, turn: String = turn(60)) -> String {
    let item = #"{"type":"commandExecution","id":"\#(id)","command":\#(CodexMessage.json(command)),"cwd":"\#(folder)","processId":"77","source":"unifiedExecStartup","status":"\#(ended ?? "inProgress")","commandActions":[{"type":"unknown","command":"x"}],"aggregatedOutput":\#(ended == nil ? "null" : #""SECRET\n\u001b[1m""#),"exitCode":\#(ended == nil ? "null" : "0"),"durationMs":12.5}"#
    return note(ended == nil ? "item/started" : "item/completed", #"{"item":\#(item),"threadId":"\#(thread)","turnId":"\#(turn)","\#(ended == nil ? "startedAtMs" : "completedAtMs")":\#(ms(ago))}"#)
  }
  static func other(_ body: String, ended: Bool = false, ago: Double = 5) -> String {
    note(ended ? "item/completed" : "item/started", #"{"item":{\#(body)},"threadId":"one","turnId":"\#(turn(60))","\#(ended ? "completedAtMs" : "startedAtMs")":\#(ms(ago))}"#)
  }
  static func used(_ input: Int, _ output: Int, last: (Int, Int), thread: String = "one") -> String {
    func count(_ input: Int, _ output: Int) -> String { #"{"totalTokens":\#(input + output),"inputTokens":\#(input),"cachedInputTokens":\#(input / 2),"outputTokens":\#(output),"reasoningOutputTokens":0}"# }
    return note("thread/tokenUsage/updated", #"{"threadId":"\#(thread)","turnId":"\#(turn(60))","tokenUsage":{"total":\#(count(input, output)),"last":\#(count(last.0, last.1)),"modelContextWindow":258400}}"#)
  }
  static func limits(_ first: String, _ second: String = "41", id: String = #""codex""#) -> String {
    note("account/rateLimits/updated", #"{"rateLimits":{"limitId":\#(id),"limitName":null,"primary":{"usedPercent":\#(first),"windowDurationMins":300,"resetsAt":1900000000},"secondary":{"usedPercent":\#(second),"windowDurationMins":10080,"resetsAt":null},"credits":null,"planType":"pro"}}"#)
  }
  static func ask(_ number: String, _ command: String, item: String = "c1", thread: String = "one", more: String = "") -> String {
    #"{"method":"item/commandExecution/requestApproval","id":\#(number),"params":{"kind":"command","threadId":"\#(thread)","turnId":"t","itemId":"\#(item)","startedAtMs":\#(ms(3)),"environmentId":"local","reason":"to test","command":\#(CodexMessage.json(command)),"cwd":"\#(folder)","commandActions":[],"proposedExecpolicyAmendment":["npm"],"availableDecisions":["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["npm","test"]}},"cancel"]\#(more)}}"#
  }
  static func ask(_ number: String, kind: String, _ params: String) -> String { #"{"method":"\#(kind)","id":\#(number),"params":\#(params)}"# }

  /// Every kind Orbit uses, in one life of three sessions.
  static var life: [[String]] {
    [[note("thread/started", #"{"thread":\#(thread("new"))}"#), limits("12.4"), step("c1", "/bin/zsh -lc 'npm test'"), step("d1", "ls", thread: "two")],
     [step("c1", "/bin/zsh -lc 'npm test'", ended: "completed", ago: 2), used(1000, 50, last: (1000, 50)), limits("12.4"),
      note("thread/name/updated", #"{"threadId":"one","threadName":"Pay \"now\" é"}"#), note("thread/settings/updated", #"{"threadId":"two","threadSettings":{"model":"gpt-6.1-mini","cwd":"/"}}"#)],
     [other(#""type":"reasoning","id":"r1","summary":["SECRET"],"content":[]"#, ended: true, ago: 1.5), other(#""type":"fileChange","id":"f1","status":"inProgress","changes":[{"path":"\#(folder)/a.txt","kind":{"type":"update","move_path":null},"diff":"SECRET"}]"#),
      note("item/fileChange/patchUpdated", #"{"threadId":"one","turnId":"\#(turn(60))","itemId":"f1","changes":[{"path":"\#(folder)/b.txt","kind":{"type":"add"},"diff":"SECRET"}]}"#),
      ask("0", kind: "item/fileChange/requestApproval", #"{"threadId":"one","turnId":"t","itemId":"f1","startedAtMs":\#(ms(3)),"reason":null,"grantRoot":null}"#), status("one", waits)],
     [note("serverRequest/resolved", #"{"threadId":"one","requestId":0}"#), status("one", active), step("c2", "/bin/zsh -lc 'npm start'"), ask("7", "/bin/zsh -lc 'npm start'", item: "c2"), status("one", waits)],
     [status("two", #"{"type":"idle"}"#), other(#""type":"mcpToolCall","id":"m1","tool":"look","arguments":{"a":[1,-2.5e3,true]}"#), note("thread/closed", #"{"threadId":"new"}"#)]]
  }

  // MARK: Orbit's side

  static func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
  static func get<T: Sendable>(_ value: @escaping @Sendable () async -> T) -> T {
    var result: T?
    Task { @MainActor in result = await value() }
    let end = Date(timeIntervalSinceNow: 10)
    while result == nil, Date() < end { settle(0.002) }
    return result!
  }

  /// Requests, and word that one is over, come on both connections. Told by the made-up text before it's written another way.
  static func isForBoth(_ text: String) -> Bool {
    text.hasPrefix(#"{"method":"serverRequest/"#) || text.hasPrefix(#"{"note""#) || text.firstRange(of: /^\{"method":"[^"]*","id":/) != nil
  }

  static var number = 0
  /// What a person sees after each round of messages. Times are seconds before this case's clock, and IDs are left out.
  static func see(_ rounds: [[String]], _ change: (String) -> String = { $0 }, answer: Bool = false) -> String {
    number += 1
    let names = ["one", "two", "helper", "new"], server = Server("\(number)", ["one": thread("one"), "two": thread("two"), "helper": thread("helper", parent: "two")])
    let ahead = Box(0.0), wakes = Box(0)
    let adapter = CodexAdapter([server.home], projects: { true }, wake: { wakes.edit { $0 += 1 } }, clock: { clock + ahead.value })
    var name: [NativeKey: String] = [:], lines: [String] = []
    for id in names { name[CodexAdapter.key(id, in: server.home)] = id }
    func ago(_ date: Date?) -> String { date.map { String(format: "%.1f", clock.timeIntervalSince($0)) } ?? "-" }
    func look(_ round: Int) {
      let woke = wakes.value
      var rows = get { await adapter.changes() }
      settle(0.02)
      rows += get { await adapter.changes() } // nothing is told twice
      let news = get { await adapter.news() }
      lines.append("\(round) woke \(woke > 0) rows " + (rows.isEmpty ? "none" : rows.map { "\(name[$0.key!] ?? "?"):\($0.state!.value)\($0.state!.estimated ? "~" : "") \($0.model?.value ?? "-") turn \(ago($0.turnStarted?.value)) end \(ago($0.ended?.value))" }.joined(separator: ", ")))
      guard let news else { return lines.append("  no news") }
      for id in names {
        guard let key = name.first(where: { $0.value == id })?.key, let d = news.details[key] else { continue }
        lines.append("  \(id) [\(d.title ?? "-")] \(d.model ?? "-") does [\(d.action ?? "-")] \(d.input ?? -1)/\(d.cache ?? -1)/\(d.output ?? -1) room \(d.contextUsed ?? -1)/\(d.context ?? -1) rate \(d.rate.map { String(format: "%.2f", $0) } ?? "-")")
        for c in news.commands[key] ?? [] { lines.append("    \(c.id) [\(c.text.prefix(40))]\(c.text.utf8.count)\(c.cut ? " cut" : "") from \(ago(c.started)) to \(ago(c.ended))\(c.failed ? " failed" : "")\(c.asked ? " asked" : "")") }
      }
      for a in news.asks { lines.append("  ASK \(name[a.key] ?? "?") \(a.kind) \(a.tool) [\(a.body.prefix(60))]\(a.body.utf8.count) \(a.answers.map { "\($0)" }.sorted()) \(a.always == nil ? "" : "rule ")place=\(a.place ?? "-") note=\(a.note ?? "-") at \(ago(a.asked))") }
      if !news.limits.isEmpty { lines.append("  limits " + news.limits.sorted { $0.window < $1.window }.map { "\($0.window) \($0.used) \(ago($0.at)) \($0.resets.map { String(Int($0.timeIntervalSince1970)) } ?? "-")" }.joined(separator: ", ")) }
      lines.append("  spent \(news.spent) updated \(ago(news.updated))")
      if answer, let first = news.asks.first { lines.append("  answered \(adapter.answer(first.id, .allow))") }
    }
    for _ in 0..<3 { _ = get { await adapter.changes() }; settle(0.02) }
    let end = Date(timeIntervalSinceNow: 3)
    while server.joins.value < 6, Date() < end { _ = get { await adapter.changes() }; settle(0.01) }
    check(server.joins.value == 6, "both connections joined the three sessions of case \(number)")
    _ = get { await adapter.changes() }; _ = get { await adapter.news() }
    for (i, round) in rounds.enumerated() {
      (ahead.value, wakes.value) = (Double(i + 1), 0)
      for text in round { server.tell(Array(change(text).utf8), both: isForBoth(text)) }
      settle(0.06)
      look(i + 1)
    }
    settle(answer ? 0.05 : 0)
    if answer { lines.append("sent " + server.answers.value.joined(separator: " ")) }
    _ = get { await adapter.close() }
    server.stop()
    return lines.joined(separator: "\n")
  }

  /// The same message written another way: the keys in another order, room between the parts, or every letter escaped.
  static func written(_ text: String, down: Bool, roomy: Bool = false, escaped: Bool = false) -> String {
    func word(_ text: String) -> String { escaped ? "\"" + text.utf16.map { String(format: "\\u%04X", $0) }.joined() + "\"" : CodexMessage.json(text) }
    let gap = roomy ? " \n\t" : ""
    func write(_ value: Any) -> String {
      switch value {
      case let all as [String: Any]: "{" + gap + all.keys.sorted { down ? $0 > $1 : $0 < $1 }.map { word($0) + gap + ":" + gap + write(all[$0]!) }.joined(separator: gap + "," + gap) + gap + "}"
      case let all as [Any]: "[" + gap + all.map(write).joined(separator: gap + "," + gap) + gap + "]"
      case let text as String: word(text)
      case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): number.boolValue ? "true" : "false"
      case let number as NSNumber: "\(number)"
      default: "null"
      }
    }
    return write(try! JSONSerialization.jsonObject(with: Data(text.utf8)))
  }

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    signal(SIGPIPE, SIG_IGN)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    for (name, part) in [("reading", reading), ("in pieces", pieces), ("known kinds", known), ("other kinds", unknown), ("a kind in a text", inText), ("broken", broken), ("again", again), ("requests", requests), ("many rows", rows)] as [(String, () -> Void)] {
      let before = (passed, failures)
      part()
      print("PART \(name): \(passed - before.0) passed, \(failures - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS Codex's messages mean what they meant")
  }

  // MARK: Reading alone

  static let module = String(reflecting: CodexMessage.self).replacingOccurrences(of: "CodexMessage", with: "")
  static func said(_ bytes: [UInt8]) -> String {
    guard var message = CodexMessage(bytes) else { return "nothing" }
    let others = message.others.sorted()
    message.others = []
    message.windows.sort { ($0.minutes ?? 0) < ($1.minutes ?? 0) } // they stand in the order of their keys
    return "\(message) \(others)".replacingOccurrences(of: module, with: "") // the same in whatever this is built into
  }
  /// The number of messages, how many were taken, and one sum over all that was read in them. Times are fixed here, so the sum is.
  static func sum(_ all: [[UInt8]]) -> String {
    var hash = SHA256(), taken = 0
    for bytes in all { let text = said(bytes); taken += text == "nothing" ? 0 : 1; hash.update(data: Data((text + "\n").utf8)) }
    return "\(all.count) \(taken) " + hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
  }
  static func fixed(_ text: String) -> String { // the times of this run become the same ones each time
    text.replacingOccurrences(of: turn(60), with: "0190b2f0-1111-7000-8000-000000000001").replacing(/\b1[7-9]\d{11}\b/) { _ in "1790000000123" }.replacing(/"createdAt":\d+/) { _ in #""createdAt":1790000000"# }
  }
  static var corpus: [String] {
    let more = [ask("\"a-1\"", "rm -rf build", more: #","extra":{"a":null},"odd":null"#), ask("3", kind: "item/tool/requestUserInput", #"{"threadId":"one","questions":[{"question":"SECRET"}]}"#),
                ask("4", kind: "item/permissions/requestApproval", #"{"threadId":"one","permissions":{"network":true}}"#), ask("5", kind: "mcpServer/elicitation/request", #"{"threadId":"one","message":"SECRET"}"#),
                note("some/newKind", #"{"threadId":"one","status":\#(waits),"new":[1,2]}"#), note("turn/completed", #"{"threadId":"one","turn":{"id":"t","items":[]}}"#), #"{"id":3,"result":{"data":["a","b"]}}"#, #"{"id":4,"error":{"code":-1}}"#]
    return (life.flatMap { $0 } + more).map(fixed)
  }

  static func reading() {
    same("read as they come", sum(corpus.map { Array($0.utf8) }))
    for (name, down, roomy, escaped) in [("up", false, false, false), ("down", true, false, false), ("roomy", true, true, false), ("escaped", false, false, true)] {
      let new = corpus.map { Array(written($0, down: down, roomy: roomy, escaped: escaped).utf8) }
      check(zip(corpus, new).allSatisfy { said(Array($0.utf8)) == said($1) }, "each message written another way (\(name)) reads the same")
    }
    let short = corpus.filter { $0.utf8.count < 700 }.map { Array($0.utf8) }
    same("every cut", sum(short.flatMap { bytes in (0..<bytes.count).map { Array(bytes.prefix($0)) } }))
    let bad: [UInt8] = [0x22, 0x5C, 0x7B, 0x7D, 0x5D, 0x2C, 0x3A, 0x00, 0x0A, 0xFF, 0xC3, 0x39, 0x20, 0x6E, 0x2D, 0x65]
    same("a wrong byte anywhere", sum(short.enumerated().flatMap { n, bytes in bytes.indices.map { at in var bytes = bytes; bytes[at] = bad[(at + n) % bad.count]; return bytes } }))
    same("a byte too few or too many", sum(short.flatMap { bytes in stride(from: 0, to: bytes.count, by: 3).flatMap { at in [Array(bytes[..<at] + bytes[(at + 1)...]), Array(bytes[...at] + bytes[at...])] } }))
    let words = ["0", "-0", "-", "007", "12", "1.5", "1e3", "1E3", "1e999", "-1e999", "1.", ".5", "+1", "1-2", "e", "nan", "inf", "0x10", "null", "nul", "nulls", "true", "truer", "false", "falsetrue", "null1", "True", "12a",
                 "123456789012345678", "1234567890123456789", "12345678901234567890", String(repeating: "9", count: 39), String(repeating: "9", count: 40), String(repeating: "9", count: 41), "", " 5 ", "5 5", "{}", "[]", "\"\"", "[1,]", "[,1]", "{\"a\"}", "{\"a\":1,}", "\"\\x\"", "\"\\uD800\"", "\"\\uD83D\\uDE00\"", "\"a\tb\""]
    var over: [[UInt8]] = [], taken: [[UInt8]] = []
    for word in words {
      let bodies: [String] = [#"{"method":"a","x":\#(word)}"#, #"{"method":"a","x":[\#(word)]}"#, #"{"method":"a","x":\#(word)"#, #"{"method":"a","params":{"item":{"id":"i","new":\#(word),"type":"plan"}}}"#]
      for body in bodies { over.append(Array(body.utf8)) }
    }
    same("words where they're stepped over", sum(over))
    for word in words {
      let bodies: [String] = ["\"id\":\(word)", "\"method\":\(word)", #""method":"a","params":{"startedAtMs":\#(word),"threadId":"x"}"#, #""method":"a","params":{"threadId":\#(word)}"#,
                              #""method":"a","params":{"availableDecisions":\#(word)}"#, #""method":"a","params":{"later":\#(word)}"#]
      for body in bodies { taken.append(Array("{\(body)}".utf8)) }
    }
    same("words where they're used", sum(taken))
    let sizes = [("threadId", 128), ("itemId", 256), ("threadName", 400), ("reason", 500), ("kind", 64), ("cwd", 4096), ("command", 8192)]
    var texts: [[UInt8]] = []
    for (key, limit) in sizes {
      for size in [limit - 1, limit, limit + 1, limit + 5] {
        for part in ["x", "é", "\\n", "\\u00e9"] {
          let text = String(repeating: part, count: part == "é" ? size / 2 : size - 1)
          texts.append(Array(#"{"method":"a","params":{"\#(key)":"y\#(text)"}}"#.utf8))
        }
      }
    }
    same("texts at their limit", sum(texts))
    let long = String(repeating: "k", count: 255)
    let twenty = (0..<20).map { "\"k\($0)\":1" }.joined(separator: ","), twice = (0..<20).map { "\"k\($0 % 19)\":1" }.joined(separator: ",")
    func deep(_ count: Int) -> String { String(repeating: "[", count: count) + String(repeating: "]", count: count) }
    let keys: [String] = [
      #"{"method":"a","method":"b"}"#, #"{"method":"a","m\u0065thod":"b"}"#, #"{"method":"a","\#(long)":1,"\#(long)l":2}"#, #"{"method":"a","\#(long)ll":1,"\#(long)lll":2}"#, #"{"method":"a","params":{"\#(long)ll":1}}"#,
      #"{"method":"a",\#(twenty)}"#, #"{"method":"a",\#(twice)}"#, "[]", "5", "\"x\"", "{}", " {\"method\":\"a\"} ", "{\"method\":\"a\"} x", "{\"method\":\"a\"}{}",
      #"{"method":"a","x":\#(deep(250))}"#, #"{"method":"a","x":\#(deep(300))}"#,
    ]
    same("keys: twice, long, many", sum(keys.map { Array($0.utf8) }))
  }

  /// Claude Code's side reads with the same code, but in the pieces a pipe gives.
  static func pieces() {
    func walk(_ input: inout ClaudeInput, _ out: inout [String]) throws {
      _ = try input.object { input, key in
        out.append(key)
        switch key {
        case "params", "item", "tokenUsage", "total", "rateLimits", "primary": try walk(&input, &out)
        case "commandActions", "status": try input.skip()
        case "startedAtMs", "id", "usedPercent": out.append(try input.plain(40) ?? "-")
        default: let text = try input.text(20); out.append((text?.value ?? "-") + (text?.cut == true ? "…" : ""))
        }
      }
    }
    func read(_ bytes: [UInt8], _ size: Int) -> [String] {
      var rest = bytes[...], out: [String] = []
      var input = ClaudeInput { defer { rest = rest.dropFirst(size) }; return Array(rest.prefix(size)) }
      do { try walk(&input, &out); try input.finish() } catch { out.append("refused") }
      return out
    }
    for size in [1, 2, 3, 7, 64] {
      check((corpus + corpus.map { written($0, down: true, escaped: true) } + corpus.map { String($0.dropLast()) }).allSatisfy { read(Array($0.utf8), size) == read(Array($0.utf8), 1 << 20) }, "in pieces of \(size) bytes it reads the same as whole")
    }
  }

  // MARK: Rows and requests

  static func known() {
    let plain = see(life)
    same("a life", plain)
    for (name, down, roomy, escaped) in [("the keys the other way round", true, false, false), ("the keys in order", false, false, false), ("room between the parts", true, true, false)] {
      check(see(life) { written($0, down: down, roomy: roomy, escaped: escaped) } == plain, "the same rows and requests with \(name)")
    }
    check(see(life) { $0.replacingOccurrences(of: #""params":"#, with: #""p\u0061rams":"#).replacingOccurrences(of: #""threadId":"#, with: #""thr\u0065adId":"#).replacingOccurrences(of: "requestApproval", with: "\\u0072equestApproval") } == plain, "the same rows and requests with letters of the names escaped")
  }

  static func unknown() {
    same("unknown kinds", see([[note("some/newKind", #"{"threadId":"one","status":\#(waits)}"#)], [note("some/newKind", #"{"threadId":"one","turnId":"\#(turn(30, 2))","new":{"a":1}}"#)], [note("some/newKind", #"{"words":"x"}"#), note("item/newKind", "null")],
                             [note("turn/completed", #"{"threadId":"one","turn":{"items":[]}}"#)], [note("thread/archived", #"{"threadId":"two"}"#)], [limits("3", id: #""gpt-x""#)], [limits("4", id: "null")],
                             [ask("9", kind: "some/requestNew", #"{"threadId":"one"}"#)], [other(#""type":"newItem","id":"n""#)]]))
  }

  static func inText() {
    let words = #"echo '"method":"item/commandExecution/requestApproval","id":5' account/rateLimits/updated"#
    same("a kind's name in a text", see([[step("c1", words)], [step("c1", words, ended: "completed", ago: 2)],
      [note("thread/name/updated", #"{"threadId":"one","threadName":"\"method\":\"account/rateLimits/updated\""}"#)], [ask("5", "echo account/rateLimits/updated thread/closed item/agentMessage/delta")],
      [#"{"params":{"threadId":"one","threadName":"item/agentMessage/delta","method":"thread/closed"},"method":"thread/name/updated"}"#],
      [#"{"note":"account/rateLimits/updated","params":{"threadId":"one","itemId":"x","command":"ls turn/completed","cwd":"\#(folder)","reason":"\"method\":\"turn/completed\""},"id":6,"method":"item/commandExecution/requestApproval"}"#]]))
  }

  static func broken() {
    let good = step("c1", "/bin/zsh -lc 'npm test'"), asked = ask("5", "npm test")
    same("broken, cut and long", see([[String(good.dropLast(30)), "{", "", "[]", good + "x"], [good], [String(asked.dropLast(2)), asked.replacingOccurrences(of: #""id":5"#, with: #""id":5,"id":5"#)], [asked],
      [note("thread/name/updated", #"{"threadId":"one","threadName":"a\#("\u{1}")b"}"#), note("thread/name/updated", #"{"threadId":"one","threadName":"\uD800"}"#)],
      [step("c2", String(repeating: "é", count: 5000))], [note("thread/name/updated", #"{"threadId":"one","threadName":"too long","rest":"\#(String(repeating: "z", count: 1 << 20))"}"#), note("thread/name/updated", #"{"threadId":"two","threadName":"after it","rest":"\#(String(repeating: "z", count: 400_000))"}"#)]]))
  }

  /// The limits come after each step of each session, mostly the very same bytes. What they change is the time, and that must still move.
  static func again() {
    let twelve = limits("12.4"), one = limits("12.4").replacingOccurrences(of: #","windowDurationMins":10080"#, with: "")
    same("told again", see([[twelve], [twelve], [twelve, twelve], [limits("13.6")], [twelve], [one], [limits("20", "101")], [twelve], [limits("50", id: #""gpt-x""#)], [limits("50", id: #""gpt-x""#), twelve], [String(twelve.dropLast())], [twelve]]))
    same("steps told again", see([[step("c1", "a"), step("c1", "a")], [step("c1", "a", ended: "failed", ago: 2), step("c1", "a", ended: "failed", ago: 2)], [step("c1", "a")], [used(10, 1, last: (10, 1)), used(10, 1, last: (10, 1))], [status("one", waits), status("one", waits)]]))
  }

  static func requests() {
    same("each kind of request", see([[ask("1", "/bin/zsh -lc 'npm test'")], [ask("2", kind: "item/fileChange/requestApproval", #"{"threadId":"two","itemId":"none"}"#)], [ask("3", kind: "item/tool/requestUserInput", #"{"threadId":"one","questions":[]}"#)],
      [ask("4", kind: "item/permissions/requestApproval", #"{"threadId":"one","permissions":{}}"#), ask("\"5\"", kind: "mcpServer/elicitation/request", #"{"threadId":"two"}"#)], [ask("1", "/bin/zsh -lc 'npm test'")], [ask("1", "another")],
      [note("serverRequest/resolved", #"{"threadId":"one","requestId":3}"#)], [note("serverRequest/resolved", #"{"requestId":"5","threadId":"two"}"#)]]))
    same("two at once, in order", see([[ask("1", "first"), ask("2", "second", item: "c2"), ask("3", "third", thread: "two"), limits("1"), step("c9", "x")]]))
    same("an odd request", see([[ask("1", "npm test", more: #","later":{"a":1}"#)], [ask("2", "npm test", thread: "two", more: #","later":null"#)], [ask("3", "npm test", thread: "helper")], [status("helper", waits)], [status("helper", active)]]))
    same("an answer", see([[step("c1", "/bin/zsh -lc 'npm test'"), ask("41", "/bin/zsh -lc 'npm test'")], [limits("2")]], answer: true))
    // With a hundred other messages before it and after it, a request still comes, at once and whole.
    let crowd = (0..<100).flatMap { [step("n\($0)", "ls"), limits("\($0 % 3)"), used($0, 1, last: ($0, 1))] }
    same("a request in a crowd", see([crowd + [ask("1", "npm test", item: "n99")] + crowd]))
  }

  /// A row is told when something on it changed, and only then, in the order of the sessions.
  static func rows() {
    same("which rows are told", see([[], [status("two", waits)], [status("one", waits), status("two", active)], [step("x", "a", turn: turn(20, 3)), step("y", "b", thread: "two", turn: turn(10, 4))], [], [note("thread/settings/updated", #"{"threadId":"one","threadSettings":{"model":"other"}}"#)],
      [status("helper", waits)], [note("thread/name/updated", #"{"threadId":"one","threadName":"new name"}"#)], [status("helper", active), note("thread/closed", #"{"threadId":"one"}"#)], []]))
  }

  // MARK: As it was

  static let before: [String: String] = [
    "read as they come": "30 30 671ac82e6072359c",
    "every cut": "6261 0 57e820809fdce180",
    "a wrong byte anywhere": "6261 2754 17f45aa181ece60b",
    "a byte too few or too many": "4190 2865 61e709864fbe9064",
    "words where they're stepped over": "192 82 5ca03aa22f5d389d",
    "words where they're used": "288 114 ca8f45951cb08293",
    "texts at their limit": "112 112 2731aa2e0e36cb77",
    "keys: twice, long, many": "16 5 b8a61c92a8275ddf",
    "a life": #"""
      1 woke false rows new:working gpt-6.1 turn - end -, one:working gpt-6.1 turn 60.0 end -, two:working gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run npm test] -1/-1/-1 room -1/-1 rate -
          c1 [npm test]8 from 5.0 to -
        two [Page two] gpt-6.1 does [Run ls] -1/-1/-1 room -1/-1 rate -
          d1 [ls]2 from 5.0 to -
        new [Page new] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -1.0 1900000000, 7 days 41 -1.0 -
        spent 0 updated -1.0
      2 woke false rows two:working gpt-6.1-mini turn 60.0 end -
        one [Pay "now" é] gpt-6.1 does [-] 500/500/50 room 1050/258400 rate -
          c1 [npm test]8 from 5.0 to 2.0
        two [Page two] gpt-6.1-mini does [Run ls] -1/-1/-1 room -1/-1 rate -
          d1 [ls]2 from 5.0 to -
        new [Page new] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -2.0 1900000000, 7 days 41 -2.0 -
        spent 1050 updated -2.0
      3 woke true rows one:waiting gpt-6.1 turn 60.0 end -
        one [Pay "now" é] gpt-6.1 does [Edit a.txt] 500/500/50 room 1050/258400 rate -
          c1 [npm test]8 from 5.0 to 2.0
        two [Page two] gpt-6.1-mini does [Run ls] -1/-1/-1 room -1/-1 rate -
          d1 [ls]2 from 5.0 to -
        new [Page new] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one edit fileChange [Add b.txt]9 ["allow", "deny"] place=- note=- at 3.0
        limits 5 hours 12 -2.0 1900000000, 7 days 41 -2.0 -
        spent 0 updated -3.0
      4 woke true rows one:waiting gpt-6.1 turn 60.0 end -
        one [Pay "now" é] gpt-6.1 does [Run npm start] 500/500/50 room 1050/258400 rate -
          c1 [npm test]8 from 5.0 to 2.0
          c2 [npm start]9 from 5.0 to - asked
        two [Page two] gpt-6.1-mini does [Run ls] -1/-1/-1 room -1/-1 rate -
          d1 [ls]2 from 5.0 to -
        new [Page new] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm start]9 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        limits 5 hours 12 -2.0 1900000000, 7 days 41 -2.0 -
        spent 0 updated -4.0
      5 woke false rows new:ended - turn - end -5.0, two:yourTurn gpt-6.1-mini turn - end -
        one [Pay "now" é] gpt-6.1 does [look] 500/500/50 room 1050/258400 rate -
          c1 [npm test]8 from 5.0 to 2.0
          c2 [npm start]9 from 5.0 to - asked
        two [Page two] gpt-6.1-mini does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm start]9 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        limits 5 hours 12 -2.0 1900000000, 7 days 41 -2.0 -
        spent 0 updated -5.0
      """#,
    "unknown kinds": #"""
      1 woke false rows one:waiting gpt-6.1 turn - end -
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -1.0
      2 woke false rows one:waiting gpt-6.1 turn 30.0 end -
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -2.0
      3 woke false rows none
        no news
      4 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -4.0
      5 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -5.0
      6 woke false rows none
        no news
      7 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 4 -7.0 1900000000, 7 days 41 -7.0 -
        spent 0 updated -7.0
      8 woke false rows none
        no news
      9 woke false rows one:waiting gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 4 -7.0 1900000000, 7 days 41 -7.0 -
        spent 0 updated -9.0
      """#,
    "a kind's name in a text": #"""
      1 woke false rows one:working gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run echo '"method":"item/commandExecution/requestApproval","id":5' account/rateLimits/updated] -1/-1/-1 room -1/-1 rate -
          c1 [echo '"method":"item/commandExecution/re]89 from 5.0 to -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -1.0
      2 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
          c1 [echo '"method":"item/commandExecution/re]89 from 5.0 to 2.0
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -2.0
      3 woke false rows none
        one ["method":"account/rateLimits/updated"] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
          c1 [echo '"method":"item/commandExecution/re]89 from 5.0 to 2.0
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -3.0
      4 woke true rows none
        one ["method":"account/rateLimits/updated"] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
          c1 [echo '"method":"item/commandExecution/re]89 from 5.0 to 2.0
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [echo account/rateLimits/updated thread/closed item/agentMess]69 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -4.0
      5 woke false rows none
        one [item/agentMessage/delta] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
          c1 [echo '"method":"item/commandExecution/re]89 from 5.0 to 2.0
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [echo account/rateLimits/updated thread/closed item/agentMess]69 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -5.0
      6 woke true rows none
        one [item/agentMessage/delta] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
          c1 [echo '"method":"item/commandExecution/re]89 from 5.0 to 2.0
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [echo account/rateLimits/updated thread/closed item/agentMess]69 [] place=- note=Codex says: “to test” at 3.0
        ASK one command commandExecution [ls turn/completed]17 [] place=- note=Codex says: “'method':'turn/completed'” at -6.0
        spent 0 updated -6.0
      """#,
    "broken, cut and long": #"""
      1 woke false rows none
        no news
      2 woke false rows one:working gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run npm test] -1/-1/-1 room -1/-1 rate -
          c1 [npm test]8 from 5.0 to -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -2.0
      3 woke false rows none
        no news
      4 woke true rows none
        one [Page one] gpt-6.1 does [Run npm test] -1/-1/-1 room -1/-1 rate -
          c1 [npm test]8 from 5.0 to - asked
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -4.0
      5 woke false rows none
        no news
      6 woke false rows none
        one [Page one] gpt-6.1 does [Run ééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééé…] -1/-1/-1 room -1/-1 rate -
          c1 [npm test]8 from 5.0 to - asked
          c2 [éééééééééééééééééééééééééééééééééééééééé]8190 cut from 5.0 to -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -6.0
      7 woke false rows none
        one [Page one] gpt-6.1 does [Run ééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééé…] -1/-1/-1 room -1/-1 rate -
          c1 [npm test]8 from 5.0 to - asked
          c2 [éééééééééééééééééééééééééééééééééééééééé]8190 cut from 5.0 to -
        two [after it] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -7.0
      """#,
    "told again": #"""
      1 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -1.0 1900000000, 7 days 41 -1.0 -
        spent 0 updated -1.0
      2 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -2.0 1900000000, 7 days 41 -2.0 -
        spent 0 updated -2.0
      3 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -3.0 1900000000, 7 days 41 -3.0 -
        spent 0 updated -3.0
      4 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 14 -4.0 1900000000, 7 days 41 -4.0 -
        spent 0 updated -4.0
      5 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -5.0 1900000000, 7 days 41 -5.0 -
        spent 0 updated -5.0
      6 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -6.0 1900000000, 7 days 41 -5.0 -
        spent 0 updated -6.0
      7 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 20 -7.0 1900000000, 7 days 41 -5.0 -
        spent 0 updated -7.0
      8 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -8.0 1900000000, 7 days 41 -8.0 -
        spent 0 updated -8.0
      9 woke false rows none
        no news
      10 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -10.0 1900000000, 7 days 41 -10.0 -
        spent 0 updated -10.0
      11 woke false rows none
        no news
      12 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 12 -12.0 1900000000, 7 days 41 -12.0 -
        spent 0 updated -12.0
      """#,
    "steps told again": #"""
      1 woke false rows one:working gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run a] -1/-1/-1 room -1/-1 rate -
          c1 [a]1 from 5.0 to -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -1.0
      2 woke false rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
          c1 [a]1 from 5.0 to 2.0 failed
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -2.0
      3 woke false rows none
        one [Page one] gpt-6.1 does [Run a] -1/-1/-1 room -1/-1 rate -
          c1 [a]1 from 5.0 to 2.0 failed
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -3.0
      4 woke false rows none
        one [Page one] gpt-6.1 does [Run a] 5/5/1 room 11/258400 rate -
          c1 [a]1 from 5.0 to 2.0 failed
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 11 updated -4.0
      5 woke false rows one:waiting gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run a] 5/5/1 room 11/258400 rate -
          c1 [a]1 from 5.0 to 2.0 failed
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -5.0
      """#,
    "each kind of request": #"""
      1 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -1.0
      2 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        ASK two edit fileChange [fileChange]10 [] place=- note=- at -2.0
        spent 0 updated -2.0
      3 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two edit fileChange [fileChange]10 [] place=- note=- at -2.0
        ASK one other tool/requestUserInput [tool/requestUserInput]21 [] place=- note=- at -3.0
        spent 0 updated -3.0
      4 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two edit fileChange [fileChange]10 [] place=- note=- at -2.0
        ASK one other tool/requestUserInput [tool/requestUserInput]21 [] place=- note=- at -3.0
        ASK one other permissions/requestApproval [permissions/requestApproval]27 [] place=- note=- at -4.0
        ASK two other elicitation/request [elicitation/request]19 [] place=- note=- at -4.0
        spent 0 updated -4.0
      5 woke false rows none
        no news
      6 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK two edit fileChange [fileChange]10 [] place=- note=- at -2.0
        ASK one other tool/requestUserInput [tool/requestUserInput]21 [] place=- note=- at -3.0
        ASK one other permissions/requestApproval [permissions/requestApproval]27 [] place=- note=- at -4.0
        ASK two other elicitation/request [elicitation/request]19 [] place=- note=- at -4.0
        ASK one command commandExecution [another]7 [] place=- note=Codex says: “to test” at 3.0
        spent 0 updated -6.0
      7 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK two edit fileChange [fileChange]10 [] place=- note=- at -2.0
        ASK one other permissions/requestApproval [permissions/requestApproval]27 [] place=- note=- at -4.0
        ASK two other elicitation/request [elicitation/request]19 [] place=- note=- at -4.0
        ASK one command commandExecution [another]7 [] place=- note=Codex says: “to test” at 3.0
        spent 0 updated -6.0
      8 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK two edit fileChange [fileChange]10 [] place=- note=- at -2.0
        ASK one other permissions/requestApproval [permissions/requestApproval]27 [] place=- note=- at -4.0
        ASK one command commandExecution [another]7 [] place=- note=Codex says: “to test” at 3.0
        spent 0 updated -6.0
      """#,
    "two at once, in order": #"""
      1 woke true rows one:working gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run x] -1/-1/-1 room -1/-1 rate -
          c9 [x]1 from 5.0 to -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [first]5 [] place=- note=Codex says: “to test” at 3.0
        ASK one command commandExecution [second]6 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [third]5 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        limits 5 hours 1 -1.0 1900000000, 7 days 41 -1.0 -
        spent 0 updated -1.0
      """#,
    "an odd request": #"""
      1 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        spent 0 updated -1.0
      2 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -2.0
      3 woke true rows none
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        spent 0 updated -3.0
      4 woke false rows two:waiting gpt-6.1 turn - end -
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        spent 0 updated -4.0
      5 woke false rows two:working gpt-6.1 turn - end -
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        ASK two command commandExecution [npm test]8 [] place=- note=Codex says: “to test” at 3.0
        spent 0 updated -5.0
      """#,
    "an answer": #"""
      1 woke true rows one:working gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run npm test] -1/-1/-1 room -1/-1 rate -
          c1 [npm test]8 from 5.0 to - asked
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        spent 0 updated -1.0
        answered true
      2 woke false rows none
        one [Page one] gpt-6.1 does [Run npm test] -1/-1/-1 room -1/-1 rate -
          c1 [npm test]8 from 5.0 to - asked
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        limits 5 hours 2 -2.0 1900000000, 7 days 41 -2.0 -
        spent 0 updated -2.0
      sent {"id":41,"result":{"decision":"accept"}}
      """#,
    "a request in a crowd": #"""
      1 woke false rows one:working gpt-6.1 turn 60.0 end -
        one [Page one] gpt-6.1 does [Run ls] 50/49/1 room 100/258400 rate -
          n92 [ls]2 from 5.0 to -
          n93 [ls]2 from 5.0 to -
          n94 [ls]2 from 5.0 to -
          n95 [ls]2 from 5.0 to -
          n96 [ls]2 from 5.0 to -
          n97 [ls]2 from 5.0 to -
          n98 [ls]2 from 5.0 to -
          n99 [ls]2 from 5.0 to - asked
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        ASK one command commandExecution [npm test]8 ["allow", "always", "deny"] rule place=- note=Codex says: “to test” at 3.0
        limits 5 hours 0 -1.0 1900000000, 7 days 41 -1.0 -
        spent 199 updated -1.0
      """#,
    "which rows are told": #"""
      1 woke false rows none
        no news
      2 woke false rows two:waiting gpt-6.1 turn - end -
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -2.0
      3 woke false rows one:waiting gpt-6.1 turn - end -, two:working gpt-6.1 turn - end -
        one [Page one] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        two [Page two] gpt-6.1 does [-] -1/-1/-1 room -1/-1 rate -
        spent 0 updated -3.0
      4 woke false rows one:waiting gpt-6.1 turn 20.0 end -, two:working gpt-6.1 turn 10.0 end -
        one [Page one] gpt-6.1 does [Run a] -1/-1/-1 room -1/-1 rate -
          x [a]1 from 5.0 to -
        two [Page two] gpt-6.1 does [Run b] -1/-1/-1 room -1/-1 rate -
          y [b]1 from 5.0 to -
        spent 0 updated -4.0
      5 woke false rows none
        no news
      6 woke false rows one:waiting other turn 20.0 end -
        one [Page one] other does [Run a] -1/-1/-1 room -1/-1 rate -
          x [a]1 from 5.0 to -
        two [Page two] gpt-6.1 does [Run b] -1/-1/-1 room -1/-1 rate -
          y [b]1 from 5.0 to -
        spent 0 updated -6.0
      7 woke false rows two:waiting gpt-6.1 turn 10.0 end -
        one [Page one] other does [Run a] -1/-1/-1 room -1/-1 rate -
          x [a]1 from 5.0 to -
        two [Page two] gpt-6.1 does [Run b] -1/-1/-1 room -1/-1 rate -
          y [b]1 from 5.0 to -
        spent 0 updated -7.0
      8 woke false rows none
        one [new name] other does [Run a] -1/-1/-1 room -1/-1 rate -
          x [a]1 from 5.0 to -
        two [Page two] gpt-6.1 does [Run b] -1/-1/-1 room -1/-1 rate -
          y [b]1 from 5.0 to -
        spent 0 updated -8.0
      9 woke false rows one:ended - turn - end -9.0, two:working gpt-6.1 turn 10.0 end -
        two [Page two] gpt-6.1 does [Run b] -1/-1/-1 room -1/-1 rate -
          y [b]1 from 5.0 to -
        spent 0 updated -9.0
      10 woke false rows none
        no news
      """#,
  ]
}
