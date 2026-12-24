import AppKit
import ClipCore
import CryptoKit
import os

/// After a lock, sleep or a dark display: what an agent asks is there at once, and what is over never shows, for each
/// source by itself. The agents are made up, in this process and this run's own folder. Nothing is really locked.
@main @MainActor
enum AgentUnlockAppProbe {
  static var passed = 0, failures = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { failures += 1; print("MISS \(what) | \(seen())") }
  }

  final class Box<Value: Sendable>: Sendable {
    private let held: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { held = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { get { held.withLock { $0 } } set { held.withLock { $0 = newValue } } }
    func edit(_ change: @Sendable (inout Value) -> Void) { held.withLock { change(&$0) } }
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    signal(SIGPIPE, SIG_IGN)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    for (name, part) in [("claude", claude), ("codex", codex), ("herdr", herdr), ("t3 code", t3code), ("one that hangs", hangs), ("locked again", twice),
                         ("nothing new", nothing), ("reasons to pause", reasons)] as [(String, () async throws -> Void)] {
      let before = (passed, failures)
      try await part()
      print("PART \(name): \(passed - before.0) passed, \(failures - before.1) missed")
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS after a lock every agent is asked at once, and nothing that is over shows")
  }

  static func wait(_ seconds: TimeInterval = 3, _ done: () -> Bool) async -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(2)) }
    return done()
  }
  static func settle(_ seconds: TimeInterval = 0.1) async { _ = await wait(seconds) { false } }

  /// An Orbit with these sources and no page open. It notes everything that a card or a hint ever said since the unlock.
  @MainActor final class Desk {
    let hub: OrbitWorkspace, locked = Box(false)
    var seen: Set<String> = [], redraws = 0, unlocked = Date()
    init(_ make: @escaping (_ wake: @escaping @Sendable (AgentSource) -> Void) -> [any AgentAdapter]) {
      let own = Box<Desk?>(nil)
      hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { _ in
        make { source in Task { @MainActor in own.value?.hub.ask(only: source) } }
      }, usage: nil)
      own.value = self
      hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-unlock-" + UUID().uuidString)!)
      hub.startDiscovery(pageOpen: { false }, paused: { [locked] in locked.value })
      let look: () -> Void = { [weak self] in self?.redraws += 1; self?.look() }
      (hub.onLive, hub.onTelemetry) = (look, look)
      hub.onChange = { _ in look() }
    }
    /// What the notch says now.
    var item: AgentRequestDesk.Item? { hub.desk.item(hub) }
    func look() { if let item { seen.insert(item.hint == nil ? item.request.body : "hint") } }
    func poll(_ times: Int = 2) async { for _ in 0..<times { hub.pollDiscovery(idle: false); await settle(0.15) } }
    func lock() { locked.value = true }
    /// What the app does when the screen is back, and no check of the clipboard after it.
    func unlock() {
      locked.value = false
      (seen, redraws, unlocked) = ([], 0, Date())
      hub.resumeDiscovery()
      look()
    }
    func shows(_ body: String, within seconds: TimeInterval = 1) async -> Bool {
      await wait(seconds) { look(); return (item?.hint == nil ? item?.request.body : "hint") == body }
    }
    var states: [AgentSession.State] { hub.detected.values.map(\.state.value) }
    func stop() { hub.stopDiscovery() }
  }

  // MARK: Claude Code

  static let project = "/Users/x/storefront"
  static func claude() async throws {
    let folder = "claude"
    mkdir(folder, 0o700)
    let desk = Desk { wake in [ClaudeAdapter(projects: { true }, wake: { wake(.claude) }, folder: folder, isHelper: { _ in true }, version: { _ in "2.1.357" })] }
    defer { desk.stop() }
    await desk.poll()
    func message(_ event: ClaudeEvent, _ body: String? = nil) -> ClaudeMessage {
      var new = ClaudeMessage(event: event, session: "one", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: getppid(), birth: ClaudeHelper.birth(getppid())!)
      if let body { (new.tool, new.body, new.folder, new.root) = ("Bash", body, project, project) }
      return new
    }
    func note(_ event: ClaudeEvent) {
      let fd = ChatChannel.open(ClaudeChannel.notes(in: folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) })!, bytes = message(event).bytes
      send(fd, bytes, bytes.count, 0)
      close(fd)
    }
    func ask(_ body: String) -> Int32 {
      let fd = ChatChannel.open(ClaudeChannel.requests(in: folder), with: { connect($0, $1, $2) })!, bytes = message(.asks, body).bytes
      let frame = withUnsafeBytes(of: UInt32(bytes.count).littleEndian, Array.init) + bytes
      send(fd, frame, frame.count, 0)
      return fd
    }
    note(.prompt)
    await desk.poll()

    desk.lock()
    let first = ask("ls one")
    await settle(0.3)
    check(desk.hub.live?.requests.isEmpty == true, "Claude: nothing is fetched behind the lock")
    desk.unlock()
    check(await desk.shows("ls one"), "Claude: asked behind the lock, there at once", desk.item as Any)
    let card = desk.hub.live?.requests.first
    var got = [UInt8](repeating: 0, count: 4)
    check(card.map { desk.hub.live!.answer($0.id, .allow) } == true, "Claude: it can be answered")
    check(await wait { _ = read(first, &got, 4); return got[0] == ClaudeAnswer.allow.rawValue }, "Claude: the answer reaches the request that waits", got)
    close(first)

    // Its helper goes while the screen is locked.
    let second = ask("ls two")
    check(await desk.shows("ls two"), "Claude: a card without a lock")
    let old = desk.hub.live?.requests.first
    desk.lock()
    close(second)
    await settle(0.2)
    desk.unlock()
    check(old.map { desk.hub.live!.answer($0.id, .allow) } == false, "Claude: no answer to one that is over")
    await settle(0.4)
    check(desk.seen.isEmpty, "Claude: gone behind the lock, never shown again", desk.seen)

    // Answered in the terminal: only a note says so, and no note wakes Orbit. Another one asks since.
    let third = ask("ls three")
    check(await desk.shows("ls three"), "Claude: a third card")
    desk.lock()
    note(.toolDone)
    await settle(0.05)
    let fourth = ask("ls four")
    await settle(0.2)
    desk.unlock()
    check(await desk.shows("ls four"), "Claude: the new one is there")
    check(!desk.seen.contains("ls three"), "Claude: never the one answered in the terminal", desk.seen)
    note(.toolDone)
    await desk.poll()
    close(third); close(fourth)

    // One that waits through it all keeps its ID, so an answer still finds it.
    let fifth = ask("ls five")
    check(await desk.shows("ls five"), "Claude: a fifth card")
    let same = desk.hub.live?.requests.first
    desk.lock()
    await settle(0.1)
    desk.unlock()
    check(await desk.shows("ls five") && desk.hub.live?.requests.first == same, "Claude: one that still waits is back as it was")
    close(fifth)
  }

  // MARK: Codex

  static func codex() async throws {
    let server = Server("u")
    server.threads.value = ["one": thread("one", busy)]
    let kept = Box<CodexAdapter?>(nil)
    let desk = Desk { wake in
      kept.value = CodexAdapter([server.home], projects: { true }, wake: { wake(.codex) })
      return [kept.value!]
    }
    defer { desk.stop(); server.stop() }
    await desk.poll(3)
    func ask(_ number: String, _ body: String) {
      server.status("one", waits)
      server.ask(number, "item/commandExecution/requestApproval", #"{"kind":"command","threadId":"one","turnId":"t","itemId":"c\#(number)","startedAtMs":\#(Int(Date().timeIntervalSince1970 * 1000)),"environmentId":"local","reason":null,"command":"/bin/zsh -lc '\#(body)'","cwd":"\#(folder)","commandActions":[],"availableDecisions":["accept","cancel"]}"#, thread: "one")
    }
    /// As CodexConnect does at the same moment.
    func lock() async { desk.lock(); await kept.value!.rest() }

    await lock()
    ask("1", "ls one")
    await settle(0.2)
    desk.unlock()
    check(await desk.shows("ls one"), "Codex: asked behind the lock, there at once", desk.item as Any)
    check(desk.hub.live?.requests.first.map { desk.hub.live!.answer($0.id, .allow) } == true, "Codex: it can be answered")
    check(await wait { server.answers.value.contains { $0.contains(#""id":1"#) && $0.contains("accept") } }, "Codex: the answer reaches the request that waits", server.answers.value)
    server.resolve("1", thread: "one"); server.status("one", busy)
    await desk.poll()

    ask("2", "ls two")
    check(await desk.shows("ls two"), "Codex: a card without a lock")
    let old = desk.hub.live?.requests.first
    await lock()
    server.resolve("2", thread: "one"); server.status("one", busy)
    await settle(0.2)
    server.answers.value = []
    desk.unlock()
    check(old.map { desk.hub.live!.answer($0.id, .allow) } == false, "Codex: no answer to one that is over")
    await settle(0.6)
    check(desk.seen.isEmpty && server.answers.value.isEmpty, "Codex: gone behind the lock, never shown again", desk.seen)
  }

  // MARK: Herdr

  static func herdr() async throws {
    let birth = UInt64(Date().timeIntervalSince1970 - 900) * 1_000_000
    let agent = AgentProcess(id: .init(pid: 20, birth: birth), parent: 1, terminal: 1, name: "claude")
    func now() -> Int { Int(Date().timeIntervalSince1970 * 1000) }
    let core = HerdrCore("core.sock", #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n"
      + #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":10,"terminals":[{"address":"t2","state":"live","pid":20,"cwd":"/","labels":{},"foreground":{"pid":20,"name":"claude","argv":[],"cwd":"/tmp/alpha"},"status":{"app":"claude-code","state":"working"},"status_ms":\#(now()),"finished_ms":null}]}}"# + "\n")
    let desk = Desk { _ in
      [HerdrAdapter(projects: { true }, socket: "core.sock", window: "window.sock",
                    processes: HerdrProcesses(find: { $0 == 20 ? agent : nil }, group: { _ in [] }), raise: {})]
    }
    defer { desk.stop() }
    func say(_ seq: Int, _ word: String) {
      core.send(#"{"jsonrpc":"2.0","method":"event","params":{"seq":\#(seq),"type":"status","terminal":"t2","data":{"status":{"app":"claude-code","state":"\#(word)"},"records":{},"reported":true,"status_ms":\#(now())}}}"# + "\n")
    }
    await desk.poll()
    check(desk.states == [.working], "Herdr: a session at work", desk.states)

    desk.lock()
    say(11, "blocked")
    await settle(0.1)
    desk.unlock()
    check(await desk.shows("hint") && desk.states == [.waiting], "Herdr: asked behind the lock, there at once", desk.states)
    let hint = desk.item?.request.id

    desk.lock()
    await settle(0.05)
    desk.unlock()
    check(await desk.shows("hint") && desk.item?.request.id == hint, "Herdr: one that still waits is the same hint, so it isn't news again")

    desk.lock()
    say(12, "working")
    await settle(0.1)
    desk.unlock()
    await settle(0.4)
    check(desk.seen.isEmpty && desk.states == [.working], "Herdr: answered behind the lock, never shown again", (desk.seen, desk.states))
  }

  // MARK: T3 Code

  static func t3code() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(#"{"version":1,"pid":700,"port":3773,"origin":"http://127.0.0.1:3773","startedAt":"\#(Date().formatted(.iso8601))"}"#.utf8)
      .write(to: folder.appendingPathComponent("server-runtime.json"))
    let birth = UInt64((Date().timeIntervalSince1970 - 60) * 1_000_000), server = UnlockServer("env-1", [("a", "running")])
    let desk = Desk { wake in
      [T3CodeAdapter(.init(folder: folder, process: { $0 == 700 ? .init(pid: 700, birth: birth) : nil }, web: server, tokens: UnlockTokens())) { wake(.t3code) }]
    }
    defer { desk.stop() }
    await desk.poll(3)
    check(desk.states == [.working] && server.streams == 2, "T3 Code: a thread at work", (desk.states, server.streams))
    desk.lock()
    server.threads = [("a", "waiting")]
    server.say("thread.needs_input", "a")
    await settle(0.1)
    desk.unlock()
    check(await wait(1) { desk.states == [.waiting] }, "T3 Code: asked behind the lock, there at once", desk.states)
    desk.lock()
    server.threads = [("a", "running")]
    server.say("thread.input_resolved", "a")
    await settle(0.1)
    desk.unlock()
    check(await wait(1) { desk.states == [.working] }, "T3 Code: answered behind the lock, at work again", desk.states)
  }

  // MARK: Every source alike

  /// A source whose one request and pace the probe sets.
  actor Source: AgentNewsAdapter {
    nonisolated let source: AgentSource, provider: String
    nonisolated let asks = Box<String?>(nil), pace = Box(0.0), called = Box(0), told = Box(0), answered = Box<[UUID]>([])
    private var last: String?, id = UUID(), isNew = true
    private let key: NativeKey
    init(_ source: AgentSource, _ provider: String) { (self.source, self.provider, key) = (source, provider, NativeKey(provider: provider, digest: provider)) }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] {
      called.edit { $0 += 1 }
      defer { isNew = false }
      return isNew ? [AgentReport(provider: provider, key: key, state: Fact(value: .working, source: source, at: Date()), started: Fact(value: Date(), source: source, at: Date()))] : []
    }
    func news() async -> AgentNews? {
      told.edit { $0 += 1 }
      let now = asks.value, wait = pace.value
      if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
      guard now != last else { return nil }
      if now != nil { id = UUID() }
      last = now
      var news = AgentNews()
      news.details[key] = AgentDetails()
      if let now { news.asks = [AgentAsk(id: id, key: key, provider: provider, kind: .command, tool: "Bash", body: now, asked: Date(), answers: [.allow, .deny])] }
      return news
    }
    nonisolated func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { answered.edit { $0.append(id) }; return true }
    func close() async {}
  }
  static func four() -> [Source] { [Source(.claude, "Claude"), Source(.codex, "Codex"), Source(.herdr, "Gemini"), Source(.t3code, "Cursor")] }

  static func hangs() async throws {
    let all = four(), desk = Desk { _ in all }
    defer { desk.stop() }
    all[1].asks.value = "old"
    await desk.poll()
    check(desk.item?.request.body == "old", "a card before the lock", desk.item as Any)
    let old = desk.hub.live!.requests.first!
    desk.lock()
    let calls = all.map(\.called.value)
    for (i, one) in all.enumerated() { one.asks.value = "new \(i)" }
    all[1].pace.value = 3
    desk.hub.ask(only: .claude)
    await settle(0.2)
    check(all.map(\.called.value) == calls, "nobody is asked behind the lock")
    desk.unlock()
    check(await wait(0.5) { Set(desk.hub.live!.requests.map(\.body)) == ["new 0", "new 2", "new 3"] }, "the other three are there while one hangs", desk.hub.live!.requests.map(\.body))
    check(!desk.hub.live!.answer(old.id, .allow) && all[1].answered.value.isEmpty, "the one that hangs has no card to answer")
    await settle(0.3)
    check(!desk.seen.contains("old"), "and its old card isn't shown", desk.seen)
    check(await wait(4) { desk.hub.live!.requests.contains { $0.body == "new 1" } } && !desk.seen.contains("old"), "until it speaks")
  }

  /// An answer from before the second lock says nothing about what happened behind it.
  static func twice() async throws {
    let one = Source(.claude, "Claude"), desk = Desk { _ in [one] }
    defer { desk.stop() }
    await desk.poll()
    desk.lock()
    one.asks.value = "gone"
    one.pace.value = 0.4
    desk.unlock()
    await settle(0.1) // it's being told about "gone"
    desk.lock()
    one.asks.value = nil
    await settle(0.1)
    desk.unlock()
    await settle(1.2)
    check(!desk.seen.contains("gone") && desk.hub.live!.requests.isEmpty, "unlocked, locked and unlocked: a late word from the first time shows nothing", desk.seen)
    one.pace.value = 0
    one.asks.value = "next"
    for _ in 0..<5 { desk.lock(); desk.unlock() }
    check(await desk.shows("next", within: 0.5), "five quick ones: what waits is there")
    let told = one.told.value
    await settle(0.3)
    check(one.told.value == told, "and then it's quiet", one.told.value - told)
  }

  static func nothing() async throws {
    let all = four(), desk = Desk { _ in all }
    defer { desk.stop() }
    await desk.poll()
    desk.lock()
    let told = all.map(\.told.value)
    desk.unlock()
    await settle(0.4)
    check(zip(all.map(\.told.value), told).allSatisfy { $0 == $1 + 1 }, "each is asked once", (all.map(\.told.value), told))
    check(desk.redraws == 0, "with nothing to show, nothing is drawn", desk.redraws)
    all[0].asks.value = "still"
    await desk.poll(1)
    desk.hub.sourcesChanged()
    check(desk.hub.live!.requests.isEmpty, "a source that is closed leaves nothing")
  }

  /// The clipboard check's own pauses, from the notices macOS sends. Those here stay in this process.
  static func reasons() async throws {
    let store = try ClipStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let capture = CaptureService(store: store, defaults: UserDefaults(suiteName: "orbit-agent-unlock-" + UUID().uuidString)!, pasteboard: board)
    let one = Source(.claude, "Claude"), desk = Desk { _ in [one] }
    var resumed = 0
    capture.onResume = { resumed += 1; desk.hub.resumeDiscovery(); desk.look() }
    desk.hub.startDiscovery(pageOpen: { false }, paused: { capture.isPaused })
    capture.start()
    defer { capture.stop(); desk.stop() }
    await desk.poll()
    func post(_ name: Notification.Name) { NSWorkspace.shared.notificationCenter.post(name: name, object: nil) }
    for (number, (pauses, back)) in [
      ([NSWorkspace.screensDidSleepNotification], [NSWorkspace.screensDidWakeNotification]),
      ([NSWorkspace.willSleepNotification], [NSWorkspace.didWakeNotification]),
      ([NSWorkspace.sessionDidResignActiveNotification], [NSWorkspace.sessionDidBecomeActiveNotification]),
      ([NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification],
       [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]),
    ].enumerated() {
      pauses.forEach(post)
      one.asks.value = "ask \(number)"
      let (told, before) = (one.told.value, resumed)
      for name in back.dropLast() { post(name); await settle(0.1) }
      check(capture.isPaused && one.told.value == told, "pause \(number): nobody is asked while a reason is left")
      post(back.last!)
      check(await desk.shows("ask \(number)", within: 0.4), "pause \(number): there at once", desk.item as Any)
      check(resumed == before + 1, "pause \(number): one return", resumed - before)
    }
  }

  // MARK: The made-up servers

  /// Herdr's core: the same greeting for each connection, then whatever is sent.
  final class HerdrCore: Sendable {
    private let peer = Box<Int32>(-1)
    init(_ path: String, _ greeting: String) {
      let listener = socket(AF_UNIX, SOCK_STREAM, 0)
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
          var lines = 0, byte: UInt8 = 0
          while lines < 2, Darwin.read(fd, &byte, 1) == 1 { if byte == 10 { lines += 1 } }
          peer.value = fd
          send(greeting)
        }
      }
    }
    func send(_ text: String) {
      let bytes = Array(text.utf8)
      _ = Darwin.write(peer.value, bytes, bytes.count)
    }
  }

  nonisolated static let busy = #"{"type":"active","activeFlags":[]}"#, waits = #"{"type":"active","activeFlags":["waitingOnApproval"]}"#
  nonisolated static let folder = "/Users/x/storefront"
  nonisolated static func thread(_ id: String, _ status: String = busy, name: String? = "Checkout page", parent: String? = nil, created: Int = 1_790_000_000, rest: String = "") -> String {
    #"{"id":"\#(id)","sessionId":"\#(parent ?? id)","parentThreadId":\#(parent.map(CodexMessage.json) ?? "null"),"preview":"SECRET prompt","ephemeral":false,"modelProvider":"openai","model":"gpt-6.1","createdAt":\#(created),"status":\#(status),"cwd":"\#(folder)","cliVersion":"0.179.0","name":\#(name.map(CodexMessage.json) ?? "null"),"turns":[]\#(rest)}"#
  }

  /// Codex's server, as CodexLiveAppProbe makes it.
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
}

private struct UnlockTokens: T3CodeTokens {
  func read(_ environment: String) throws -> T3CodeToken? { .init(value: "made-up", expires: Date().addingTimeInterval(86_400)) }
  func save(_ token: T3CodeToken, for environment: String) throws {}
  func remove(_ environment: String?) throws {}
}

/// T3's server with made-up threads: its ID, the two streams, and the list.
private final class UnlockServer: T3CodeTransport, @unchecked Sendable {
  private let lock = NSLock(), environment: String
  private var listed: [(id: String, status: String)], count = 0
  private var feeds: [String: AsyncThrowingStream<Data, any Error>.Continuation] = [:]

  init(_ environment: String, _ threads: [(id: String, status: String)]) { (self.environment, listed) = (environment, threads) }
  var threads: [(id: String, status: String)] { get { lock.withLock { listed } } set { lock.withLock { listed = newValue } } }
  var requests: Int { lock.withLock { count } }
  var streams: Int { lock.withLock { feeds.count } }

  /// T3's word that a thread asks, or that it got its answer.
  func say(_ name: String, _ thread: String) {
    let text = #"{"jsonrpc":"2.0","method":"notifications/events/event","params":{"name":"\#(name)","data":{"type":"\#(name)","occurredAt":"\#(Date().formatted(.iso8601))","threadId":"\#(thread)","requestId":"q"}}}"#
    _ = lock.withLock { feeds[name] }?.yield(Data("event: message\ndata: \(text)\n\n".utf8))
  }

  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply {
    lock.withLock { count += 1 }
    guard request.url?.path == "/mcp" else { return reply(["environmentId": environment]) }
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any], params = body["params"] as? [String: Any]
    switch body["method"] as! String {
    case "events/list":
      return reply(["result": ["events": ["thread.needs_input", "thread.input_resolved"].map { ["name": $0, "delivery": ["push"]] }]])
    case "events/stream":
      let (stream, feed) = AsyncThrowingStream<Data, any Error>.makeStream()
      lock.withLock { feeds[params?["name"] as? String ?? ""] = feed }
      return T3CodeReply(status: 200, body: stream)
    default:
      let wanted = (params?["arguments"] as? [String: Any])?["statuses"] as? [String]
      let rows: [[String: Any]] = threads.filter { wanted?.contains($0.status) ?? true }.map {
        ["threadId": $0.id, "status": $0.status, "providerInstanceId": "claudeAgent", "model": "model of " + $0.id,
         "waitingForInput": $0.status == "waiting", "createdAt": "2023-11-14T21:00:00.000Z"]
      }
      return reply(["result": ["structuredContent": ["threads": rows, "nextCursor": NSNull(), "total": rows.count] as [String: Any]]])
    }
  }

  private func reply(_ json: [String: Any]) -> T3CodeReply {
    let data = try! JSONSerialization.data(withJSONObject: json)
    return T3CodeReply(status: 200, body: AsyncThrowingStream { $0.yield(data); $0.finish() })
  }
}
