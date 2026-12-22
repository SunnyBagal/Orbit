import AppKit
import os

/// Settings may look at T3 Code while agents are off, but then nothing may stay open. The switch, the adapter
/// and the workspace together, against a made-up server in this process: no T3, no Keychain, no browser.
@main @MainActor
enum T3CodeLookAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  @MainActor private final class World {
    let server = LookServer(), tokens = LookTokens(), door = LookDoor()
    let setup: T3CodeSetup, hub: OrbitWorkspace
    var pages: [URL] = []

    init(agents: Bool, signedIn: Bool = true) throws {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data(#"{"version":1,"pid":700,"port":3773,"origin":"http://127.0.0.1:3773","startedAt":"\#(Date().formatted(.iso8601))"}"#.utf8)
        .write(to: folder.appendingPathComponent("server-runtime.json"))
      if signedIn { try tokens.save(.init(value: "granted-1", expires: Date().addingTimeInterval(86_400)), for: "env-1") }
      let defaults = UserDefaults(suiteName: "orbit-t3-look-" + UUID().uuidString)!
      let (server, door) = (server, door)
      var show: (URL) -> Void = { _ in }
      setup = T3CodeSetup(defaults: defaults, parts: .init(folder: folder, process: { server.process($0) }, web: server,
                                                           tokens: tokens, door: { door })) { show($0) }
      hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } })) { [setup] _ in
        ([setup.adapter] as [T3CodeAdapter?]).compactMap { $0 }
      }
      show = { [weak self] in self?.pages.append($0) }
      setup.onChange = { [hub] in hub.sourcesChanged() }
      setup.onWake = { [hub] in hub.ask(only: .t3code) }
      setup.isSwept = { [hub] in hub.sweepsAgents }
      hub.connect(defaults: defaults)
      hub.showsRunningAgents = agents
      hub.startDiscovery(pageOpen: { false }, paused: { false })
    }

    /// As in the app, where the workspace tells the shared switch.
    func agentsOff() { hub.showsRunningAgents = false; setup.renew() }
    func says(_ text: String) async -> Bool { await until { self.setup.note?.text.contains(text) == true } }
    var rows: [String] { hub.data.sessions.compactMap { hub.word($0) }.sorted() }
    func poll(_ done: () -> Bool) async -> Bool {
      await until { self.hub.pollDiscovery(idle: false); return done() }
    }
    /// No stream is open, and none comes a little later.
    func quiet() async -> Bool {
      let ended = await until { self.server.streams == 0 }
      try? await Task.sleep(for: .milliseconds(150))
      return ended && server.streams == 0
    }
  }

  fileprivate static func until(_ done: () async -> Bool) async -> Bool {
    for _ in 0..<1_000 {
      if await done() { return true }
      try? await Task.sleep(for: .milliseconds(3))
    }
    return false
  }

  private static func part(_ name: String, _ body: () async throws -> Void) async {
    let before = passed
    do { try await body() } catch { check("\(name) threw \(error)", false) }
    print("PART \(name): \(passed - before) passed")
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    await part("agents off") { try await verifyOff() }
    await part("sign-in") { try await verifySignIn() }
    await part("switched meanwhile") { try await verifyMeanwhile() }
    await part("agents on") { try await verifyOn() }
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS a look at T3 Code leaves nothing open while agents are off")
  }

  private static func verifyOff() async throws {
    let w = try World(agents: false)
    w.server.threads = ["a": "running"]
    w.setup.isOn = true
    check("agents off: Settings still learns the truth", await w.says("Signed in, Read only."))
    check("and hangs up", await w.quiet())
    w.setup.refresh()
    w.setup.refresh()
    try await Task.sleep(for: .milliseconds(150))
    check("two looks at once end the same", await w.says("Signed in, Read only.") && w.setup.note?.action == nil)
    check("and hang up too", await w.quiet())

    // What a look found is old by the time agents are on.
    w.server.down = true
    w.hub.showsRunningAgents = true
    let shown = await w.poll { !w.rows.isEmpty }
    check("what it found is never shown later", !shown)
    w.agentsOff()

    let over = try World(agents: false)
    over.server.valid = false
    over.setup.isOn = true
    check("a sign-in that has ended is said", await over.says("Your sign-in has ended."))
    over.setup.refresh()
    try await Task.sleep(for: .milliseconds(100))
    check("and still said at the next look", over.setup.note?.action == .signInAgain && over.server.streams == 0)
  }

  private static func verifySignIn() async throws {
    let w = try World(agents: false, signedIn: false)
    w.setup.isOn = true
    _ = await w.says("Not signed in")
    w.setup.act(.signIn)
    _ = await until { w.pages.count == 1 }
    if let page = w.pages.first { w.door.approve(page) }
    check("signing in works with agents off", await w.says("Signed in, Read only."))
    check("and the look after it hangs up", await w.quiet())
  }

  private static func verifyMeanwhile() async throws {
    var w = try World(agents: true)
    w.server.holds = true
    w.setup.isOn = true
    check("a look is under way", await until { w.server.held > 0 })
    w.agentsOff()
    w.server.holds = false
    check("agents switched off meanwhile: it still ends with the truth", await w.says("Signed in, Read only."))
    check("and with nothing open", await w.quiet())

    w = try World(agents: false)
    w.server.threads = ["a": "running"]
    w.server.holds = true
    w.setup.isOn = true
    _ = await until { w.server.held > 0 }
    w.hub.showsRunningAgents = true
    w.server.holds = false
    check("agents switched on meanwhile: the row comes", await w.poll { w.rows == ["Working"] })
    let both = await until { w.server.streams == 2 }
    check("on the same connection", both && w.server.opened == 2 && w.server.greeted == 1)
    w.agentsOff()
    check("which ends with them", await w.quiet())
  }

  private static func verifyOn() async throws {
    let w = try World(agents: true)
    w.server.threads = ["a": "running"]
    w.setup.isOn = true
    let known = await w.says("Signed in, Read only."), kept = await until { w.server.streams == 2 }
    check("agents on, before the first sweep: the look keeps its connection", known && kept)
    check("the sweep has its row", await w.poll { w.rows == ["Working"] })
    for _ in 0..<3 {
      w.setup.refresh()
      try await Task.sleep(for: .milliseconds(60))
    }
    check("looks open nothing new", w.server.streams == 2 && w.server.opened == 2 && w.server.greeted == 1)
    w.server.ask("a")
    check("and lose no event", await until { w.rows == ["Needs you"] })
    w.agentsOff()
    check("agents off ends both streams", await w.quiet())
  }
}

private final class LookTokens: T3CodeTokens, Sendable {
  private let kept = OSAllocatedUnfairLock(initialState: [String: T3CodeToken]())
  func read(_ environment: String) throws -> T3CodeToken? { kept.withLock { $0[environment] } }
  func save(_ token: T3CodeToken, for environment: String) throws { kept.withLock { $0[environment] = token } }
  func remove(_ environment: String?) throws { kept.withLock { if let environment { $0[environment] = nil } else { $0 = [:] } } }
}

private final class LookDoor: T3CodeDoor, Sendable {
  private let answer = OSAllocatedUnfairLock<(@Sendable (String) -> String?)?>(initialState: nil)
  func open(_ answer: @escaping @Sendable (String) -> String?) async throws -> UInt16 {
    self.answer.withLock { $0 = answer }
    return 50_123
  }
  func close() {}
  func approve(_ page: URL) {
    let state = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
    _ = answer.withLock { $0 }?("GET /callback?code=code-1&state=\(state)&iss=http%3A%2F%2F127.0.0.1%3A3773 HTTP/1.1")
  }
}

private final class LookServer: T3CodeTransport, @unchecked Sendable {
  private struct State {
    var threads: [String: String] = [:], valid = true, down = false, holds = false
    var held = 0, opened = 0, greeted = 0
    var feeds: [Int: (name: String, feed: AsyncThrowingStream<Data, any Error>.Continuation)] = [:]
  }
  private let lock = NSRecursiveLock()
  private var state = State()
  private func safe<T>(_ body: (inout State) -> T) -> T { lock.lock(); defer { lock.unlock() }; return body(&state) }
  private let birth = UInt64((Date().timeIntervalSince1970 - 60) * 1_000_000)

  var threads: [String: String] { get { safe { $0.threads } } set { safe { $0.threads = newValue } } }
  var valid: Bool { get { safe { $0.valid } } set { safe { $0.valid = newValue } } }
  var down: Bool { get { safe { $0.down } } set { safe { $0.down = newValue } } }
  /// While true, lists wait.
  var holds: Bool { get { safe { $0.holds } } set { safe { $0.holds = newValue } } }
  var held: Int { safe { $0.held } }
  var streams: Int { safe { $0.feeds.count } }
  var opened: Int { safe { $0.opened } }
  var greeted: Int { safe { $0.greeted } }
  func process(_ pid: pid_t) -> AgentProcess.ID? { pid == 700 ? .init(pid: pid, birth: birth) : nil }

  func ask(_ thread: String) {
    let event = #"{"method":"notifications/events/event","params":{"data":{"type":"thread.needs_input","threadId":"\#(thread)","requestId":"q"}}}"#
    let feeds = safe { $0.feeds.values.filter { $0.name == "thread.needs_input" }.map(\.feed) }
    feeds.forEach { $0.yield(Data("data: \(event)\n\n".utf8)) }
  }

  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply {
    if down { throw URLError(.cannotConnectToHost) }
    switch request.url!.path {
    case "/.well-known/t3/environment": return reply(["environmentId": "env-1"])
    case "/oauth/mcp/register": return reply(["client_id": "client.1"], 201)
    case "/oauth/mcp/token":
      return reply(["access_token": "granted-1", "token_type": "Bearer", "expires_in": 2_592_000, "scope": T3CodeSignIn.scope])
    case "/mcp": break
    default: return reply([:])
    }
    guard valid else { return reply([:], 401) }
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any], params = body["params"] as! [String: Any]
    switch body["method"] as! String {
    case "events/list":
      safe { $0.greeted += 1 }
      return reply(["result": ["events": ["thread.needs_input", "thread.input_resolved"].map { ["name": $0, "delivery": ["push"]] }]])
    case "events/stream":
      let (stream, feed) = AsyncThrowingStream<Data, any Error>.makeStream(), name = params["name"] as! String
      let id = safe { $0.opened += 1; $0.feeds[$0.opened] = (name, feed); return $0.opened }
      feed.onTermination = { [self] _ in safe { $0.feeds[id] = nil } }
      return T3CodeReply(status: 200, body: stream)
    default:
      if holds {
        safe { $0.held += 1 }
        while holds { try await Task.sleep(for: .milliseconds(2)) }
      }
      let wanted = (params["arguments"] as! [String: Any])["statuses"] as? [String]
      let rows: [[String: Any]] = threads.filter { wanted?.contains($0.value) ?? true }.map {
        ["threadId": $0.key, "status": $0.value, "providerInstanceId": "claudeAgent", "waitingForInput": $0.value == "waiting",
         "createdAt": "2023-11-14T21:00:00.000Z"]
      }
      return reply(["result": ["structuredContent": ["threads": rows, "nextCursor": NSNull(), "total": rows.count] as [String: Any]]])
    }
  }

  private func reply(_ json: [String: Any], _ status: Int = 200) -> T3CodeReply {
    let data = try! JSONSerialization.data(withJSONObject: json)
    return T3CodeReply(status: status, body: AsyncThrowingStream { $0.yield(data); $0.finish() })
  }
}
