import AppKit
import Darwin

/// Two quick Opens on different rows: the last press decides what is in front, and the first says nothing. Herdr's core and
/// window, T3 Code's server and app, and the screen are made up, and as slow as the probe wants. Nothing real is opened.
@main @MainActor
enum AgentOpenOrderAppProbe {
  private static var passed = 0, missed = 0
  private static func check(_ name: String, _ ok: Bool, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(name) | \(seen())") }
  }

  private final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    func edit<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&stored) } }
  }

  /// One answer to each connection, each on a thread of its own, so a slow one holds up no other.
  private final class Server: @unchecked Sendable {
    init(_ path: String, lines: Int, answer: @escaping @Sendable (String) -> String) {
      let listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
      let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      precondition(bound == 0 && listen(listener, 8) == 0, "stand-in socket: errno \(errno)")
      Thread.detachNewThread {
        while true {
          let fd = accept(listener, nil, nil)
          guard fd >= 0 else { return }
          Thread.detachNewThread {
            var text = [UInt8](), byte: UInt8 = 0
            while text.filter({ $0 == 10 }).count < lines, Darwin.read(fd, &byte, 1) == 1 { text.append(byte) }
            let bytes = Array(answer(String(decoding: text, as: UTF8.self)).utf8)
            _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
          }
        }
      }
    }
  }

  /// Herdr's window with t2 and t9 in two tabs. A focus takes `pace` seconds, and moves the pane at its end.
  private final class Window: @unchecked Sendable {
    let front = Shared("none"), pace = Shared(["t2": 0.0, "t9": 0.0]), refuses = Shared(false), focused = Shared<[String]>([])
    func answer(_ line: String) -> String {
      let shown = front.value
      if line.contains(#""ls""#) {
        let tabs = ["t2", "t9"].map { #"{"id":"tab-\#($0)","name":"1","active":\#($0 == shown),"settled":false,"terminals":[{"terminal":"\#($0)","pane":"pane-\#($0)","status":"working","app":"claude-code","name":null,"sub_agents":[]}]}"# }
        return #"{"spaces":[{"id":"space-1","name":"Alpha","folder":"/tmp","machine":null,"active":true,"tabs":[\#(tabs.joined(separator: ","))]}],"recent":[]}"# + "\n"
      }
      if line.contains(#""status""#) {
        return #"{"space":"space-1","tab":"tab-\#(shown)","focused_pane":"pane-\#(shown)","layout":"main","agent":"\#(shown)","floats":{},"overlays":[],"errors":[]}"# + "\n"
      }
      guard let address = ["t2", "t9"].first(where: { line.contains(#""\#($0)""#) }) else { return "" }
      let no = refuses.value
      Thread.sleep(forTimeInterval: pace.value[address]!)
      if no { return #"{"error":"no running terminal"}"# + "\n" }
      front.value = address
      focused.edit { $0.append(address) }
      return #"{"ok":true}"# + "\n"
    }
  }

  private nonisolated static let environment = "0b6f3a52-94c1-4d7e-8a10-5f2d6c7b8e90"
  private static let threads = ["3534bc83-1c17-4a1e-9118-601c2766d355", "3534bc83-1c17-4a1e-9118-601c2766d356"]

  /// macOS and T3 Code's app. A link takes `pace` seconds, and T3 comes to the front with it by itself, as an app does.
  @MainActor private final class Mac {
    let window: Window
    var front: [String] = [], links: [String] = [], pace = [0.0, 0.0], accepts = true
    init(_ window: Window) { self.window = window }
    var desktop: T3CodeDesktop {
      T3CodeDesktop(running: { _ in [.init(pid: 900, bundle: T3CodeDesktop.bundle, place: URL(fileURLWithPath: "/made-up/T3 Code.app"))] },
                    give: { [self] link, _ in
                      let i = threads.firstIndex { link.absoluteString.hasSuffix($0) }!, takes = accepts
                      // Not cut short by a cancelled press: macOS has the link already.
                      let wait = pace[i]
                      await Task.detached { try? await Task.sleep(for: .seconds(wait)) }.value
                      guard takes else { return false }
                      links.append("t3 \(i)")
                      front.append("t3 \(i)")
                      return true
                    },
                    front: { [self] _, _ in front.append("t3 " + (links.last?.suffix(1) ?? "?")); return true })
    }
    func herdr() { front.append("herdr " + window.front.value) }
  }

  private static func until(_ seconds: Double = 4, _ done: () -> Bool) async -> Bool {
    let end = Date(timeIntervalSinceNow: seconds)
    while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
    return done()
  }
  private static func settle(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    signal(SIGPIPE, SIG_IGN)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }

    let birth = UInt64(Date().timeIntervalSince1970 - 900) * 1_000_000, now = Int(Date().timeIntervalSince1970 * 1000)
    let agents = [20: "t2", 21: "t9"].mapValues { _ in "claude" }.map { AgentProcess(id: .init(pid: pid_t($0.key), birth: birth), parent: 1, terminal: dev_t($0.key), name: $0.value) }
    let terminals = [("t2", 20), ("t9", 21)].map { #"{"address":"\#($0)","state":"live","pid":\#($1),"cwd":"/","labels":{},"foreground":{"pid":\#($1),"name":"claude","argv":[],"cwd":"/tmp/\#($0)"},"status":{"app":"claude-code","state":"working"},"status_ms":\#(now),"finished_ms":null}"# }
    let greeting = #"{"jsonrpc":"2.0","id":1,"result":{"generation":1}}"# + "\n" + #"{"jsonrpc":"2.0","id":2,"result":{"channel":null,"seq":10,"terminals":[\#(terminals.joined(separator: ","))]}}"# + "\n"
    let core = Server("core.sock", lines: 2) { _ in greeting }
    let window = Window(), door = Server("window.sock", lines: 1, answer: window.answer), mac = Mac(window)
    defer { withExtendedLifetime((core, door)) {} }

    let folder = URL(fileURLWithPath: own).appendingPathComponent("t3")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(#"{"version":1,"pid":700,"port":3773,"origin":"http://127.0.0.1:3773","startedAt":"\#(Date().formatted(.iso8601))"}"#.utf8)
      .write(to: folder.appendingPathComponent("server-runtime.json"))
    let server = OrderServer(environment, threads.map { ($0, "running") })
    let t3 = T3CodeAdapter(.init(folder: folder, process: { $0 == 700 ? .init(pid: 700, birth: birth) : nil }, web: server, tokens: OrderTokens(), desktop: mac.desktop)) {}
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { projects in
      [HerdrAdapter(projects: projects, socket: "core.sock", window: "window.sock",
                    processes: HerdrProcesses(find: { pid in agents.first { $0.id.pid == pid } }, group: { _ in [] }), front: { _, _ in mac.herdr(); return true }), t3]
    }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-open-order-" + UUID().uuidString)!)
    var said: [PasteNotice] = []
    hub.onOpenFailed = { said.append($0) }
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    guard await until(4, { hub.pollDiscovery(idle: false); return hub.detected.count == 4 }) else { check("four rows", false, hub.detected.count); exit(1) }
    func herdr(_ address: String) -> UUID { hub.detected.first { $0.value.project?.value == address }!.key }
    func thread(_ i: Int) -> UUID { hub.detected.first { $0.value.model?.value == "model of " + threads[i] }!.key }

    /// One press, `gap` seconds, the next, and time for everything slow to end.
    func press(_ first: UUID, _ second: UUID? = nil, gap: Double = 0.1, rest: Double = 1.4) async {
      (mac.front, mac.links, said) = ([], [], [])
      window.focused.value = []
      hub.returnToSource(first)
      if let second {
        await settle(gap)
        hub.returnToSource(second)
      }
      await settle(rest)
    }
    func reset() { (mac.pace, mac.accepts, window.refuses.value, window.pace.value) = ([0, 0], true, false, ["t2": 0, "t9": 0]) }

    await press(herdr("t2"), rest: 0.4)
    check("one press on a pane", mac.front == ["herdr t2"] && said.isEmpty, (mac.front, said))
    await press(thread(0), rest: 0.4)
    check("one press on a thread", mac.front.last == "t3 0" && mac.links == ["t3 0"] && said.isEmpty, (mac.front, said))
    window.refuses.value = true
    await press(herdr("t2"), rest: 0.4)
    check("one press that fails still says so", said.map(\.title) == ["Couldn’t open that pane."], said)
    reset()

    window.pace.value["t2"] = 0.7
    await press(herdr("t2"), thread(0), rest: 0.4)
    check("a slow pane, then a thread: the thread doesn't wait for Herdr", mac.links == ["t3 0"], mac.links)
    await settle(1)
    check("a slow pane, then a thread: the thread stays in front", mac.front.last == "t3 0" && !mac.front.contains { $0.hasPrefix("herdr") } && said.isEmpty, (mac.front, said))
    window.refuses.value = true
    await press(herdr("t2"), thread(0))
    check("a slow pane that fails, then a thread: nothing is said, the thread stays", mac.front.last == "t3 0" && said.isEmpty, (mac.front, said))
    reset()

    mac.pace[0] = 0.7
    await press(thread(0), herdr("t9"))
    check("a slow thread, then a pane: the pane stays in front", mac.front.last == "herdr t9" && said.isEmpty, (mac.front, said))
    mac.accepts = false
    await press(thread(0), herdr("t9"))
    check("a slow thread that fails, then a pane: nothing is said, the pane stays", mac.front.last == "herdr t9" && said.isEmpty, (mac.front, said))
    reset()

    window.pace.value["t2"] = 0.7
    await press(herdr("t2"), herdr("t9"))
    check("two panes, the first one slow: Herdr shows the second", window.front.value == "t9" && mac.front.last == "herdr t9" && said.isEmpty, (window.focused.value, mac.front, said))
    reset()

    mac.pace[0] = 0.7
    await press(thread(0), thread(1))
    check("two threads, the first one slow: T3 Code has the second last", mac.links.last == "t3 1" && mac.front.last == "t3 1" && said.isEmpty, (mac.links, mac.front, said))
    reset()

    // Three in a row: the second never started, and the first is still at work.
    mac.pace[0] = 0.7
    (mac.front, mac.links, said) = ([], [], [])
    for id in [thread(0), herdr("t2"), herdr("t9")] { hub.returnToSource(id); await settle(0.05) }
    await settle(1.6)
    check("three quick ones: the last one", mac.front.last == "herdr t9" && window.front.value == "t9" && said.isEmpty, (mac.front, said))
    reset()

    window.pace.value["t2"] = 0.3
    await press(herdr("t2"), herdr("t2"))
    check("the same row twice: it opens, and nothing is said", mac.front.last == "herdr t2" && said.isEmpty, (mac.front, said))
    reset()

    window.pace.value["t2"] = 0.5
    window.refuses.value = true
    (mac.front, said) = ([], [])
    hub.returnToSource(thread(0))
    hub.returnToSource(herdr("t2"))
    await settle(1.6)
    check("the last one fails: one notice, about that one", said.map(\.title) == ["Couldn’t open that pane."], said)
    reset()

    // T3 Code took the link and never answers.
    mac.pace[0] = 8
    await press(thread(0), herdr("t9"), rest: 3.6)
    check("one that hangs holds up the next for three seconds at most", mac.front.last == "herdr t9", mac.front)
    await press(herdr("t2"), rest: 0.5)
    check("and only once", mac.front.last == "herdr t2", mac.front)

    hub.stopDiscovery()
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS the last Open wins, and an earlier one says nothing")
  }
}

private struct OrderTokens: T3CodeTokens {
  func read(_ environment: String) throws -> T3CodeToken? { .init(value: "made-up", expires: Date().addingTimeInterval(86_400)) }
  func save(_ token: T3CodeToken, for environment: String) throws {}
  func remove(_ environment: String?) throws {}
}

/// T3's server with made-up threads: its ID, the two streams, and the list.
private final class OrderServer: T3CodeTransport, @unchecked Sendable {
  private let lock = NSLock(), environment: String
  private var listed: [(id: String, status: String)], count = 0
  private var feeds: [AsyncThrowingStream<Data, any Error>.Continuation] = []

  init(_ environment: String, _ threads: [(id: String, status: String)]) { (self.environment, listed) = (environment, threads) }
  var threads: [(id: String, status: String)] { get { lock.withLock { listed } } set { lock.withLock { listed = newValue } } }
  var requests: Int { lock.withLock { count } }

  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply {
    lock.withLock { count += 1 }
    guard request.url?.path == "/mcp" else { return reply(["environmentId": environment]) }
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any], params = body["params"] as? [String: Any]
    switch body["method"] as! String {
    case "events/list":
      return reply(["result": ["events": ["thread.needs_input", "thread.input_resolved"].map { ["name": $0, "delivery": ["push"]] }]])
    case "events/stream":
      let (stream, feed) = AsyncThrowingStream<Data, any Error>.makeStream()
      lock.withLock { feeds.append(feed) }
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
