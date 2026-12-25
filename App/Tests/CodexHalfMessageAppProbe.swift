import AppKit
import CryptoKit
import os

/// A click on a Codex request while only half of the server's next message is here. That half may say that the request was answered
/// in the terminal already, so nothing is sent. The card stays, and a click works again once the rest has come.
/// The server is made up, as in CodexLiveAppProbe, and runs in this process. No Codex, no real folder.
@main @MainActor
enum CodexHalfMessageAppProbe {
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

  final class Caller: Sendable {
    let fd: Int32
    let refuses = Box<Set<String>>([]), joined = Box<Set<String>>([])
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
      caller.put(Array(("HTTP/1.1 101 Switching Protocols\r\nconnection: Upgrade\r\nupgrade: websocket\r\nsec-websocket-accept: \(proof)\r\n\r\n").utf8))
      while true {
        while room.count < 14 { if room.count >= 2, room.count >= 6 + Int(room[1] & 127) { break }; guard more() else { return } }
        let small = Int(room[1] & 127), extra = small == 126 ? 2 : small == 127 ? 8 : 0
        let size = extra == 0 ? small : room[2..<(2 + extra)].reduce(0) { $0 << 8 | Int($1) }
        while room.count < 6 + extra + size { guard more() else { return } }
        let mask = Array(room[(2 + extra)..<(6 + extra)])
        let body = room[(6 + extra)..<(6 + extra + size)].enumerated().map { $1 ^ mask[$0 & 3] }
        let kind = room[0] & 15
        room.removeFirst(6 + extra + size)
        if kind == 1 { hear(caller, String(decoding: body, as: UTF8.self)) }
      }
    }

    private func hear(_ caller: Caller, _ text: String) {
      let all = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
      guard let method = all["method"] as? String else { return answers.edit { $0.append(text) } }
      guard let id = all["id"] as? Int else { return }
      let params = all["params"] as? [String: Any], thread = params?["threadId"] as? String ?? ""
      func reply(_ result: String) { caller.say(#"{"id":\#(id),"result":\#(result)}"#) }
      switch method {
      case "initialize":
        let list = (params?["capabilities"] as? [String: Any])?["optOutNotificationMethods"] as? [String] ?? []
        caller.refuses.value = Set(list)
        reply(#"{"userAgent":"orbit/0.179.0 (Mac OS 27.3.0; arm64) unknown (orbit; 1)","codexHome":\#(CodexMessage.json(home)),"platformFamily":"unix","platformOs":"macos"}"#)
      case "thread/loaded/list": reply(#"{"data":\#(CodexMessage.json(threads.value.keys.sorted())),"nextCursor":null}"#)
      case "thread/read", "thread/resume":
        guard let body = threads.value[thread] else { return caller.say(#"{"error":{"code":-32600,"message":"no such thread"},"id":\#(id)}"#) }
        if method == "thread/resume" {
          caller.joined.edit { $0.insert(thread) }
        }
        reply(#"{"thread":\#(body),"model":"m","sandbox":{"type":"readOnly"},"instructionSources":["SECRET"]}"#)
        if method == "thread/resume" { for one in open.value where one.thread == thread { caller.say(one.text) } }
      case "thread/unsubscribe":
        caller.joined.edit { $0.remove(thread) }
        reply(#"{"status":"unsubscribed"}"#)
      case "account/rateLimits/read": caller.say(#"{"error":{"code":-32600,"message":"no account"},"id":\#(id)}"#)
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

  nonisolated static let command = "item/commandExecution/requestApproval", edit = "item/fileChange/requestApproval"
  nonisolated static let choices = #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["npm","run","build"]}},"cancel"]"#
  nonisolated static func params(_ text: String?, _ rest: String = "", offers: String? = choices, thread: String = "one", item: String = "c", cwd: String = folder) -> String {
    #"{"kind":"command","threadId":"\#(thread)","turnId":"t","itemId":"\#(item)","startedAtMs":\#(Int(Date().timeIntervalSince1970 * 1000) - 2000),"environmentId":"local","reason":"Builds it","command":\#(text.map { CodexMessage.json("/bin/zsh -lc '\($0)'") } ?? "null"),"cwd":"\#(cwd)","commandActions":[],"proposedExecpolicyAmendment":["npm"]\#(offers.map { #","availableDecisions":\#($0)"# } ?? "")\#(rest)}"#
  }
  // MARK: Orbit's side

  static func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
  static func get<T: Sendable>(_ value: @escaping @Sendable () async -> T) -> T {
    let found = Box<T?>(nil)
    Task.detached { found.value = await value() }
    while found.value == nil { settle(0.002) }
    return found.value!
  }

  @MainActor final class Desk {
    let server: Server, adapter: CodexAdapter, wakes = Box(0)
    var last = AgentNews()
    init(_ name: String) {
      server = Server(name)
      server.threads.value = ["one": thread("one", busy)]
      adapter = CodexAdapter([server.home], projects: { true }, wake: { [wakes] in wakes.edit { $0 += 1 } })
      look(); look()
      server.status("one", waits)
      server.ask("0", command, params("npm run build"), thread: "one")
      settle(0.03)
      look()
    }
    func look() {
      settle(0.02)
      _ = get { [adapter] in await adapter.changes() }
      if let news = get({ [adapter] in await adapter.news() }) { last = news }
    }
    var card: AgentAsk? { last.asks.first }
    var said: [String] { settle(0.04); return server.answers.value }
    /// The connection for requests refuses the facts, so it refuses more.
    func link(facts: Bool) -> Caller {
      let all = server.callers.value.sorted { $0.refuses.value.count < $1.refuses.value.count }
      return facts ? all.first! : all.last!
    }
    func close() { _ = get { [adapter] in await adapter.close() }; server.stop() }
  }

  /// The first half of the message now, the rest when it's called.
  static func half(_ text: String, to caller: Caller) -> () -> Void {
    let bytes = Server.frame(Array(text.utf8)), middle = bytes.count / 2
    caller.put(Array(bytes[..<middle]))
    settle(0.03)
    return { caller.put(Array(bytes[middle...])); settle(0.03) }
  }
  static let resolved = #"{"method":"serverRequest/resolved","params":{"threadId":"one","requestId":0}}"#
  static let other = #"{"method":"thread/name/updated","params":{"threadId":"one","threadName":"Checkout"}}"#

  static func answeredAlready() {
    let desk = Desk("a"), card = desk.card
    check(card?.answers.contains(.allow) == true && desk.server.callers.value.count == 2, "a card to answer, on two connections")
    guard let card else { return desk.close() }
    let rest = half(resolved, to: desk.link(facts: false)), wakes = desk.wakes.value, start = Date()
    check(!desk.adapter.answer(card.id, .allow), "half of what may be 'answered already' is here: Allow isn't sent")
    check(!desk.adapter.answer(card.id, .deny) && desk.said.isEmpty, "nor is Deny, and the server hears nothing")
    check(Date().timeIntervalSince(start) < 0.5, "the clicks don't wait for the rest")
    check(desk.wakes.value > wakes, "Orbit is called at once, to show the card again")
    desk.look()
    check(desk.card == card, "the card is the same")
    rest()
    check(!desk.adapter.answer(card.id, .allow) && desk.said.isEmpty, "the rest says it was answered: nothing is sent")
    desk.look()
    check(desk.last.asks.isEmpty, "and the card goes")
    desk.close()
  }

  static func answeredAfter(facts: Bool) {
    let desk = Desk(facts ? "f" : "r"), name = facts ? "the facts' connection" : "the requests' connection"
    guard let card = desk.card else { check(false, "\(name): a card"); return desk.close() }
    let rest = half(other, to: desk.link(facts: facts))
    check(!desk.adapter.answer(card.id, .allow) && desk.said.isEmpty, "\(name): half a message, and nothing is sent")
    rest()
    check(desk.adapter.answer(card.id, .allow) && desk.said.count == 1, "\(name): once the rest has come, a second click is sent, once")
    desk.close()
  }

  // APP
  /// What the person sees: never "sent", and the same card with its buttons again.
  static func seen() {
    let desk = Desk("p"), store = AgentLiveStore(nil), row = UUID(), page = AgentRequestDesk()
    store.row = { _ in row }
    store.take(desk.last, from: desk.adapter)
    guard let request = store.requests.first else { check(false, "a request on the page"); return desk.close() }
    let rest = half(other, to: desk.link(facts: false))
    page.answer(request, .allow, store)
    let now = page.item(store, privacy: false)
    check(now?.phase != .sent, "a click that sent nothing doesn't look sent")
    desk.look()
    store.take(desk.last, from: desk.adapter)
    let back = page.item(store, privacy: false)
    check(back?.request == request && back?.phase == .asks, "the card is there again and asks")
    rest()
    page.answer(request, .allow, store)
    check(page.item(store, privacy: false)?.phase == .sent && desk.said.count == 1, "the second click is sent and says so")
    desk.close()
  }

  /// The rest says that it was answered in the terminal: the card that came back goes, and doesn't come again.
  static func gone() {
    let desk = Desk("g"), store = AgentLiveStore(nil), row = UUID(), page = AgentRequestDesk()
    store.row = { _ in row }
    store.take(desk.last, from: desk.adapter)
    guard let request = store.requests.first else { check(false, "a request on the page"); return desk.close() }
    let rest = half(resolved, to: desk.link(facts: false))
    page.answer(request, .allow, store)
    rest()
    for _ in 0..<3 {
      desk.look()
      store.take(desk.last, from: desk.adapter)
      check(store.requests.isEmpty && page.item(store, privacy: false) == nil, "answered in the terminal: the card stays away")
    }
    check(desk.said.isEmpty, "and nothing was sent")
    desk.close()
  }
  // END

  static func main() throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    signal(SIGPIPE, SIG_IGN)
    answeredAlready()
    answeredAfter(facts: false)
    answeredAfter(facts: true)
    seen()
    gone()
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS a click while half a message is here")
  }
}
