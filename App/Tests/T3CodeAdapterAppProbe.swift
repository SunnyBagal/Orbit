import AppKit
import CryptoKit
import os

/// The T3 Code adapter against a made-up server in this process. The probe sandbox lets nothing out,
/// not even to loopback, so the transport is replaced; one part runs the real one on a `URLProtocol`.
/// No T3 file, no Keychain, no browser. Every name and thread here is invented.
@main
@MainActor
enum T3CodeAdapterAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  /// An error in one part is a miss, and the others still run.
  private static func part(_ name: String, _ body: () async throws -> Void) async {
    let before = passed
    do { try await body() } catch { check("\(name) threw \(error)", false) }
    print("PART \(name): \(passed - before) passed")
  }

  static func main() async throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    setvbuf(stdout, nil, _IONBF, 0) // what was found so far survives a crash
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    await part("server file") { try verifyServerFile() }
    await part("right server") { try await verifyRightServer() }
    await part("list") { try await verifyList() }
    await part("pages") { try await verifyPages() }
    await part("events") { try await verifyEvents() }
    await part("broken replies") { try await verifyBrokenReplies() }
    await part("refusal") { try await verifyRefusal() }
    await part("sign-in") { try await verifySignIn() }
    await part("rest") { try await verifyRest() }
    await part("close") { try await verifyClose() }
    await part("lines") { verifyLines() }
    await part("web") { try await verifyWeb() }
    await part("door") { try await verifyDoor() }
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS T3 Code server, sign-in, list, events, failures and rest")
  }

  // MARK: Fixtures

  private nonisolated static let start = Date(timeIntervalSince1970: 1_700_000_000)
  private nonisolated static let secret = "made-up-token"
  private static let hiddenWords = "Secret title"

  private struct Fixture {
    let server = T3CodeFakeServer(), tokens = T3CodeMemoryTokens(), clock = T3CodeClock(start), wakes = T3CodeCounter()
    let door = T3CodeFakeDoor()
    let folder: URL
    let adapter: T3CodeAdapter

    init(signedIn: Bool = true, patience: Duration = .seconds(20)) throws {
      folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      if signedIn { try tokens.save(.init(value: secret, expires: start.addingTimeInterval(86_400)), for: "env-1") }
      let clock = clock, wakes = wakes, server = server, door = door
      adapter = T3CodeAdapter(.init(folder: folder, process: { server.process($0) }, web: server, tokens: tokens,
                                    door: { door }, now: { clock.now }, patience: patience)) { wakes.add() }
      try write()
    }

    func write(pid: Int = 700, port: Int = 3773, origin: String? = nil, started: String = "2023-11-14T22:00:00.000Z") throws {
      let text = """
        {"version":1,"pid":\(pid),"port":\(port),"origin":"\(origin ?? "http://127.0.0.1:\(port)")",\
        "startedAt":"\(started)","serverVersion":"0.1.17","newField":{"a":[1]}}
        """
      try Data(text.utf8).write(to: folder.appendingPathComponent("server-runtime.json"))
    }

    /// The next sweep, `seconds` later.
    func sweep(_ seconds: Double = 5) async -> [AgentReport] {
      clock.move(seconds)
      return await adapter.changes()
    }

    /// Connected, both streams open, first list taken.
    func connected() async -> [AgentReport] {
      let first = await adapter.changes()
      _ = await until { server.streams == 2 && server.activeSent }
      return first
    }
  }

  private static func until(_ done: () async -> Bool) async -> Bool {
    for _ in 0..<1_000 {
      if await done() { return true }
      try? await Task.sleep(for: .milliseconds(2))
    }
    return false
  }

  /// Time for something that shouldn't happen.
  private static func pause() async { try? await Task.sleep(for: .milliseconds(60)) }

  private static func states(_ reports: [AgentReport]) -> [AgentSession.State?] { reports.map { $0.state?.value } }

  // MARK: Cases

  private static func verifyServerFile() throws {
    let test = try Fixture(), file = test.folder.appendingPathComponent("server-runtime.json")
    func find() -> T3CodeServer.Found { T3CodeServer.find(in: test.folder) { test.server.process($0) } }
    let right = T3CodeServer(process: test.server.process(700)!, origin: "http://127.0.0.1:3773",
                             started: Date(timeIntervalSince1970: 1_699_999_200))
    check("a live server is found, new field and all", find() == .running(right))
    test.server.kill(700)
    check("a file left by a dead server", find() == .gone)
    test.server.revive(700, birth: 1_699_999_900)
    check("its number taken by a younger process", find() == .gone)
    test.server.revive(700, birth: 1_699_999_190)
    for (name, origin) in [("another machine", "http://192.168.1.4:3773"), ("a name", "http://t3.example:3773"),
                           ("https", "https://127.0.0.1:3773"), ("a login in the address", "http://127.0.0.1:3773@evil.example"),
                           ("another port", "http://127.0.0.1:99"), ("a path", "http://127.0.0.1:3773/x")] {
      try test.write(origin: origin)
      check("refused: " + name, find() == .remote)
    }
    try test.write(origin: "http://[::1]:3773")
    check("IPv6 loopback", { if case .running(let it) = find() { it.origin == "http://[::1]:3773" } else { false } }())
    try Data("{\"version\":1,\"pid\":7".utf8).write(to: file)
    check("a half file says nothing", find() == .unreadable)
    try Data(repeating: 32, count: 70_000).write(to: file)
    check("a huge file says nothing", find() == .unreadable)
    let empty = test.folder.appendingPathComponent("none")
    check("no file", T3CodeServer.find(in: empty) { test.server.process($0) } == .gone)
    let linked = test.folder.appendingPathComponent("linked")
    try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent("server-runtime.json"), withDestinationURL: file)
    check("a link isn't followed", T3CodeServer.find(in: linked) { test.server.process($0) } == .unreadable)
    let me = T3CodeServer.live(getpid())
    check("the real process check knows this one", me?.isCurrent == true && T3CodeServer.live(0) == nil && T3CodeServer.live(-1) == nil)
  }

  private static func verifyRightServer() async throws {
    // Another T3, or something else, on the port the file names.
    var test = try Fixture()
    test.server.environment = "env-other"
    _ = await test.adapter.changes()
    _ = await test.sweep(60)
    check("a wrong server never gets the token", test.server.tokens.isEmpty && test.server.paths.count == 1)
    check("and Orbit asks for a sign-in", await test.adapter.status == .signIn)
    check("which isn't an empty answer", await test.adapter.snapshot() == nil)
    check("the right one's token stays", try test.tokens.read("env-1") != nil)

    test = try Fixture()
    test.server.descriptorStatus = 401
    _ = await test.adapter.changes()
    check("a stranger's refusal says nothing about the sign-in", await test.adapter.status == .unreachable &&
      test.server.tokens.isEmpty && test.tokens.count == 1)

    // The right server first, then a new process with another environment on the same port.
    test = try Fixture()
    test.server.threads = [.init("a", "running")]
    check("connected", states(await test.connected()) == [.working] && test.server.tokens == [secret])
    let sent = test.server.withToken
    test.server.kill(700)
    test.server.revive(701, birth: 1_700_000_001)
    test.server.environment = "env-other"
    try test.write(pid: 701, started: "2023-11-14T22:13:25Z")
    let gone = await test.sweep(30)
    check("a replaced server never gets the token", test.server.withToken == sent)
    check("its threads ended with it", states(gone) == [.ended] && gone.first?.ended?.estimated == true)
    check("both streams were ended", await until { test.server.streams == 0 })

    // The same file, but whoever answers now is someone else. The broken stream makes Orbit ask first.
    test = try Fixture()
    _ = await test.connected()
    let before = test.server.withToken
    test.server.environment = "env-other"
    test.server.breakStreams()
    _ = await until { await test.adapter.status == .unreachable }
    _ = await test.sweep(30)
    check("asked again who it is after a break", test.server.withToken == before && test.server.paths.last == "/.well-known/t3/environment")

    // A stale file: not one request.
    test = try Fixture()
    test.server.kill(700)
    check("a stale file means no agents", await test.adapter.snapshot()?.isEmpty == true && test.server.paths.isEmpty)
    check("status without a server", await test.adapter.status == .notRunning)
    test = try Fixture()
    try test.write(origin: "http://10.0.0.2:3773")
    check("a server elsewhere gets nothing", await test.adapter.snapshot() == nil && test.server.paths.isEmpty)
    check("and says so", await test.adapter.status == .remote)
  }

  private static func verifyList() async throws {
    let test = try Fixture()
    test.server.threads = [.init("a", "running"), .init("b", "waiting", waiting: true), .init("c", "waiting", provider: "codex"),
                           .init("d", "dreaming"), .init("e", "running", provider: "claude_work"), .init("f", "running", moved: true)]
    let first = await test.connected()
    let named = Dictionary(first.map { (($0.model?.value ?? "?"), $0) }, uniquingKeysWith: { a, _ in a })
    check("working", named["model-a"]?.state?.value == .working)
    check("waiting for an answer", named["model-b"]?.state?.value == .waiting)
    check("held by background work is working", named["model-c"]?.state?.value == .working)
    check("an unknown state says nothing, the rest stands", named["model-d"] != nil && named["model-d"]?.state == nil)
    check("a moved thread's old copy is hidden", named["model-f"] == nil && first.count == 5)
    check("names", named["model-a"]?.provider == "Claude" && named["model-c"]?.provider == "Codex" && named["model-e"]?.provider == "T3 Code")
    let scanned = ["claude", "codex"].map { AgentProcess(id: .init(pid: 9, birth: 9), parent: 1, terminal: nil, name: $0).agent }
    check("the scan's own names", scanned == [named["model-a"]?.provider, named["model-c"]?.provider])
    check("one shared process", first.allSatisfy { $0.sharedProcess && $0.process == test.server.process(700) && $0.key != nil })
    check("start time", named["model-a"]?.started?.value == T3CodeWire.date("2023-11-14T21:00:00.000Z"))
    check("no title or link gets through", !String(describing: first).contains(hiddenWords) && !String(describing: first).contains("app.t3.codes"))
    check("connected", await test.adapter.status == .connected)
    check("only the list is ever called", test.server.tools == ["t3_thread_list"])
    check("asked for live ones, without subagents", test.server.asks.first.map {
      $0["allProjects"] as? Bool == true && $0["includeSubagents"] as? Bool == false && $0["limit"] as? Int == 100 &&
        ($0["statuses"] as? [String])?.contains("running") == true
    } == true)

    guard let key = named["model-a"]?.key else { throw CocoaError(.featureUnsupported) }
    check("the link names the thread", await test.adapter.link(for: key)?.absoluteString == "t3code://threads/env-1/a")
    check("no link for another key", await test.adapter.link(for: .init(provider: "Claude", digest: "x")) == nil)
    check("the key can't be read", !key.digest.contains("env") && key.digest.count == 64)

    check("the same list again is no change", await test.sweep().isEmpty)
    test.server.threads[0].model = "model-z"
    let model = await test.sweep()
    check("a new model is one report", model.count == 1 && model.first?.model?.value == "model-z" && model.first?.key == key)

    // Its turn ended, then Sunny put it away.
    test.server.threads[0].status = "completed"
    let done = await test.sweep()
    check("off the live list is your turn", states(done) == [.yourTurn] && done.first?.key == key)
    check("still there while it isn't put away", await test.sweep(400).isEmpty)
    test.server.threads[0].settled = true
    let away = await test.sweep(400)
    check("put away is ended", states(away) == [.ended] && away.first?.ended?.estimated == true)
    check("an ended one keeps its link", await test.adapter.link(for: key) != nil)
    test.server.threads[0].status = "running"
    let back = await test.sweep()
    check("and can come back, as a new run", states(back) == [.working] && back.first?.started?.estimated == true &&
      (back.first?.started?.value ?? start) > (away.first?.ended?.value ?? .distantFuture))
    let now = await test.adapter.snapshot()
    check("a snapshot has them all", now?.count == 5)
    await test.adapter.close()

    let odd = try Fixture()
    odd.server.environment = "env 1/x"
    try odd.tokens.save(.init(value: secret, expires: start.addingTimeInterval(9_000)), for: "env 1/x")
    odd.server.threads = [.init("mcp:1/2", "running")]
    let only = await odd.connected()
    check("odd IDs stay in their place", await odd.adapter.link(for: only.first?.key ?? key)?.absoluteString == "t3code://threads/env%201%2Fx/mcp%3A1%2F2")
    await odd.adapter.close()
  }

  private static func verifyPages() async throws {
    let test = try Fixture()
    test.server.threads = (0..<130).map { .init("t\($0)", "running") }
    let all = await test.connected()
    check("100 and a next page", all.count == 130 && Set(all.map(\.key)).count == 130)
    check("two requests, the second from 100", test.server.asks.count == 2 && test.server.asks[1]["cursor"] as? Int == 100)
    // The last one moves to the front between two pages, so one is seen twice and one not at all.
    _ = await test.sweep()
    test.server.shuffle = true
    check("a list that moved ends nobody's turn", await test.sweep().isEmpty)
    test.server.shuffle = false
    check("nor does it answer a snapshot", await { test.server.shuffle = true; return await test.adapter.snapshot() == nil }())
    test.server.shuffle = false
    test.server.stuckCursor = true
    let asked = test.server.asks.count
    check("a cursor that stands still stops", await test.sweep().isEmpty && test.server.asks.count == asked + 2)
    test.server.stuckCursor = false
    for index in 1..<130 { test.server.threads[index].status = "completed" }
    check("a whole list does", states(await test.sweep()).filter { $0 == .yourTurn }.count == 129)
    test.server.threads = Array(test.server.threads.prefix(1))
    check("in no list at all is ended", states(await test.sweep(400)).filter { $0 == .ended }.count == 129)
    await test.adapter.close()
  }

  private static func verifyEvents() async throws {
    let test = try Fixture()
    test.server.threads = [.init("a", "running")]
    let key = await test.connected().first?.key
    _ = await test.sweep()
    check("two streams, a five-minute heartbeat, from now", test.server.streamAsks.count == 2 && test.server.streamAsks.allSatisfy {
      $0["heartbeatMs"] as? Int == 300_000 && $0["cursor"] is NSNull
    } && Set(test.server.streamAsks.compactMap { $0["name"] as? String }) == ["thread.needs_input", "thread.input_resolved"])
    check("connecting wakes nobody", test.wakes.count == 0)

    var asked = test.server.asks.count
    test.server.send(asks: "q1", thread: "a", at: "2023-11-14T22:13:23.500Z")
    check("a question wakes Orbit", await until { test.wakes.count == 1 })
    test.server.send(asks: "q1", thread: "a", at: "2023-11-14T22:13:23.500Z")
    await pause()
    check("once, even if told twice", test.wakes.count == 1)
    let waiting = await test.adapter.changes()
    check("waiting, at T3's own time, with no request", states(waiting) == [.waiting] && waiting.first?.key == key &&
      waiting.first?.state?.at == T3CodeWire.date("2023-11-14T22:13:23.500Z") && test.server.asks.count == asked)
    check("nothing of the question gets through", !String(describing: waiting).contains(hiddenWords))
    test.server.threads[0].waiting = true
    check("the list agrees", await test.sweep().isEmpty && test.wakes.count == 1)

    // Two open questions: one answer isn't enough.
    test.server.send(asks: "q2", thread: "a")
    await pause()
    test.server.send(answers: "q1", thread: "a")
    await pause()
    check("a second question adds no wake", test.wakes.count == 1)
    check("one of two answered still waits", await test.sweep().isEmpty)
    test.server.send(answers: "q2", thread: "a")
    check("the answer wakes Orbit once", await until { test.wakes.count == 2 })
    test.server.threads[0].waiting = false
    check("working again", states(await test.adapter.changes()) == [.working])

    // The two streams can cross.
    test.server.send(answers: "q3", thread: "a")
    await pause()
    test.server.send(asks: "q3", thread: "a")
    await pause()
    check("an answered question doesn't come back", test.wakes.count == 2)
    check("nor in the list", await test.sweep().isEmpty)

    // A thread the list hasn't shown yet.
    test.server.threads.append(.init("new", "running", waiting: true))
    test.server.send(asks: "q4", thread: "new")
    check("a new thread's question wakes once", await until { test.wakes.count == 3 })
    check("and the list says who it is", states(await test.adapter.changes()) == [.waiting])

    // An event newer than a list on its way wins over it.
    test.server.threads[1].waiting = false
    _ = await test.sweep()
    let server = test.server, counted = test.wakes
    server.holdList = {
      server.send(asks: "q5", thread: "new")
      for _ in 0..<1_000 where counted.count < 4 { try? await Task.sleep(for: .milliseconds(2)) }
    }
    let crossed = await test.sweep()
    let late = await until { test.wakes.count == 4 }
    server.holdList = nil
    let after = crossed.isEmpty ? await test.adapter.changes() : crossed
    check("a list can't undo a newer question", late && states(after) == [.waiting])

    test.server.threads[1].waiting = false
    let calm = await test.sweep()
    test.server.send(asks: "q6", thread: "new", at: "2023-11-14T22:13:21Z")
    _ = await until { test.wakes.count == 5 }
    let tardy = await test.adapter.changes()
    check("told late, it's still newer than what it replaces", states(calm) == [.working] && states(tardy) == [.waiting] &&
      (tardy.first?.state?.at ?? start) > (calm.first?.state?.at ?? .distantFuture))

    // Unknown kinds and fields, a broken message, a gap.
    test.server.threads[1].waiting = true
    _ = await test.sweep()
    asked = test.server.asks.count
    let wakes = test.wakes.count
    test.server.push("thread.needs_input", #"{"method":"notifications/events/later","params":{"x":1}}"#)
    test.server.push("thread.needs_input", #"{"method":"notifications/events/event","params":{"data":{"type":"thread.dreams","threadId":"a","requestId":"z"}}}"#)
    test.server.push("thread.needs_input", #"{"method":"notifications/events/heartbeat","params":{"cursor":"e.1"}}"#)
    await pause()
    check("unknown events and heartbeats change nothing", test.wakes.count == wakes)
    check("and the streams stay", test.server.streams == 2 && test.server.asks.count == asked)
    _ = await test.sweep()
    test.server.threads[0].waiting = true
    asked = test.server.asks.count
    test.server.push("thread.needs_input", #"{"method":"notifications/events/active","params":{"cursor":"e.9","truncated":true}}"#)
    await pause()
    check("after a gap the list is read at once", states(await test.sweep(0)) == [.waiting] && test.server.asks.count > asked)

    // The stream breaks off. No timer: the next sweeps bring it back.
    test.server.breakStreams()
    check("a broken stream is noticed", await until { await test.adapter.status == .unreachable })
    test.server.threads[0].waiting = false
    let quiet = test.server.paths.count
    check("no retry before its time", await test.sweep(2).isEmpty && test.server.paths.count == quiet)
    check("then back, with what was missed", states(await test.sweep(4)) == [.working])
    let two = await until { test.server.streams == 2 }
    let status = await test.adapter.status
    check("both streams again", two && status == .connected)
    await test.adapter.close()
  }

  private static func verifyBrokenReplies() async throws {
    let test = try Fixture()
    test.server.threads = [.init("a", "running")]
    _ = await test.connected()
    _ = await test.sweep()
    for (name, body) in [("half", #"{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"threads":[{"threadId":"a","#),
                         ("huge", String(repeating: " ", count: 5_000_000)), ("empty", ""),
                         ("an error", #"{"result":{"isError":true,"structuredContent":{"threads":[],"nextCursor":null,"total":0}}}"#)] {
      test.server.listBody = body
      check(name + " reply ends nothing", await test.sweep(400).isEmpty)
      check(name + " reply is no answer", await test.adapter.status == .unreachable)
      test.server.listBody = nil
      _ = await test.sweep(400)
      check("over " + name, await test.adapter.status == .connected)
      _ = await until { test.server.streams == 2 && test.server.activeSent }
    }

    // Gone, but its process lives: 5, 10, 20 ... 300 seconds.
    test.server.down = true
    test.server.breakStreams()
    _ = await until { await test.adapter.status == .unreachable }
    let before = test.server.paths.count
    for _ in 0..<720 { _ = await test.sweep(5) }
    let tries = test.server.paths.count - before
    check("an hour without a server is under 20 tries, not 720 (\(tries))", (12..<20).contains(tries))
    check("the token isn't sent to nobody", try test.tokens.read("env-1") != nil)
    await test.adapter.close()

    let old = try Fixture()
    old.server.offered = ["thread.run_settled"]
    _ = await old.adapter.changes()
    let paths = old.server.paths.count
    _ = await old.sweep(900)
    check("a T3 without these events needs an update", await old.adapter.status == .needsUpdate && old.server.paths.count == paths)
  }

  private static func verifyRefusal() async throws {
    // Revoked while connected: T3 says so on the stream.
    var test = try Fixture()
    test.server.threads = [.init("a", "running")]
    _ = await test.connected()
    test.server.valid = false
    test.server.push("thread.needs_input", #"{"method":"notifications/events/terminated","params":{"error":{"code":-32024,"message":"Access revoked"}}}"#)
    check("revoked: sign in again", await until { await test.adapter.status == .signInAgain })
    check("the token is dropped", test.tokens.count == 0)
    check("both streams ended", await until { test.server.streams == 0 })
    let sent = test.server.paths.count
    for _ in 0..<100 { _ = await test.sweep(30) }
    check("no retry", test.server.paths.count == sent)
    check("a snapshot can't tell", await test.adapter.snapshot() == nil)

    // Revoked while away: a plain 401.
    test = try Fixture()
    test.server.valid = false
    _ = await test.adapter.changes()
    _ = await test.sweep(600)
    check("a 401 is one try", await test.adapter.status == .signInAgain && test.server.withToken == 1 && test.tokens.count == 0)

    // 30 days over.
    test = try Fixture()
    _ = await test.connected()
    let used = test.server.withToken
    _ = await test.sweep(90_000)
    check("an old token isn't sent", await test.adapter.status == .signInAgain && test.server.withToken == used && test.tokens.count == 0)

    // The Keychain can't be read just now.
    test = try Fixture()
    test.tokens.locked = true
    _ = await test.adapter.changes()
    check("a locked store isn't a refusal", await test.adapter.status == .unreachable && test.server.withToken == 0)
    test.tokens.locked = false
    _ = await test.sweep(30)
    check("and works later", await test.adapter.status == .connected)
    await test.adapter.close()
  }

  private static func verifySignIn() async throws {
    var test = try Fixture(signedIn: false)
    _ = await test.adapter.changes()
    check("not signed in", await test.adapter.status == .signIn)
    let page = T3CodeSeen()
    var server = test.server, door = test.door
    var end = await test.adapter.signIn { [server, door] url in
      page.url = url
      // A stranger's visits first.
      page.replies = [door.visit("GET /callback?code=x&state=wrong&iss=http%3A%2F%2F127.0.0.1%3A3773 HTTP/1.1"),
                      door.visit("GET /favicon.ico HTTP/1.1"), door.visit("POST /callback HTTP/1.1"),
                      door.visit(server.approve(url).replacingOccurrences(of: "3773", with: "3774"))]
      page.last = door.visit(server.approve(url))
    }
    check("signed in", end == .done && page.last != nil)
    check("a wrong state, path, method or server is refused", page.replies.allSatisfy { $0 == nil } && page.replies.count == 4)
    let fields = page.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
    check("the page asks by PKCE on loopback", page.url?.absoluteString.hasPrefix("http://127.0.0.1:3773/oauth/mcp/authorize?") == true &&
      fields.first { $0.name == "code_challenge_method" }?.value == "S256" &&
      fields.first { $0.name == "redirect_uri" }?.value == "http://127.0.0.1:50123/callback")
    check("the server's own PKCE check passed", server.exchanged == 1)
    check("the door is closed", door.closed)
    check("kept under its environment, for 30 days", try test.tokens.read("env-1") == .init(value: "granted-1", expires: start.addingTimeInterval(2_592_000)))
    server.valid = true
    server.accepted = "granted-1"
    server.threads = [.init("a", "running")]
    check("and used at the next sweep", states(await test.connected()) == [.working])
    check("sign out", await test.adapter.signOut())
    check("gives the token back", server.revoked == ["granted-1"] && test.tokens.count == 0)
    check("then waits", await test.adapter.status == .signIn)
    _ = await test.sweep(600)
    check("for good", await test.adapter.status == .signIn)

    test = try Fixture(signedIn: false)
    (server, door) = (test.server, test.door)
    server.scope = "orchestration:read orchestration:operate"
    end = await test.adapter.signIn { [server, door] in _ = door.visit(server.approve($0)) }
    check("more than Read only is given back", end == .tooMuch && server.revoked == ["granted-1"] && test.tokens.count == 0)

    end = await test.adapter.signIn { [door] url in
      let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
      _ = door.visit("GET /callback?error=access_denied&state=\(state)&iss=http%3A%2F%2F127.0.0.1%3A3773 HTTP/1.1")
    }
    check("denied", end == .denied && test.tokens.count == 0)

    // While Sunny is in the browser, another server takes the place of this one.
    server.scope = T3CodeSignIn.scope
    let exchanged = server.exchanged
    end = await test.adapter.signIn { [server, door] url in
      server.environment = "env-other"
      _ = door.visit(server.approve(url))
    }
    check("a server replaced meanwhile gets no code", end == .failed && server.exchanged == exchanged && test.tokens.count == 0)
    server.environment = "env-1"
    server.badToken = true
    end = await test.adapter.signIn { [server, door] in _ = door.visit(server.approve($0)) }
    check("a token that would break a header is refused", end == .failed && test.tokens.count == 0)
    server.badToken = false
    test.tokens.locked = true
    let returned = server.revoked.count
    end = await test.adapter.signIn { [server, door] in _ = door.visit(server.approve($0)) }
    check("a token that can't be kept is given back", end == .failed && server.revoked.count == returned + 1)

    test = try Fixture(signedIn: false, patience: .milliseconds(50))
    end = await test.adapter.signIn { _ in }
    check("nobody came", end == .timedOut && test.door.closed)
    test.server.kill(700)
    end = await test.adapter.signIn { _ in }
    check("no server to sign in to", end == .notRunning)

    // RFC 7636, appendix B.
    let sum = T3CodeSignIn.base64(Data(SHA256.hash(data: Data("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk".utf8))))
    check("the PKCE example", sum == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    let one = T3CodeSignIn(origin: "x"), other = T3CodeSignIn(origin: "x")
    check("fresh secrets each time", one.verifier.count == 43 && one.verifier != other.verifier && one.state != other.state && one.state != one.verifier)
  }

  /// One quiet hour, with a sweep every 10 seconds.
  private static func verifyRest() async throws {
    let test = try Fixture()
    _ = await test.connected()
    _ = await test.sweep(30)
    let before = test.server.paths.count
    for second in stride(from: 10, through: 3_600, by: 10) {
      if second % 300 == 0 { test.server.heartbeat() }
      _ = await test.sweep(10)
    }
    await pause()
    let lists = test.server.paths.count - before
    print("REST one hour: heartbeats 24, wakes of Orbit \(test.wakes.count), list requests \(lists) on 360 sweeps")
    check("a quiet hour wakes nobody", test.wakes.count == 0 && test.server.streams == 2)
    check("one list in 30 seconds", (110...121).contains(lists))
    let paths = test.server.paths.count
    test.clock.move(3_600)
    await pause()
    check("no timer of its own", test.server.paths.count == paths)
    await test.adapter.close()
  }

  private static func verifyClose() async throws {
    let test = try Fixture()
    test.server.threads = [.init("a", "running")]
    _ = await test.connected()
    check("two streams open", test.server.streams == 2)
    await test.adapter.close()
    check("closing ends both", await until { test.server.streams == 0 })
    let paths = test.server.paths.count
    test.server.send(asks: "q", thread: "a")
    let later = await test.sweep(600), all = await test.adapter.snapshot()
    check("and nothing after it", later.isEmpty && all == nil && test.wakes.count == 0 && test.server.paths.count == paths)

    // Closed with a list on its way.
    let busy = try Fixture()
    busy.server.threads = [.init("a", "running")]
    let adapter = busy.adapter
    busy.server.holdList = { await adapter.close() }
    let late = await busy.adapter.changes()
    check("a late list brings nothing back", late.isEmpty && busy.server.asks.count == 1)
    check("no stream is left", await until { busy.server.streams == 0 })
  }

  private static func verifyLines() {
    let text = Data(": hi\r\nevent: message\r\ndata: {\"a\":\"\u{e9}\"}\r\n\r\ndata: one\ndata: two\n\n\ndata: half".utf8)
    var whole = T3CodeWire.Lines(), bytes = T3CodeWire.Lines(), single: [Data] = []
    let once = (try? whole.add(text)) ?? []
    for byte in text { single += (try? bytes.add(Data([byte]))) ?? [] }
    check("messages", once.map { String(decoding: $0, as: UTF8.self) } == ["{\"a\":\"\u{e9}\"}\n", "one\ntwo\n"])
    check("cut anywhere, the same", once == single)
    var long = T3CodeWire.Lines()
    check("an endless line stops", (try? long.add(Data(repeating: 65, count: 300_000))) == nil)
    var many = T3CodeWire.Lines()
    check("an endless message stops", (try? many.add(Data(String(repeating: "data: xxxxxxxx\n", count: 40_000).utf8))) == nil)
  }

  private static func verifyWeb() async throws {
    let web = T3CodeWeb(protocols: [T3CodeStub.self])
    func request(_ path: String) -> URLRequest { URLRequest(url: URL(string: "http://127.0.0.1:9" + path)!) }
    check("a reply in parts", try await web.read(request("/parts"), limit: 100) == Data("onetwo".utf8))
    check("a reply over its limit stops", (try? await web.read(request("/parts"), limit: 5)) == nil)
    check("a reply that breaks off", (try? await web.read(request("/broken"), limit: 100)) == nil)
    check("nobody there", (try? await web.read(request("/nobody"), limit: 100)) == nil)
    let moved = try? await web.open(request("/moved"), stream: false)
    check("a redirect isn't followed", moved?.status != 200 && !T3CodeStub.seen.withLock { $0 }.contains("/elsewhere"))
    let open = try await web.open(request("/open"), stream: true)
    var parts = open.body.makeAsyncIterator()
    check("a stream gives its part at once", try await parts.next() == Data("first".utf8))
    let reader = Task { for try await _ in open.body {} }
    reader.cancel()
    check("cancelling ends the request", await until { T3CodeStub.stopped.withLock { $0 }.contains("/open") })
  }

  private static func verifyDoor() async throws {
    let door = T3CodeLoopback()
    let port = try await door.open { _ in nil }
    check("the listener gets a port", port > 0)
    door.close()
    let second = T3CodeLoopback()
    check("and another one", try await second.open { _ in nil } > 0)
    second.close()
  }
}

// MARK: Stand-ins

private final class T3CodeClock: Sendable {
  private let time: OSAllocatedUnfairLock<Date>
  init(_ start: Date) { time = .init(initialState: start) }
  var now: Date { time.withLock { $0 } }
  func move(_ seconds: Double) { time.withLock { $0 += seconds } }
}

private final class T3CodeCounter: Sendable {
  private let value = OSAllocatedUnfairLock(initialState: 0)
  var count: Int { value.withLock { $0 } }
  func add() { value.withLock { $0 += 1 } }
}

private final class T3CodeSeen: @unchecked Sendable {
  var url: URL?, replies: [String?] = [], last: String?
}

private final class T3CodeMemoryTokens: T3CodeTokens, @unchecked Sendable {
  private let lock = NSLock()
  private var kept: [String: T3CodeToken] = [:]
  private var shut = false
  var locked: Bool { get { lock.withLock { shut } } set { lock.withLock { shut = newValue } } }
  var count: Int { lock.withLock { kept.count } }
  func read(_ environment: String) throws -> T3CodeToken? {
    try lock.withLock { if shut { throw CocoaError(.userCancelled) }; return kept[environment] }
  }
  func save(_ token: T3CodeToken, for environment: String) throws {
    try lock.withLock { if shut { throw CocoaError(.userCancelled) }; kept[environment] = token }
  }
  func remove(_ environment: String?) throws {
    lock.withLock { if let environment { kept[environment] = nil } else { kept = [:] } }
  }
}

private final class T3CodeFakeDoor: T3CodeDoor, @unchecked Sendable {
  private let lock = NSLock()
  private var answer: (@Sendable (String) -> String?)?
  private var shut = false
  var closed: Bool { lock.withLock { shut } }
  func open(_ answer: @escaping @Sendable (String) -> String?) async throws -> UInt16 {
    lock.withLock { self.answer = answer; shut = false }
    return 50_123
  }
  func visit(_ line: String) -> String? { lock.withLock { answer }?(line) }
  func close() { lock.withLock { shut = true } }
}

/// T3 0.1.17's answers, in the shapes its source and tests show.
private final class T3CodeFakeServer: T3CodeTransport, @unchecked Sendable {
  struct Thread {
    let id: String
    var status: String, waiting: Bool, provider: String, model: String, moved: Bool, settled = false
    init(_ id: String, _ status: String, waiting: Bool = false, provider: String = "claudeAgent", moved: Bool = false) {
      (self.id, self.status, self.waiting, self.provider, self.moved) = (id, status, waiting, provider, moved)
      model = "model-" + id
    }
    var json: [String: Any] {
      ["threadId": id, "projectId": "p1", "title": "Secret title", "link": "https://app.t3.codes/threads/env-1/\(id)", "status": status,
       "providerInstanceId": provider, "model": model, "waitingForInput": waiting, "settled": settled, "brandNew": ["x": 1],
       "createdAt": "2023-11-14T21:00:00.000Z", "movedTo": moved ? ["environmentId": "e"] : NSNull()]
    }
  }

  private let lock = NSRecursiveLock()
  private func safe<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }

  // Set up and read between calls only, from the probe's one line of work.
  var environment = "env-1", accepted = "made-up-token", scope = T3CodeSignIn.scope
  var valid = true, down = false, shuffle = false, stuckCursor = false, badToken = false
  var descriptorStatus = 200
  var offered = ["thread.needs_input", "thread.input_resolved", "thread.run_settled"]
  var threads: [Thread] = []
  var listBody: String?
  var holdList: (@Sendable () async -> Void)? // between the answer and its arrival

  private var alive: [pid_t: UInt64] = [700: 1_699_999_190 * 1_000_000]
  private var log: [(path: String, token: String?)] = []
  private var called: [(tool: String, ask: [String: Any])] = []
  private var opened: [[String: Any]] = []
  private var live: [String: AsyncThrowingStream<Data, any Error>.Continuation] = [:]
  private var actives = 0
  private var challenges: [String: String] = [:]
  private(set) var exchanged = 0, revoked: [String] = []

  var paths: [String] { safe { log.map(\.path) } }
  var tokens: Set<String> { safe { Set(log.compactMap(\.token)) } }
  var withToken: Int { safe { log.count { $0.token != nil } } }
  var tools: Set<String> { safe { Set(called.map(\.tool)) } }
  var asks: [[String: Any]] { safe { called.map(\.ask) } }
  var streamAsks: [[String: Any]] { safe { opened } }
  var streams: Int { safe { live.count } }
  var activeSent: Bool { safe { actives >= 2 } }

  func process(_ pid: pid_t) -> AgentProcess.ID? { safe { alive[pid].map { .init(pid: pid, birth: $0) } } }
  func kill(_ pid: pid_t) { safe { alive[pid] = nil } }
  func revive(_ pid: pid_t, birth: UInt64) { safe { alive[pid] = birth * 1_000_000 } }

  func push(_ name: String, _ json: String) {
    let text = "event: message\ndata: \(json)\n\n"
    _ = safe { live[name] }?.yield(Data(text.utf8))
  }
  func send(asks question: String, thread: String, at time: String = "2023-11-14T22:13:27Z") {
    push("thread.needs_input", event("thread.needs_input", question, thread, time))
  }
  func send(answers question: String, thread: String, at time: String = "2023-11-14T22:13:28Z") {
    push("thread.input_resolved", event("thread.input_resolved", question, thread, time))
  }
  private func event(_ type: String, _ question: String, _ thread: String, _ time: String) -> String {
    """
    {"jsonrpc":"2.0","method":"notifications/events/event","params":{"eventId":"evt_1","name":"\(type)","timestamp":"\(time)","cursor":"e.2",\
    "data":{"id":"m","type":"\(type)","occurredAt":"\(time)","projectId":"p1","threadId":"\(thread)","parentThreadId":null,\
    "actor":{"type":"agent","label":"Secret title"},"isSubagentChild":false,"requestId":"\(question)","kind":"approval","future":true}}}
    """
  }
  func heartbeat() {
    for name in safe({ Array(live.keys) }) { push(name, #"{"method":"notifications/events/heartbeat","params":{"cursor":"e.3"}}"#) }
  }
  func breakStreams() {
    let ending = safe { defer { live = [:]; actives = 0 }; return Array(live.values) }
    ending.forEach { $0.finish(throwing: URLError(.networkConnectionLost)) }
  }

  /// Sunny picks an access level in the browser; T3 sends the browser back with a code.
  func approve(_ page: URL) -> String {
    let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func field(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
    safe { challenges["code-1"] = field("code_challenge") }
    return "GET /callback?code=code-1&state=\(field("state"))&iss=http%3A%2F%2F127.0.0.1%3A3773 HTTP/1.1"
  }

  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply {
    let path = request.url!.path, bearer = request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst(7)) }
    safe { log.append((path, bearer)) }
    if down { throw URLError(.cannotConnectToHost) }
    switch path {
    case "/.well-known/t3/environment":
      return reply(["environmentId": environment, "label": "Secret title", "serverVersion": "0.1.17"], descriptorStatus)
    case "/oauth/mcp/register": return reply(["client_id": "client.1"], 201)
    case "/oauth/mcp/token": return token(form(request))
    case "/oauth/mcp/revoke":
      safe { revoked.append(form(request)["token"] ?? "") }
      return T3CodeReply(status: 200, body: AsyncThrowingStream { $0.finish() })
    case "/mcp": break
    default: return reply([:], 404)
    }
    guard valid, bearer == accepted else { return reply(["error": "invalid_mcp_credential"], 401) }
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    let method = body["method"] as! String, params = body["params"] as! [String: Any]
    // T3 refuses a call whose headers don't match it.
    guard request.value(forHTTPHeaderField: "Mcp-Method") == method, request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2026-07-28",
          (params["_meta"] as? [String: Any])?["io.modelcontextprotocol/protocolVersion"] as? String == "2026-07-28",
          request.value(forHTTPHeaderField: "Mcp-Name") == params["name"] as? String, request.value(forHTTPHeaderField: "Origin") == nil
    else { return reply(["error": ["code": -32_020]], 400) }
    switch method {
    case "events/list": return reply(["result": ["events": offered.map { ["name": $0, "description": "x", "delivery": ["poll", "push"]] }]])
    case "events/stream": return listen(params)
    default:
      let answer = list(params)
      await holdList?()
      return answer
    }
  }

  private func listen(_ params: [String: Any]) -> T3CodeReply {
    let name = params["name"] as! String, (stream, feed) = AsyncThrowingStream<Data, any Error>.makeStream()
    safe { opened.append(params); live[name] = feed }
    feed.onTermination = { [self] reason in
      if case .cancelled = reason { safe { live[name] = nil } }
    }
    push(name, #"{"jsonrpc":"2.0","method":"notifications/events/active","params":{"cursor":"e.1","truncated":false,"heartbeatMs":300000}}"#)
    safe { actives += 1 }
    return T3CodeReply(status: 200, body: stream)
  }

  private func list(_ params: [String: Any]) -> T3CodeReply {
    let ask = params["arguments"] as? [String: Any] ?? [:]
    safe { called.append((params["name"] as? String ?? "", ask)) }
    if let listBody { return T3CodeReply(status: 200, body: AsyncThrowingStream { $0.yield(Data(listBody.utf8)); $0.finish() }) }
    var found = threads
    if let wanted = ask["statuses"] as? [String] { found = found.filter { wanted.contains($0.status) || $0.status == "dreaming" } }
    if let put = ask["settled"] as? Bool { found = found.filter { $0.settled == put } }
    let from = ask["cursor"] as? Int ?? 0, limit = ask["limit"] as? Int ?? 20
    if shuffle, from > 0, let last = found.popLast() { found.insert(last, at: 0) }
    let page = found.dropFirst(from).prefix(limit)
    var next: Any = from + limit < found.count ? from + limit : NSNull()
    if stuckCursor { next = 100 }
    return reply(["jsonrpc": "2.0", "id": 1, "result": ["resultType": "complete", "structuredContent": [
      "projectId": NSNull(), "threads": page.map(\.json), "nextCursor": next, "total": found.count
    ] as [String: Any], "content": [["type": "text", "text": "Secret title"]]] as [String: Any]])
  }

  private func token(_ fields: [String: String]) -> T3CodeReply {
    let sum = T3CodeSignIn.base64(Data(SHA256.hash(data: Data((fields["code_verifier"] ?? "").utf8))))
    guard fields["grant_type"] == "authorization_code", let code = fields["code"], safe({ challenges.removeValue(forKey: code) }) == sum,
          fields["redirect_uri"] == "http://127.0.0.1:50123/callback", fields["client_id"] == "client.1",
          fields["resource"] == "http://127.0.0.1:3773/mcp" else { return reply(["error": "invalid_grant"], 400) }
    safe { exchanged += 1 }
    return reply(["access_token": badToken ? "bad\r\ntoken" : "granted-1", "token_type": "Bearer", "expires_in": 2_592_000, "scope": scope])
  }

  private func form(_ request: URLRequest) -> [String: String] {
    let items = URLComponents(string: "http://x/?" + String(decoding: request.httpBody ?? Data(), as: UTF8.self))?.queryItems ?? []
    return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
  }

  private func reply(_ json: [String: Any], _ status: Int = 200) -> T3CodeReply {
    let data = try! JSONSerialization.data(withJSONObject: json)
    return T3CodeReply(status: status, body: AsyncThrowingStream { feed in
      feed.yield(data.prefix(data.count / 2))
      feed.yield(data.dropFirst(data.count / 2))
      feed.finish()
    })
  }
}

/// Answers the real `URLSession` without a network.
private final class T3CodeStub: URLProtocol, @unchecked Sendable {
  static let seen = OSAllocatedUnfairLock(initialState: [String]()), stopped = OSAllocatedUnfairLock(initialState: [String]())
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() { let path = request.url!.path; Self.stopped.withLock { $0.append(path) } }
  override func startLoading() {
    let url = request.url!, path = url.path
    Self.seen.withLock { $0.append(path) }
    func head(_ status: Int, _ fields: [String: String] = [:]) -> HTTPURLResponse {
      HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: fields)!
    }
    switch path {
    case "/nobody": client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    case "/moved":
      // A real server's 307 is the reply once it isn't followed. Here the request may just end.
      let to = URLRequest(url: URL(string: "http://127.0.0.1:9/elsewhere")!)
      client?.urlProtocol(self, wasRedirectedTo: to, redirectResponse: head(307, ["Location": to.url!.absoluteString]))
    case "/open":
      client?.urlProtocol(self, didReceive: head(200, ["Content-Type": "text/event-stream"]), cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data("first".utf8))
    default:
      client?.urlProtocol(self, didReceive: head(200), cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data("one".utf8))
      client?.urlProtocol(self, didLoad: Data("two".utf8))
      if path == "/broken" { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
      else { client?.urlProtocolDidFinishLoading(self) }
    }
  }
}
