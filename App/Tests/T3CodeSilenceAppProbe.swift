import AppKit
import os

/// Orbit never shows a T3 Code state that nobody vouches for. The adapter and the store together,
/// against a made-up server in this process: no T3 file, no Keychain, no browser, no network.
@main @MainActor
enum T3CodeSilenceAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  private nonisolated static let start = Date(timeIntervalSince1970: 1_700_000_000)

  /// The adapter with the store the workspace has.
  @MainActor private final class World {
    let server = SilentServer(), tokens = SilentTokens(), wakes = OSAllocatedUnfairLock(initialState: 0)
    let time = OSAllocatedUnfairLock(initialState: T3CodeSilenceAppProbe.start)
    let folder: URL, adapter: T3CodeAdapter
    var store = AgentStore()

    init() throws {
      folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try tokens.save(.init(value: "made-up", expires: T3CodeSilenceAppProbe.start.addingTimeInterval(86_400)), for: "env-1")
      let (server, wakes, time) = (server, wakes, time)
      adapter = T3CodeAdapter(.init(folder: folder, process: { $0 == 700 && server.lives ? .init(pid: 700, birth: 1_699_999_190_000_000) : nil },
                                    web: server, tokens: tokens, now: { time.withLock { $0 } })) { wakes.withLock { $0 += 1 } }
      try write()
    }

    var file: URL { folder.appendingPathComponent("server-runtime.json") }
    func write(_ text: String? = nil) throws {
      try Data((text ?? #"{"version":1,"pid":700,"port":3773,"origin":"http://127.0.0.1:3773","startedAt":"2023-11-14T22:00:00.000Z"}"#).utf8).write(to: file)
    }

    @discardableResult func sweep(_ seconds: Double = 5) async -> Int {
      time.withLock { $0 += seconds }
      return await take()
    }
    @discardableResult func take() async -> Int {
      let reports = await adapter.changes()
      _ = store.apply(reports, at: time.withLock { $0 })
      return reports.count
    }

    /// a works, b waits, c has finished its turn.
    func connected() async {
      server.threads = ["a": "running", "b": "waiting", "c": "running"]
      await take()
      _ = await until { [server] in server.streams == 2 }
      server.threads["c"] = "completed"
      await sweep()
    }

    func breakOff() async {
      server.breakStreams()
      _ = await until { [adapter] in await adapter.status == .unreachable }
    }

    var live: [String] { store.sessions.filter { $0.ended == nil }.map { "\($0.model?.value ?? "?") \($0.word)" }.sorted() }
    var ended: Int { store.sessions.count { $0.ended != nil } }
    var all: Bool { live == ["a Working", "b Needs you", "c Your turn"] && ended == 0 }
    var none: Bool { store.sessions.isEmpty }
  }

  fileprivate static func until(_ done: () async -> Bool) async -> Bool {
    for _ in 0..<1_000 {
      if await done() { return true }
      try? await Task.sleep(for: .milliseconds(2))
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
    await part("refused") { try await verifyRefused() }
    await part("silent") { try await verifySilent() }
    await part("no file") { try await verifyFile() }
    await part("meanwhile") { try await verifyMeanwhile() }
    await part("workspace") { try await verifyWorkspace() }
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS T3 Code shows only what T3 still says")
  }

  /// Refused, over or too old: gone at once, and not as Ended.
  private static func verifyRefused() async throws {
    var w = try World()
    await w.connected()
    check("three rows", w.all)
    w.server.valid = false
    await w.sweep()
    check("a refused list takes its rows along", w.none)
    try w.tokens.save(.init(value: "made-up", expires: start.addingTimeInterval(86_400)), for: "env-1")

    w = try World()
    await w.connected()
    let wakes = w.wakes.withLock { $0 }
    w.server.push("thread.needs_input", #"{"method":"notifications/events/terminated","params":{"error":{"code":-32024,"message":"x"}}}"#)
    let woke = await until { w.wakes.withLock { $0 } == wakes + 1 }
    await w.take()
    check("access ended on the stream: Orbit wakes and the rows go", woke && w.none)

    w = try World()
    await w.connected()
    await w.sweep(90_000)
    check("the 30 days are over: the rows go", w.none)

    w = try World()
    await w.connected()
    w.server.offered = []
    await w.breakOff()
    await w.sweep(6)
    check("an older T3 on the port: the rows go", await w.adapter.status == .needsUpdate && w.none)

    w = try World()
    await w.connected()
    try w.tokens.remove(nil)
    await w.breakOff()
    await w.sweep(6)
    check("the key was taken away: the rows go", await w.adapter.status == .signIn && w.none)
  }

  private static func verifySilent() async throws {
    var w = try World()
    await w.connected()
    w.server.down = true
    await w.breakOff()
    await w.sweep(2)
    check("a break leaves the rows for one retry", w.all)
    await w.sweep(4)
    check("the retry failed: they go, and not as Ended", w.none)
    for _ in 0..<10 { await w.sweep(30) }
    check("and stay away while T3 is silent", w.none)
    w.server.down = false
    let told = await w.sweep(400)
    check("T3 answers: each is back once, as it was", w.all && told == 3)
    let again = await w.sweep()
    check("and nothing is said twice", again == 0 && w.all)

    // Short enough that nobody needs to know.
    let ids = w.store.sessions.map(\.id)
    await w.breakOff()
    await w.sweep(6)
    check("back at the first retry: the same rows", w.all && w.store.sessions.map(\.id) == ids)

    // It takes the request and says nothing.
    w = try World()
    await w.connected()
    await w.breakOff()
    w.server.hangs = true
    let clock = ContinuousClock(), begun = clock.now
    await w.sweep(29.5)
    check("a request that hangs doesn't hold them past 30 seconds", w.none && clock.now - begun < .seconds(4))

    // Many breaks have made the pause between two tries longer than 30 seconds.
    w = try World()
    await w.connected()
    for _ in 0..<4 {
      await w.breakOff()
      await w.sweep(41)
      _ = await until { [server = w.server] in server.streams == 2 }
    }
    check("breaks that heal change nothing", w.all)
    await w.breakOff()
    let asked = w.server.requests
    await w.sweep(29)
    check("still there at 29 seconds", w.all)
    await w.sweep(2)
    check("gone at 31, though the next try isn't due", w.none && w.server.requests == asked)
    await w.sweep(60)
    check("and back with it", w.all)
  }

  /// T3's process lives, but nothing says any more where or whether it serves.
  private static func verifyFile() async throws {
    for (name, spoil) in [("removed", { (w: World) in try FileManager.default.moveItem(at: w.file, to: w.folder.appendingPathComponent("old.json")) }),
                          ("half written", { (w: World) in try w.write("{\"version\":1,\"pi") })] {
      let w = try World()
      await w.connected()
      try spoil(w)
      await w.sweep(5)
      await w.sweep(20)
      check("its file \(name): the rows wait a little", w.all)
      await w.sweep(15)
      check("its file \(name): then they go", w.none)
      try w.write()
      await w.sweep(5)
      check("its file \(name): back with it", w.all)
    }
  }

  /// What happened while nobody told Orbit.
  private static func verifyMeanwhile() async throws {
    var w = try World()
    await w.connected()
    func silence() async { w.server.down = true; await w.breakOff(); await w.sweep(6) }
    await silence()
    w.server.threads["a"] = "completed"
    w.server.settled = ["b", "c"]
    w.server.threads["b"] = "completed"
    w.server.down = false
    await w.sweep(400)
    check("finished meanwhile is Your turn; put away meanwhile stays away", w.live == ["a Your turn"] && w.ended == 0)

    w = try World()
    await w.connected()
    await silence()
    w.server.lives = false
    await w.sweep(30)
    check("T3 quits later: no late Ended rows", w.none)

    // A thread that ended and came back is a second run. It must come back from a silence too.
    w = try World()
    await w.connected()
    w.server.settled = ["c"]
    await w.sweep(400)
    check("put away is ended", w.ended == 1)
    w.server.settled = []
    w.server.threads["c"] = "running"
    await w.sweep()
    check("and runs again", w.live == ["a Working", "b Needs you", "c Working"])
    await silence()
    check("silent: only its first run is left", w.live.isEmpty && w.ended == 1)
    w.server.down = false
    await w.sweep(400)
    check("the second run is back", w.live == ["a Working", "b Needs you", "c Working"] && w.ended == 1)

    // A question that comes while its row is away.
    w = try World()
    await w.connected()
    await silence()
    w.server.down = false
    w.server.threads["a"] = "waiting"
    await w.sweep(400)
    check("asked meanwhile: back as Needs you", w.live == ["a Needs you", "b Needs you", "c Your turn"])
  }

  /// The pages and the closed notch, through the workspace itself.
  private static func verifyWorkspace() async throws {
    let w = try World()
    w.server.threads = ["a": "running", "b": "waiting"]
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } })) { [adapter = w.adapter] _ in [adapter] }
    var completed = 0, changes = 0
    hub.agentCompleted = { _ in completed += 1 }
    hub.onChange = { _ in changes += 1 }
    hub.connect(defaults: UserDefaults(suiteName: "orbit-t3-silence-" + UUID().uuidString)!)
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    func poll(_ seconds: Double, _ done: () -> Bool) async -> Bool {
      w.time.withLock { $0 += seconds }
      for _ in 0..<200 {
        hub.pollDiscovery(idle: false)
        try? await Task.sleep(for: .milliseconds(10))
        if done() { return true }
      }
      return false
    }
    func words() -> [String] { hub.data.sessions.compactMap { hub.word($0) }.sorted() }
    let both = { words() == ["Needs you", "Working"] && AgentDashboardRest.Chips.waiting(hub.data) == 1 }
    check("two rows, one asks", await poll(0, both))
    _ = await until { [server = w.server] in server.streams == 2 }
    w.server.down = true
    await w.breakOff()
    check("silence empties the pages and the notch's count", await poll(6) { hub.data.sessions.isEmpty }
      && AgentDashboardRest.Chips.waiting(hub.data) == 0 && AgentDashboardRest.Chips(hub, now: Date(), waiting: 0) == nil)
    w.server.down = false
    let before = changes
    check("and they come back", await poll(400, both))
    _ = await poll(5) { false }
    check("in one change, with no completion", changes == before + 1 && completed == 0 && both())
    hub.stopDiscovery()
  }
}

// MARK: Stand-ins

private final class SilentTokens: T3CodeTokens, Sendable {
  private let kept = OSAllocatedUnfairLock(initialState: [String: T3CodeToken]())
  func read(_ environment: String) throws -> T3CodeToken? { kept.withLock { $0[environment] } }
  func save(_ token: T3CodeToken, for environment: String) throws { kept.withLock { $0[environment] = token } }
  func remove(_ environment: String?) throws { kept.withLock { if let environment { $0[environment] = nil } else { $0 = [:] } } }
}

/// T3 0.1.17's answers, as in `T3CodeAdapterAppProbe`, only what this probe needs.
private final class SilentServer: T3CodeTransport, @unchecked Sendable {
  private let lock = NSRecursiveLock()
  private func safe<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
  private var _threads: [String: String] = [:], _settled: Set<String> = [], _offered = ["thread.needs_input", "thread.input_resolved"]
  private var _valid = true, _down = false, _hangs = false, _lives = true, _requests = 0
  private var feeds: [String: AsyncThrowingStream<Data, any Error>.Continuation] = [:]
  var threads: [String: String] { get { safe { _threads } } set { safe { _threads = newValue } } }
  var settled: Set<String> { get { safe { _settled } } set { safe { _settled = newValue } } }
  var offered: [String] { get { safe { _offered } } set { safe { _offered = newValue } } }
  var valid: Bool { get { safe { _valid } } set { safe { _valid = newValue } } }
  var down: Bool { get { safe { _down } } set { safe { _down = newValue } } }
  var hangs: Bool { get { safe { _hangs } } set { safe { _hangs = newValue } } }
  var lives: Bool { get { safe { _lives } } set { safe { _lives = newValue } } }
  var requests: Int { safe { _requests } }
  var streams: Int { safe { feeds.count } }

  func push(_ name: String, _ json: String) { _ = safe { feeds[name] }?.yield(Data("data: \(json)\n\n".utf8)) }
  func breakStreams() {
    let ending = safe { defer { feeds = [:] }; return Array(feeds.values) }
    ending.forEach { $0.finish(throwing: URLError(.networkConnectionLost)) }
  }

  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply {
    safe { _requests += 1 }
    if down { throw URLError(.cannotConnectToHost) }
    if hangs { try await Task.sleep(for: .seconds(8)); throw URLError(.timedOut) }
    guard request.url!.path == "/mcp" else { return reply(["environmentId": "env-1"]) }
    guard valid else { return reply([:], 401) }
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any], params = body["params"] as! [String: Any]
    switch body["method"] as! String {
    case "events/list": return reply(["result": ["events": offered.map { ["name": $0, "delivery": ["push"]] }]])
    case "events/stream":
      let name = params["name"] as! String, (stream, feed) = AsyncThrowingStream<Data, any Error>.makeStream()
      safe { feeds[name] = feed }
      push(name, #"{"method":"notifications/events/active","params":{}}"#)
      return T3CodeReply(status: 200, body: stream)
    default:
      let ask = params["arguments"] as! [String: Any]
      var found = threads.sorted { $0.key < $1.key }
      if let wanted = ask["statuses"] as? [String] { found = found.filter { wanted.contains($0.value) } }
      if ask["settled"] as? Bool == false { found = found.filter { !settled.contains($0.key) } }
      let rows: [[String: Any]] = found.map {
        ["threadId": $0.key, "status": $0.value, "providerInstanceId": "claudeAgent", "model": $0.key,
         "waitingForInput": $0.value == "waiting", "createdAt": "2023-11-14T21:00:00.000Z"]
      }
      return reply(["result": ["structuredContent": ["threads": rows, "nextCursor": NSNull(), "total": rows.count] as [String: Any]]])
    }
  }

  private func reply(_ json: [String: Any], _ status: Int = 200) -> T3CodeReply {
    let data = try! JSONSerialization.data(withJSONObject: json)
    return T3CodeReply(status: status, body: AsyncThrowingStream { $0.yield(data); $0.finish() })
  }
}
