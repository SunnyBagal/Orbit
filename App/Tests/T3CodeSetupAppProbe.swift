import AppKit
import ClipCore
import KeyboardShortcuts
import os

/// T3 Code's switch in Settings, against a made-up server in this process. No T3, no Keychain, no
/// browser; the window is never ordered front.
@main
@MainActor
enum T3CodeSetupAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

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
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    await part("off") { try await verifyOff() }
    await part("sign-in") { try await verifySignIn() }
    await part("states") { try await verifyStates() }
    await part("turning off") { try await verifyTurningOff() }
    await part("page") { try await verifyPage() }
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS T3 Code's switch, its states and its way out")
  }

  // MARK: Fixtures

  @MainActor private final class Fixture {
    let server = T3SetupServer(), tokens = T3SetupTokens(), door = T3SetupDoor()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "orbit-t3-setup-\(UUID())"
    let defaults: UserDefaults
    let parts: T3CodeAdapter.Parts
    var pages: [URL] = []
    var answer: ((URL) -> Void)?
    private(set) var setup: T3CodeSetup!

    init(running: Bool = true, patience: Duration = .seconds(20)) throws {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      defaults = UserDefaults(suiteName: suite)!
      let server = server, door = door
      parts = .init(folder: folder, process: { server.process($0) }, web: server, tokens: tokens, door: { door }, patience: patience)
      if running { try write() }
      launch()
    }

    /// Orbit starts again with the same preferences.
    func launch() {
      setup = T3CodeSetup(defaults: defaults, parts: parts) { [weak self] in
        self?.pages.append($0)
        self?.answer?($0)
      }
    }

    func write(origin: String = "http://127.0.0.1:3773") throws {
      let started = Date().formatted(.iso8601)
      try Data(#"{"version":1,"pid":700,"port":3773,"origin":"\#(origin)","startedAt":"\#(started)"}"#.utf8)
        .write(to: folder.appendingPathComponent("server-runtime.json"))
    }

    func says(_ text: String) async -> Bool { await until { self.setup.note?.text.contains(text) == true } }
    func end() { defaults.removePersistentDomain(forName: suite) }
  }

  private static func until(_ done: () async -> Bool) async -> Bool {
    for _ in 0..<1_500 {
      if await done() { return true }
      try? await Task.sleep(for: .milliseconds(2))
    }
    return false
  }

  // MARK: Cases

  private static func verifyOff() async throws {
    let test = try Fixture()
    defer { test.end() }
    var changes = 0
    test.setup.onChange = { changes += 1 }
    test.setup.refresh()
    try await Task.sleep(for: .milliseconds(40))
    check("off by default, with no adapter", !test.setup.isOn && test.setup.adapter == nil && test.setup.note == nil)
    check("and nothing asked, read or opened", test.server.paths.isEmpty && test.tokens.reads == 0 && test.pages.isEmpty)
    test.setup.isOn = true
    check("on makes one adapter at once", test.setup.adapter != nil && changes == 1)
    check("not signed in", await test.says("Not signed in"))
    check("still no page and no sign-in", test.pages.isEmpty && test.server.paths == ["/.well-known/t3/environment"])
    check("a sign-in is offered", test.setup.note?.action == .signIn)
    let first = test.setup.adapter
    test.setup.isOn = true
    check("on twice is the same adapter", test.setup.adapter === first && changes == 1)
    test.launch()
    check("it stays on after a restart", test.setup.isOn && test.setup.adapter != nil)
    let words = T3CodeSetup.explanation.joined(separator: " ")
    check("the explanation says it all", ["Read only", "could read all your T3 Code conversations", "working, waiting or done",
                                          "agent and model", "keychain", "isn’t made by T3"].allSatisfy(words.contains))
  }

  private static func verifySignIn() async throws {
    let test = try Fixture()
    defer { test.end() }
    test.setup.isOn = true
    _ = await test.says("Not signed in")
    test.setup.act(.signIn)
    check("waiting for the browser", test.setup.note?.text.contains("Finish in your browser") == true)
    check("one page", await until { test.pages.count == 1 })
    test.setup.act(.signIn)
    test.setup.refresh()
    try await Task.sleep(for: .milliseconds(40))
    check("a second press opens no other", test.pages.count == 1 && test.setup.note?.action == .stop)
    var wakes = 0
    test.setup.onWake = { wakes += 1 }
    test.door.approve(test.pages[0])
    check("signed in", await test.says("Signed in, Read only"))
    check("with nothing left to press", test.setup.note?.action == nil && test.tokens.count == 1)
    _ = await until { test.server.streams == 2 }
    test.server.ask()
    check("a waiting thread reaches onWake", await until { wakes == 1 })

  }

  private static func verifyStates() async throws {
    // Each: what T3 does, what Settings then says, and what it offers.
    var test = try Fixture(running: false)
    test.setup.isOn = true
    check("not running", await test.says("isn’t running") && test.setup.note?.action == .check)
    try test.write()
    test.setup.act(.check)
    check("then found", await test.says("Not signed in"))
    test.end()

    test = try Fixture()
    try test.write(origin: "http://10.0.0.2:3773")
    test.setup.isOn = true
    check("on another computer", await test.says("another computer") && test.setup.note?.action == .check && test.server.paths.isEmpty)
    test.end()

    test = try Fixture()
    test.server.silent = true
    test.setup.isOn = true
    check("no answer", await test.says("can’t reach T3 Code"))
    test.end()

    test = try Fixture()
    try test.tokens.save(.init(value: "granted-1", expires: .distantFuture), for: "env-1")
    test.server.valid = false
    test.setup.isOn = true
    check("sign in again", await test.says("sign-in has ended") && test.setup.note?.action == .signInAgain)
    test.end()

    test = try Fixture()
    try test.tokens.save(.init(value: "granted-1", expires: .distantFuture), for: "env-1")
    test.server.events = "[]"
    test.setup.isOn = true
    check("needs an update", await test.says("too old") && test.setup.note?.action == .check)
    test.end()

    test = try Fixture()
    test.server.registerStatus = 404
    test.setup.isOn = true
    _ = await test.says("Not signed in")
    test.setup.act(.signIn)
    check("too old to sign in", await test.says("too old") && test.pages.isEmpty)
    test.end()

    test = try Fixture()
    test.setup.isOn = true
    _ = await test.says("Not signed in")
    test.answer = { [door = test.door] in door.deny($0) }
    test.setup.act(.signIn)
    check("denied", await test.says("You said no") && test.setup.note?.action == .signIn && test.tokens.count == 0)

    test.answer = { [door = test.door] in door.approve($0) }
    test.server.scope = "orchestration:read orchestration:operate"
    test.setup.act(.signIn)
    check("too much access", await test.says("so Soltro gave it back") && test.server.revoked == 1 && test.tokens.count == 0)
    test.server.revokeStatus = 500
    test.setup.act(.signIn)
    check("too much, and T3 didn't take it back", await test.says("T3 Code still lists it") && test.tokens.count == 0)

    test.server.scope = T3CodeSignIn.scope
    test.server.grantStatus = 400
    test.setup.act(.signIn)
    check("failed, not too old", await test.says("didn’t work") && test.setup.note?.action == .signIn)
    test.server.grantStatus = 200
    test.setup.act(.signIn)
    check("and the next try works", await test.says("Signed in, Read only"))
    test.end()

    test = try Fixture(patience: .milliseconds(40))
    test.setup.isOn = true
    _ = await test.says("Not signed in")
    test.setup.act(.signIn)
    check("timed out", await test.says("took too long") && test.setup.note?.action == .signIn)
    test.end()

    test = try Fixture()
    test.setup.isOn = true
    _ = await test.says("Not signed in")
    test.setup.act(.signIn)
    _ = await until { test.pages.count == 1 }
    test.setup.act(.stop)
    check("cancelled is no error", await test.says("Not signed in") && test.door.closed)
    test.end()
  }

  private static func verifyTurningOff() async throws {
    var test = try Fixture()
    try test.tokens.save(.init(value: "granted-1", expires: .distantFuture), for: "env-1")
    test.setup.isOn = true
    _ = await test.says("Signed in, Read only")
    _ = await until { test.server.streams == 2 }
    var changes = 0
    test.setup.onChange = { changes += 1 }
    let old = test.setup.adapter
    test.setup.isOn = false
    check("off drops the adapter at once", test.setup.adapter == nil && changes == 1)
    check("and says so", await test.says("No key is left") && test.setup.note?.action == nil)
    check("the token is gone, here and in T3", test.tokens.count == 0 && test.server.revoked == 1)
    check("both streams ended", await until { test.server.streams == 0 })
    let asked = test.server.paths.count
    _ = await old?.changes()
    check("the old adapter is closed", test.server.paths.count == asked)
    test.launch()
    check("a restart has nothing to say", !test.setup.isOn && test.setup.note == nil && test.setup.adapter == nil)
    test.end()

    // T3 is stopped, or doesn't answer: the key goes, but T3 still lists Orbit.
    for stopped in [true, false] {
      test = try Fixture()
      try test.tokens.save(.init(value: "granted-1", expires: .distantFuture), for: "env-1")
      test.setup.isOn = true
      _ = await test.says("Signed in, Read only")
      if stopped {
        try Data().write(to: test.folder.appendingPathComponent("server-runtime.json"))
        test.launch() // so nothing is known from before
      } else { test.server.silent = true }
      test.setup.isOn = false
      check("T3 still lists Orbit, stopped \(stopped)", await test.says("up to 30 days") && test.setup.note?.text.contains("Sharing & access") == true)
      check("and the key is gone, stopped \(stopped)", test.tokens.count == 0 && test.server.revoked == 0)
      test.end()
    }
    test = try Fixture(running: false)
    test.setup.isOn = true
    _ = await test.says("isn’t running")
    test.setup.isOn = false
    check("never signed in, so T3 lists nothing", await test.says("No key is left") && test.setup.note?.text.contains("30 days") == false)
    test.end()

    // The Keychain keeps the key.
    test = try Fixture()
    try test.tokens.save(.init(value: "granted-1", expires: .distantFuture), for: "env-1")
    test.setup.isOn = true
    _ = await test.says("Signed in, Read only")
    test.tokens.stuck = true
    test.setup.isOn = false
    check("a key that stays is said", await test.says("couldn’t remove its key") && test.setup.note?.action == .removeKey)
    test.launch()
    check("also after a restart", test.setup.note?.action == .removeKey && test.setup.adapter == nil)
    test.tokens.stuck = false
    test.setup.act(.removeKey)
    check("trying again removes it", await test.says("No key is left") && test.tokens.count == 0 && !test.setup.isOn)
    test.end()

    // Off while the browser is open, and the approval comes late.
    test = try Fixture()
    test.setup.isOn = true
    _ = await test.says("Not signed in")
    test.setup.act(.signIn)
    _ = await until { test.pages.count == 1 }
    test.setup.isOn = false
    check("off ends the sign-in", await test.says("No key is left") && test.door.closed)
    test.door.approve(test.pages[0])
    try await Task.sleep(for: .milliseconds(40))
    check("a late approval leaves nothing", test.tokens.count == 0 && !test.server.paths.contains("/oauth/mcp/token"))
    test.end()

    // Off while T3 is handing over the key.
    test = try Fixture()
    test.setup.isOn = true
    _ = await test.says("Not signed in")
    test.answer = { [door = test.door] in door.approve($0) }
    let setup = test.setup!
    test.server.beforeGrant = { await MainActor.run { setup.isOn = false } }
    test.setup.act(.signIn)
    _ = await test.says("No key is left")
    check("a key granted too late goes back", await until { test.server.revoked == 1 } && test.tokens.count == 0)
    test.end()

    // Off and on again at once.
    test = try Fixture()
    try test.tokens.save(.init(value: "granted-1", expires: .distantFuture), for: "env-1")
    test.setup.isOn = true
    _ = await test.says("Signed in, Read only")
    test.setup.isOn = false
    test.setup.isOn = true
    check("off and on starts afresh", await test.says("Not signed in") && test.setup.adapter != nil && test.tokens.count == 0)
    test.end()
  }

  private static func verifyPage() async throws {
    let test = try Fixture()
    defer { test.end() }
    let name = KeyboardShortcuts.Name(test.suite)
    defer { KeyboardShortcuts.reset(name) }
    OrbitSettingsViewController.lastSelectedTab = .general
    let page = OrbitSettingsViewController(settings: AppSettings(defaults: test.defaults, shortcutName: name),
                                           onRevealFolder: { _ in }, t3Code: test.setup)
    let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 1_300), styleMask: [.borderless],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = page
    window.setContentSize(NSSize(width: 640, height: 1_300))
    window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
    defer { window.contentViewController = nil }
    page.view.layoutSubtreeIfNeeded()

    func all<V: NSView>(_ type: V.Type, in root: NSView) -> [V] {
      root.subviews.flatMap { (($0 as? V).map { [$0] } ?? []) + all(type, in: $0) }
    }
    func toggle() -> NSSwitch? { all(NSSwitch.self, in: page.view).first { $0.accessibilityLabel() == "Show T3 Code threads" } }
    func card() -> NSView? { toggle()?.superview?.superview }
    func text() -> String { card().map { all(NSTextField.self, in: $0).map(\.stringValue).joined(separator: "\n") } ?? "" }
    func press(_ title: String) {
      card().flatMap { all(OrbitPillButton.self, in: $0).first { $0.accessibilityLabel() == "T3 Code: " + title } }.map { _ = $0.accessibilityPerformPress() }
    }
    check("the switch is there, and off", toggle()?.state == .off && !text().contains("Read only"))
    check("in the card with the running agents", text().contains("Show running agents automatically"))

    toggle()?.performClick(nil)
    check("switching on explains first", T3CodeSetup.explanation.allSatisfy(text().contains) && test.pages.isEmpty)
    check("then offers the sign-in", await until { text().contains("Not signed in") } && test.pages.isEmpty)

    // Typing in another row survives what T3 does meanwhile.
    let field = all(NSTextField.self, in: page.view).first { $0.accessibilityLabel() == "Hover dwell (ms)" }
    window.makeFirstResponder(field)
    field?.currentEditor()?.string = "123"
    press("Sign In…")
    check("the button opens the page once", await until { test.pages.count == 1 } && text().contains("Finish in your browser"))
    test.door.approve(test.pages.first ?? URL(string: "http://127.0.0.1:1")!)
    check("and the row follows", await until { text().contains("Signed in, Read only") })
    check("a number being typed stays", field?.window != nil && field?.currentEditor()?.string == "123")
    window.makeFirstResponder(nil)

    for (design, look) in [(LibraryDesign.graphite, "dark"), (.paper, "light")] {
      LibraryTheme.select(design, persist: false)
      page.refresh()
      page.view.layoutSubtreeIfNeeded()
      if let rep = page.view.bitmapImageRepForCachingDisplay(in: page.view.bounds) {
        page.view.cacheDisplay(in: page.view.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?
          .write(to: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("t3code-setup-\(look).png"))
      }
    }

    // Every note at every width: nothing clipped, nothing over the next row.
    for width in [334, 540, 640, 820] as [CGFloat] {
      window.setContentSize(NSSize(width: width, height: 1_300))
      page.view.setFrameSize(NSSize(width: width, height: 1_300))
      page.view.layoutSubtreeIfNeeded()
      page.refresh()
      guard let card = card() else { check("no card at \(width)", false); continue }
      let rows = card.subviews.sorted { $0.frame.minY < $1.frame.minY }
      check("rows apart at \(Int(width))", zip(rows, rows.dropFirst()).allSatisfy { $0.frame.maxY <= $1.frame.minY + 0.5 })
      check("inside the card at \(Int(width))", rows.allSatisfy { row in
        row.frame.maxY <= card.bounds.maxY && row.subviews.allSatisfy { $0.frame.maxX <= row.bounds.maxX + 0.5 && $0.frame.maxY <= row.bounds.maxY + 1 }
      })
      check("no picture at \(Int(width))", all(NSImageView.self, in: card).allSatisfy { $0.image == nil })
    }

    test.tokens.stuck = true
    toggle()?.performClick(nil)
    check("switching off says the key stayed", await until { text().contains("couldn’t remove its key") } && !text().contains(T3CodeSetup.explanation[0]))
    test.tokens.stuck = false
    press("Try Again")
    check("and that it's gone after another try", await until { text().contains("No key is left") } && test.tokens.count == 0)
    check("the window never showed", !window.isVisible)
  }
}

// MARK: Stand-ins

private final class T3SetupTokens: T3CodeTokens, Sendable {
  private struct State { var kept: [String: T3CodeToken] = [:], stuck = false, reads = 0 }
  private let state = OSAllocatedUnfairLock(initialState: State())
  var stuck: Bool { get { state.withLock { $0.stuck } } set { state.withLock { $0.stuck = newValue } } }
  var count: Int { state.withLock { $0.kept.count } }
  var reads: Int { state.withLock { $0.reads } }
  func read(_ environment: String) throws -> T3CodeToken? { state.withLock { $0.reads += 1; return $0.kept[environment] } }
  func save(_ token: T3CodeToken, for environment: String) throws { state.withLock { $0.kept[environment] = token } }
  func remove(_ environment: String?) throws {
    try state.withLock {
      if $0.stuck { throw CocoaError(.userCancelled) }
      if let environment { $0.kept[environment] = nil } else { $0.kept = [:] }
    }
  }
}

private final class T3SetupDoor: T3CodeDoor, Sendable {
  private struct State { var answer: (@Sendable (String) -> String?)?, closed = false }
  private let state = OSAllocatedUnfairLock(initialState: State())
  var closed: Bool { state.withLock { $0.closed } }
  func open(_ answer: @escaping @Sendable (String) -> String?) async throws -> UInt16 {
    state.withLock { $0 = State(answer: answer) }
    return 50_123
  }
  func close() { state.withLock { $0.closed = true } }

  func approve(_ page: URL) { visit(page, "code=code-1") }
  func deny(_ page: URL) { visit(page, "error=access_denied") }
  private func visit(_ page: URL, _ end: String) {
    let state = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
    _ = self.state.withLock { $0.answer }?("GET /callback?\(end)&state=\(state)&iss=http%3A%2F%2F127.0.0.1%3A3773 HTTP/1.1")
  }
}

private final class T3SetupServer: T3CodeTransport, @unchecked Sendable {
  private let lock = NSRecursiveLock()
  private func safe<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

  // Set between calls only.
  var valid = true, silent = false, scope = T3CodeSignIn.scope
  var registerStatus = 201, grantStatus = 200, revokeStatus = 200
  var events = #"[{"name":"thread.needs_input"},{"name":"thread.input_resolved"}]"#
  var beforeGrant: (@Sendable () async -> Void)?

  private var log: [String] = [], given = 0
  private var live: [String: AsyncThrowingStream<Data, any Error>.Continuation] = [:]
  private let birth = UInt64((Date().timeIntervalSince1970 - 60) * 1_000_000)
  var paths: [String] { safe { log } }
  var revoked: Int { safe { given } }
  var streams: Int { safe { live.count } }
  func process(_ pid: pid_t) -> AgentProcess.ID? { pid == 700 ? .init(pid: pid, birth: birth) : nil }

  func ask() {
    let event = #"{"method":"notifications/events/event","params":{"data":{"type":"thread.needs_input","threadId":"a","requestId":"q"}}}"#
    _ = safe { live["thread.needs_input"] }?.yield(Data("data: \(event)\n\n".utf8))
  }
  func breakStreams() {
    let ending = safe { defer { live = [:] }; return Array(live.values) }
    ending.forEach { $0.finish(throwing: URLError(.networkConnectionLost)) }
  }

  func open(_ request: URLRequest, stream: Bool) async throws -> T3CodeReply {
    let path = request.url!.path
    safe { log.append(path) }
    if silent { throw URLError(.cannotConnectToHost) }
    switch path {
    case "/.well-known/t3/environment": return reply(#"{"environmentId":"env-1"}"#)
    case "/oauth/mcp/register": return reply(#"{"client_id":"client.1"}"#, registerStatus)
    case "/oauth/mcp/token":
      await beforeGrant?()
      return reply(#"{"access_token":"granted-1","token_type":"Bearer","expires_in":2592000,"scope":"\#(scope)"}"#, grantStatus)
    case "/oauth/mcp/revoke":
      if revokeStatus == 200 { safe { given += 1 } }
      return reply("", revokeStatus)
    default: break
    }
    guard valid, request.value(forHTTPHeaderField: "Authorization") == "Bearer granted-1" else { return reply("{}", 401) }
    switch request.value(forHTTPHeaderField: "Mcp-Method") {
    case "events/list": return reply(#"{"result":{"events":\#(events)}}"#)
    case "events/stream":
      let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
      let name = (body["params"] as! [String: Any])["name"] as! String
      let (stream, feed) = AsyncThrowingStream<Data, any Error>.makeStream()
      safe { live[name] = feed }
      feed.onTermination = { [self] _ in safe { live[name] = nil } }
      return T3CodeReply(status: 200, body: stream)
    default: return reply(#"{"result":{"structuredContent":{"threads":[],"nextCursor":null,"total":0}}}"#)
    }
  }

  private func reply(_ json: String, _ status: Int = 200) -> T3CodeReply {
    T3CodeReply(status: status, body: AsyncThrowingStream { $0.yield(Data(json.utf8)); $0.finish() })
  }
}
