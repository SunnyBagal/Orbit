import AppKit

/// Open thread: which link goes out, to which app, and what is said when it can't. The server, T3 Code's app and macOS's
/// opener are made up, so no link is ever opened and no app is asked for.
@main @MainActor
enum T3CodeOpenAppProbe {
  private static var passed = 0, missed = 0
  private static func check(_ name: String, _ ok: Bool, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(name) \(seen())") }
  }

  private nonisolated static let environment = "0b6f3a52-94c1-4d7e-8a10-5f2d6c7b8e90"
  private static let uuid = "3534bc83-1c17-4a1e-9118-601c2766d355"
  private static let t3 = T3CodeDesktop.App(pid: 900, bundle: "com.t3tools.t3code", place: URL(fileURLWithPath: "/made-up/T3 Code.app"))
  private static let other = T3CodeDesktop.App(pid: 901, bundle: "example.takes.links", place: URL(fileURLWithPath: "/made-up/Other.app"))

  /// macOS, as far as a press goes. It answers with every app it has, so the choice is Orbit's.
  @MainActor private final class Mac {
    var apps = [other, t3], accepts = true, comes = true
    var given: [(link: String, app: T3CodeDesktop.App)] = [], raised: [pid_t] = []
    var desktop: T3CodeDesktop {
      T3CodeDesktop(running: { [self] _ in apps },
                    give: { [self] link, app in given.append((link.absoluteString, app)); return accepts },
                    front: { [self] pid, _ in raised.append(pid); return comes })
    }
  }

  @MainActor private final class World {
    let mac = Mac(), server: OpenServer, adapter: T3CodeAdapter, hub: OrbitWorkspace
    var said: [PasteNotice] = []

    init(_ threads: [String], environment: String = T3CodeOpenAppProbe.environment, status: String = "running") async throws {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data(#"{"version":1,"pid":700,"port":3773,"origin":"http://127.0.0.1:3773","startedAt":"\#(Date().formatted(.iso8601))"}"#.utf8)
        .write(to: folder.appendingPathComponent("server-runtime.json"))
      let server = OpenServer(environment, threads.map { ($0, status) }), birth = UInt64((Date().timeIntervalSince1970 - 60) * 1_000_000)
      self.server = server
      let adapter = T3CodeAdapter(.init(folder: folder, process: { $0 == 700 ? .init(pid: 700, birth: birth) : nil }, web: server,
                                        tokens: OpenTokens(), desktop: mac.desktop)) {}
      self.adapter = adapter
      hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [adapter] }, usage: nil)
      hub.connect(defaults: UserDefaults(suiteName: "orbit-t3-open-" + UUID().uuidString)!)
      OrbitWorkspace.shared = hub
      hub.onOpenFailed = { [weak self] in self?.said.append($0) }
      hub.startDiscovery(pageOpen: { true }, paused: { false })
      let all = await until { self.hub.pollDiscovery(idle: false); return self.hub.data.sessions.count == threads.count }
      check("\(threads.count) threads, as many rows", all, hub.data.sessions.count)
    }

    /// The row of that thread, by the made-up model the server gave it.
    func row(_ thread: String) -> UUID? { hub.detected.first { $0.value.model?.value == "model of " + thread }?.key }
    /// Presses and waits until something came of it.
    func press(_ thread: String) async {
      guard let id = row(thread) else { return check("a row for \(thread)", false) }
      let before = (mac.raised.count, said.count)
      hub.returnToSource(id)
      _ = await until { self.mac.raised.count > before.0 || self.said.count > before.1 }
      try? await Task.sleep(for: .milliseconds(40))
    }
    func close() { hub.stopDiscovery() }
  }

  fileprivate static func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<600 {
      if done() { return true }
      try? await Task.sleep(for: .milliseconds(4))
    }
    return false
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    try await verifyLinks()
    verifyForms()
    try await verifyOdd()
    try await verifyFailures()
    try await verifyGone()
    try await verifyButtons()
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS Open thread gives one strict link to T3 Code alone, and says so when it can't")
  }

  // MARK: The link

  private static func verifyLinks() async throws {
    let made = [
      uuid: uuid,
      "mcp:" + uuid: "mcp%3A" + uuid,
      "thread:mcp:client%3Aab:key:0": "thread%3Amcp%3Aclient%253Aab%3Akey%3A0",
    ]
    let w = try await World(made.keys.sorted())
    for (thread, end) in made {
      check("the button names what it opens", w.row(thread).flatMap(w.hub.openTitle) == "Open thread")
      let asked = w.server.requests
      w.mac.given = []
      await w.press(thread)
      check("one link, to exactly that thread", w.mac.given.map(\.link) == ["t3code://threads/\(environment)/\(end)"], w.mac.given)
      check("to T3 Code, not to the other app that takes its links", w.mac.given.map(\.app) == [t3], w.mac.given)
      check("T3's server hears nothing of it", w.server.requests == asked)
    }
    check("T3 Code comes to the front each time, and nothing is said", w.mac.raised == [900, 900, 900] && w.said.isEmpty, (w.mac.raised, w.said))
    w.close()
  }

  private static func verifyForms() {
    func knows(_ thread: String, in place: String = environment) -> Bool { T3CodeDesktop.knows(environment: place, thread: thread) }
    let hash = String(repeating: "0f", count: 32)
    for good in [uuid, uuid.uppercased(), "mcp:" + uuid, "mcp:\(uuid):fork", "mcp:launch:" + hash, "thread:import:" + hash.prefix(32),
                 "thread:mcp:client%3Aab:key:12", "thread:delegated-task:command%3Amcp%3Ax"] {
      check("T3's own form is known", knows(good), good)
    }
    let odd = ["", ".", "..", "/", "a", "settings", "mcp", "mcp:", "mcp::a", "mcp:a:", "other:a", "MCP:a", "mcp:a/b", "mcp:../../settings", "mcp:a\\b",
               "mcp:a?prompt=go", "mcp:a#b", "mcp:a&b", "mcp:a b", "mcp:a\n", "\nmcp:a", "mcp:a\0", "mcp:%", "mcp:%2", "mcp:%zz", "mcp:%2f",
               "mcp:\u{E9}", "mcp:a\u{301}", "mcp:\u{202E}a", "mcp:\u{200B}a", "mcp:\u{FF11}", "thread:" + String(repeating: "a", count: 506),
               uuid + "?prompt=go", uuid + "/x", uuid + "\n", " " + uuid, "{\(uuid)}", String(uuid.dropLast()), uuid + "0",
               uuid.replacingOccurrences(of: "3", with: "\u{FF13}"), "t3code://threads/a/b", "https://example.com"]
    for thread in odd { check("refused as a thread", !knows(thread), thread.debugDescription) }
    for place in ["", ".", "..", "settings", "new", "pair", "app", "env-1", environment + "/x", environment + "?a", environment + "\n", environment + "%2F", "mcp:" + environment] {
      check("refused as an environment", !knows(uuid, in: place), place.debugDescription)
    }
  }

  private static func verifyOdd() async throws {
    let odd = ["../../settings/connections", uuid + "?prompt=go", "mcp:a/b"]
    let w = try await World(odd + [uuid])
    for thread in odd {
      w.said = []
      w.mac.raised = []
      await w.press(thread)
      check("an odd thread ID: no link at all", w.mac.given.isEmpty, w.mac.given)
      check("T3 Code comes as it is, and that is said", w.mac.raised == [900] && w.said.map(\.title) == ["Couldn’t open that thread."]
        && w.said.first?.detail == "T3 Code is in front instead.", (w.mac.raised, w.said))
    }
    await w.press(uuid)
    check("its neighbour still opens", w.mac.given.map(\.link) == ["t3code://threads/\(environment)/\(uuid)"], w.mac.given)
    w.close()

    let page = try await World([uuid], environment: "settings")
    await page.press(uuid)
    check("an environment that would be a page of T3's: no link, and it is said", page.mac.given.isEmpty && page.said.count == 1, page.mac.given)
    page.close()
  }

  // MARK: Failures

  private static func verifyFailures() async throws {
    let w = try await World([uuid])
    for apps in [[], [other]] {
      w.mac.apps = apps
      w.said = []
      await w.press(uuid)
      check("no T3 Code app: nobody gets the link or comes forward", w.mac.given.isEmpty && w.mac.raised.isEmpty, (w.mac.given, w.mac.raised))
      check("and that is said", w.said.map(\.title) == ["T3 Code has no window."] && w.said.first?.detail == "Open T3 Code, then try again.", w.said)
    }

    w.mac.apps = [other, t3]
    w.mac.accepts = false
    w.said = []
    await w.press(uuid)
    check("macOS refuses the link: that is said, with T3 Code in front", w.mac.given.count == 1 && w.mac.raised == [900]
      && w.said.map(\.title) == ["Couldn’t open that thread."], (w.mac.raised, w.said))
    w.mac.comes = false
    w.said = []
    await w.press(uuid)
    check("refused, and it stays behind too", await until { w.said == [.stayedBehind("T3 Code")] }, w.said)

    w.mac.accepts = true
    w.said = []
    w.mac.raised = []
    await w.press(uuid)
    check("it has the link and stays behind: a second try, then a notice", await until { w.said == [.stayedBehind("T3 Code")] } && w.mac.raised == [900, 900],
          (w.said, w.mac.raised))
    w.close()
  }

  private static func verifyGone() async throws {
    let w = try await World([uuid], status: "running")
    guard let id = w.row(uuid), let session = w.hub.detected[id] else { return check("a row to lose", false) }
    check("there while T3 lists it", await w.adapter.show(session) == .front && w.mac.given.count == 1)
    w.mac.given = []
    w.server.threads = []
    _ = await w.adapter.snapshot() // off the live list, then put away
    let left = await until { w.hub.pollDiscovery(idle: false); return w.hub.openTitle(id) == nil }
    check("a thread that T3 no longer has: no button", left, w.hub.openTitle(id) ?? "")
    w.hub.returnToSource(id)
    let shown = await w.adapter.show(session)
    check("nor a link for whoever still holds its row", shown == .missing && w.mac.given.isEmpty, (shown, w.mac.given))
    w.close()

    let off = try await World([uuid])
    guard let held = off.hub.detected.values.first else { return check("a row to hold", false) }
    await off.adapter.close()
    check("T3 Code switched off in Orbit: no link", await off.adapter.show(held) == .missing && off.mac.given.isEmpty)
    off.close()
  }

  // MARK: The button

  private static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
  private static func opener(_ view: NSView) -> StudyButton? {
    views(view).compactMap { $0 as? StudyButton }.first { $0.title == "Open thread" && !$0.isHiddenOrHasHiddenAncestor }
  }

  private static func verifyButtons() async throws {
    let w = try await World([uuid], status: "waiting")
    check("it needs you", w.row(uuid).flatMap { w.hub.detected[$0] }?.word == "Needs you")
    check("T3 gives no words, so there is no hint to put a button on", w.hub.desk.hints(w.hub).isEmpty)

    check("its page says where to look", w.row(uuid).flatMap { AgentWords($0, hub: w.hub) }?.detail == "Open its thread to see what it asks.")

    var pages: [(name: String, view: NSView)] = []
    for (look, palette) in [("light", StudyPalette.light), ("dark", .night)] {
      for width in [600.0, 800] {
        let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: width, height: 560))
        page.palette = palette
        page.show(agents: true)
        pages.append(("Library, \(look), \(Int(width))", page))
      }
    }
    for width in [380.0, 450] {
      let list = NotchSessionsPage()
      list.onDashboard = {}
      list.onReview = { w.hub.returnToSource($0) }
      list.frame = NSRect(x: 0, y: 0, width: width, height: list.height(for: width))
      list.refresh()
      pages.append(("notch list, \(Int(width))", list))
    }
    for width in [620.0, 760] {
      let full = AgentDashboard(hub: w.hub)
      full.frame = NSRect(x: 0, y: 0, width: width, height: full.height(for: width))
      full.refresh()
      pages.append(("notch page, \(Int(width))", full))
    }
    for (name, view) in pages {
      let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: view.frame.size), styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = view
      view.layoutSubtreeIfNeeded()
      guard let button = opener(view) else { check("\(name): Open thread", false, views(view).compactMap { ($0 as? StudyButton)?.title }); continue }
      check("\(name): VoiceOver says what it does", button.isAccessibilityElement() && button.accessibilityRole() == .button && button.accessibilityLabel() == "Open thread")
      let text = ceil(("Open thread" as NSString).size(withAttributes: [.font: NSFont.study(button.fontSize, button.fontWeight)]).width)
      let place = button.convert(button.bounds, to: view)
      check("\(name): its words fit, and it is on the page", button.bounds.width >= text + 8 && view.bounds.contains(place), (button.bounds, text, place))
      let near = views(view).compactMap { $0 as? StudyButton }.filter { $0 !== button && !$0.isHiddenOrHasHiddenAncestor && $0.convert($0.bounds, to: view).intersects(place) }
      check("\(name): on no other button", near.isEmpty, near.map(\.title))
      picture(view, name)

      w.mac.given = []
      check("\(name): the keyboard reaches it", window.makeFirstResponder(button) && window.firstResponder === button)
      if let full = view as? AgentDashboard { full.review = { w.hub.returnToSource($0) } }
      let link = "t3code://threads/\(environment)/\(uuid)"
      // AppKit gives Space to a button only in the key window, which none is here. This is what Space calls.
      button.performClick(nil)
      check("\(name): a press opens the thread", await until { w.mac.given.map(\.link) == [link] }, w.mac.given)
      let pressed = button.accessibilityPerformPress(), twice = await until { w.mac.given.map(\.link) == [link, link] }
      check("\(name): so does VoiceOver's", pressed && twice, w.mac.given)
    }
    w.close()
  }

  private static func picture(_ view: NSView, _ name: String) {
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    let file = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("open-\(name.replacingOccurrences(of: ", ", with: "-").replacingOccurrences(of: " ", with: "-")).png")
    try? rep.representation(using: .png, properties: [:])?.write(to: file)
    print("PICTURE \(file.path)")
  }
}

private struct OpenTokens: T3CodeTokens {
  func read(_ environment: String) throws -> T3CodeToken? { .init(value: "made-up", expires: Date().addingTimeInterval(86_400)) }
  func save(_ token: T3CodeToken, for environment: String) throws {}
  func remove(_ environment: String?) throws {}
}

/// T3's server with made-up threads: its ID, the two streams, and the list.
private final class OpenServer: T3CodeTransport, @unchecked Sendable {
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
