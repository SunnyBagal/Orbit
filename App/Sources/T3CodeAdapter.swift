import CryptoKit
import Foundation

/// T3 Code's threads, through its own MCP endpoint with a "Read only" sign-in.
///
/// It has no timer. Two event streams say when a thread needs an answer or got one; everything else,
/// reconnecting included, happens inside `changes()`, on a wake Orbit already has. It asks T3 for the
/// thread list only, never for a thread's messages, and can't approve anything.
/// Whoever makes one must call `close()`, which ends both streams for good.
actor T3CodeAdapter: AgentAdapter, AgentJumping, AgentWindowed {
  enum Status: Equatable, Sendable {
    case notRunning, unreachable, connected
    case remote // T3 listens on an address other than this Mac's own
    case needsUpdate // older than 0.1.12
    case signIn, signInAgain
  }

  /// What a probe replaces.
  struct Parts: Sendable {
    var folder = T3CodeServer.folder
    var process: T3CodeServer.Process = T3CodeServer.live
    var web: any T3CodeTransport = T3CodeWeb() // looks who holds the port before each request
    var tokens: any T3CodeTokens = T3CodeKeychain()
    var door: @Sendable () -> any T3CodeDoor = { T3CodeLoopback() }
    var now: @Sendable () -> Date = { Date() }
    var patience = Duration.seconds(300) // for Sunny to finish in the browser
    var desktop = T3CodeDesktop()
  }

  private struct Row {
    let thread: String, provider: String, key: NativeKey
    var state: Fact<AgentSession.State>?
    var started: Fact<Date>?, ended: Fact<Date>?
    var model: Fact<String>?
    var open: Set<String> = [] // questions known by their own ID
    var touched = 0 // the event count when an event last changed it
    var away = false // nobody vouches for it now, so Orbit shows no row
  }

  nonisolated let source = AgentSource.t3code
  private(set) var status = Status.notRunning
  private let parts: Parts
  /// Called once when a thread starts or stops waiting. The owner then calls `changes()`.
  private let wake: @Sendable () -> Void

  private var server: T3CodeServer?
  private var environment: String? // set only while this very server is known to be the right one
  private var lastEnvironment: String? // the one the rows belong to
  private var token: T3CodeToken?
  private var streams: [String: Task<Void, Never>] = [:]
  private var generation = 0 // a reply or event from an older one is dropped
  private var rows: [String: Row] = [:]
  private var outbox: [AgentReport] = []
  private var answered: [String] = [] // the last questions answered, in case the two streams cross
  private var events = 0
  private var woke = false
  private var swept = false // a sweep asks this one, so it keeps its connection until it's closed
  private var busy = false, signingIn = false, closed = false
  private var visits: AsyncStream<T3CodeSignIn.Visit?>.Continuation? // open while Sunny is in the browser
  private var stale = true // the list must be read, whatever its time
  private var whole = false // the last list was complete
  private var listed = Date.distantPast, settled = Date.distantPast, connected = Date.distantPast
  private var failures = 0, retry = Date.distantPast
  private var doubt: Date? // when T3 stopped saying how the rows stand
  private static let grace: TimeInterval = 30 // the longest a row may stay after that
  private var wasRefused = false
  private(set) var gaveBack = false // whether T3 heard of the last sign-out

  init(_ parts: Parts = Parts(), wake: @escaping @Sendable () -> Void) {
    self.parts = parts
    self.wake = wake
  }

  // MARK: What Orbit asks

  func snapshot() async -> [AgentReport]? {
    swept = true
    stale = true
    whole = false
    await sync()
    if whole { return rows.values.filter { $0.ended == nil && !$0.away && ($0.state != nil || $0.started != nil) }.map(report) }
    return status == .notRunning && server == nil && !closed ? [] : nil
  }

  func changes() async -> [AgentReport] {
    swept = true
    // Before anything is read, so an event that comes meanwhile wakes Orbit again and isn't missed.
    woke = false
    // An event already says what changed, so it needs no request.
    if outbox.isEmpty || stale { await sync() }
    defer { outbox = [] }
    return outbox
  }

  /// For Settings: how things stand now. Leaves what `changes()` has to tell for whoever asks for it.
  func check() async -> Status {
    await sync()
    passOn()
    return status
  }

  /// After a look while agents are off. Keeps the status and nothing else: what it found would be old
  /// by the first sweep. While another look still runs, that one hangs up.
  func hangUp() {
    guard !swept, !busy, !closed else { return }
    disconnect()
    rows = [:]
    outbox = []
    doubt = nil
    settled = .distantPast
  }

  /// Opens exactly this thread in T3's desktop app. Never log it: it names the thread.
  func link(for key: NativeKey) -> URL? {
    guard let environment = lastEnvironment, let row = rows.values.first(where: { $0.key == key }) else { return nil }
    let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    guard let place = environment.addingPercentEncoding(withAllowedCharacters: plain),
          let thread = row.thread.addingPercentEncoding(withAllowedCharacters: plain) else { return nil }
    return URL(string: "t3code://threads/\(place)/\(thread)")
  }

  /// Shows the thread in T3 Code's app. False when it couldn't, or when the app didn't come to the front.
  func open(_ session: AgentSession) async -> Bool { await show(session) == .front }

  /// Asks T3's server nothing. `front` says that the app has the link: T3 itself doesn't tell whether it still had the thread.
  func show(_ session: AgentSession) async -> AgentShown {
    guard !closed, let key = session.key, let environment = lastEnvironment,
          let row = rows.values.first(where: { $0.key == key && $0.ended == nil && !$0.away }),
          T3CodeDesktop.knows(environment: environment, thread: row.thread), let link = link(for: key) else { return .missing }
    let desktop = parts.desktop
    guard let app = await desktop.app(), !Task.isCancelled, await desktop.give(link, app), !Task.isCancelled else { return .missing }
    return await desktop.front(app.pid, false) ? .front : .behind
  }

  func bringForward() async -> Bool { await raise(again: false) }
  func nudge() async -> Bool { await raise(again: true) }
  func hasWindow() async -> Bool { await parts.desktop.app() != nil }

  private func raise(again: Bool) async -> Bool {
    guard let app = await parts.desktop.app(), !Task.isCancelled else { return false }
    return await parts.desktop.front(app.pid, again)
  }

  /// Ends both streams. Nothing is asked or reported after it.
  func close() async {
    closed = true
    stopSignIn()
    disconnect()
    status = .notRunning
    outbox = []
  }

  // MARK: Signing in and out

  /// `show` opens the page in the browser, where Read only is picked. Nothing else may start this.
  func signIn(show: @Sendable (URL) async -> Void) async -> T3CodeSignIn.Outcome {
    guard !signingIn, !closed else { return .failed }
    signingIn = true
    defer { signingIn = false }
    guard case .running(let found) = T3CodeServer.find(in: parts.folder, process: parts.process) else { return .notRunning }
    let door = parts.door()
    defer { door.close() }
    do {
      let place = try await identify(found)
      let flow = T3CodeSignIn(origin: found.origin)
      let (visits, visit) = AsyncStream.makeStream(of: T3CodeSignIn.Visit?.self, bufferingPolicy: .bufferingOldest(1))
      self.visits = visit
      defer { self.visits = nil }
      let port = try await door.open { line in
        guard let end = flow.visit(line) else { return nil }
        visit.yield(end)
        return end == .denied ? "Soltro wasn't connected. You can close this page." : "Back to Soltro. You can close this page."
      }
      let back = "http://127.0.0.1:\(port)/callback"
      let registered: Data
      do { registered = try await parts.web.read(flow.register(back), limit: 65_536, from: found) }
      catch T3CodeFailure.outdated { return .needsUpdate }
      let client = try JSONDecoder().decode(T3CodeSignIn.Client.self, from: registered)
      guard let page = flow.page(client: client.client_id, back: back) else { return .failed }
      await show(page)
      let patience = parts.patience
      let limit = Task { try await Task.sleep(for: patience); visit.yield(nil) }
      defer { limit.cancel() }
      var end: T3CodeSignIn.Visit?
      for await first in visits { end = first; break }
      guard let end else { return Task.isCancelled ? .failed : .timedOut }
      guard case .code(let code) = end else { return .denied }
      // The browser can take minutes. The code goes only to the server that was asked.
      guard try await identify(found) == place else { return .failed }
      let grant = try JSONDecoder().decode(T3CodeSignIn.Grant.self, from: await parts.web.read(flow.post("/oauth/mcp/token", [
        "grant_type": "authorization_code", "code": code, "redirect_uri": back, "client_id": client.client_id,
        "code_verifier": flow.verifier, "resource": found.origin + "/mcp"
      ]), limit: 65_536, from: found))
      guard grant.usable else { return .failed }
      let new = T3CodeToken(value: grant.access_token, expires: parts.now().addingTimeInterval(min(grant.expires_in, 30 * 86_400)))
      guard grant.scope == T3CodeSignIn.scope, !closed else {
        let back = await revoke(new, at: flow, found)
        return closed ? .failed : back ? .tooMuch : .tooMuchLeft
      }
      do { try parts.tokens.save(new, for: place) } catch {
        await revoke(new, at: flow, found)
        return .failed
      }
      disconnect()
      status = .notRunning
      wasRefused = false
      failures = 0
      retry = .distantPast
      return .done
    } catch { return .failed }
  }

  /// Ends the wait for the browser, and with it the listener.
  func stopSignIn() { visits?.yield(nil) }

  /// Gives the sign-in back to T3 if it's running, then forgets it either way. False if the Keychain kept it.
  func signOut() async -> Bool {
    gaveBack = false
    if case .running(let found) = T3CodeServer.find(in: parts.folder, process: parts.process),
       let place = try? await identify(found), let old = try? parts.tokens.read(place) {
      gaveBack = await revoke(old, at: T3CodeSignIn(origin: found.origin), found)
    }
    disconnect()
    withdraw()
    wasRefused = false
    status = .signIn
    return (try? parts.tokens.remove(nil)) != nil
  }

  /// False if T3 didn't get it, so it stays good there.
  @discardableResult
  private func revoke(_ old: T3CodeToken, at flow: T3CodeSignIn, _ found: T3CodeServer) async -> Bool {
    guard let request = try? flow.post("/oauth/mcp/revoke", ["token": old.value]) else { return false }
    return (try? await parts.web.read(request, limit: 65_536, from: found)) != nil
  }

  // MARK: The connection

  /// The server's own ID, asked without the token, and only good if the same server still runs after it.
  private func identify(_ found: T3CodeServer) async throws -> String {
    // Whatever a server that isn't T3 answers, it says nothing about the sign-in.
    guard let data = try? await parts.web.read(T3CodeWire.request(found.origin, "/.well-known/t3/environment"), limit: 65_536, from: found)
    else { throw T3CodeFailure.unreachable }
    let place = try JSONDecoder().decode(T3CodeWire.Environment.self, from: data).environmentId
    guard (1...200).contains(place.utf8.count),
          T3CodeServer.find(in: parts.folder, process: parts.process) == .running(found) else { throw T3CodeFailure.unreachable }
    return place
  }

  /// One pass. Never two at once: T3 answers only two such reads at a time, for everyone.
  private func sync() async {
    guard !busy, !closed else { return }
    busy = true
    defer { busy = false }
    switch T3CodeServer.find(in: parts.folder, process: parts.process) {
    case .running(let found):
      if found != server {
        leave()
        server = found
        failures = 0
        retry = .distantPast
      }
      await sync(with: found)
    case .remote:
      leave()
      status = .remote
    case .gone:
      // A file removed while its server still lives isn't an end yet.
      if let server, parts.process(server.process.pid) == server.process { return wait() }
      leave()
    case .unreadable: wait()
    }
  }

  /// Nothing says any more where T3 serves, so its last words hold only for a while.
  private func wait() {
    guard server != nil else { return }
    stale = true // the list is read as soon as the file is back
    let time = parts.now()
    if doubt == nil { doubt = time }
    guard overdue(time) else { return }
    disconnect()
    withdraw()
    status = .unreachable
  }

  private func overdue(_ time: Date) -> Bool { doubt.map { time.timeIntervalSince($0) >= Self.grace } ?? false }

  private func sync(with found: T3CodeServer) async {
    let time = parts.now()
    if let token, token.expires <= time { return refuse() }
    // These wait for Sunny or for another server, never for a retry.
    guard ![.signIn, .signInAgain, .needsUpdate].contains(status) else { return }
    guard time >= retry else {
      if overdue(time) { withdraw() }
      return
    }
    // A T3 that takes a request and says nothing holds the rows no longer than one that's gone.
    let left = Self.grace - (doubt.map { time.timeIntervalSince($0) } ?? 0)
    let mine = generation
    let pass = Task { await ask(found, time, mine) }
    let limit = Task { try await Task.sleep(for: .seconds(max(1, left))); pass.cancel() }
    await pass.value
    limit.cancel()
  }

  private func ask(_ found: T3CodeServer, _ time: Date, _ mine: Int) async {
    guard mine == generation, !closed else { return } // closed or signed out before this began
    do {
      if environment == nil {
        let place = try await identify(found)
        try same(mine)
        // Another environment's threads aren't these.
        if let lastEnvironment, lastEnvironment != place {
          for id in rows.keys { end(id, at: time) }
          rows = [:]
        }
        environment = place
        lastEnvironment = place
      }
      guard let environment else { return }
      if token == nil {
        guard let saved = try parts.tokens.read(environment) else {
          status = wasRefused ? .signInAgain : .signIn
          return withdraw()
        }
        token = saved
        if saved.expires <= time { return refuse() }
      }
      guard let token else { return }
      if streams.isEmpty {
        try await greet(found, token)
        try same(mine)
        connected = time
        stale = true
        for name in [T3CodeWire.needsInput, T3CodeWire.inputResolved] { listen(name, found, token) }
      }
      try await list(found, token, time)
      try same(mine)
      status = .connected
      // Only a connection that held for a minute clears the back-off.
      if time.timeIntervalSince(connected) >= 60 { failures = 0 }
    } catch {
      guard mine == generation else { return }
      fail(error, since: time)
    }
  }

  private func same(_ mine: Int) throws {
    guard mine == generation, !closed else { throw CancellationError() }
  }

  /// T3 must offer both events by stream, or it's too old.
  private func greet(_ found: T3CodeServer, _ token: T3CodeToken) async throws {
    let data = try await parts.web.read(T3CodeWire.call(found.origin, token: token.value, method: "events/list"), limit: 1_048_576, from: found)
    let reply = try JSONDecoder().decode(T3CodeWire.Message<T3CodeWire.Events>.self, from: data)
    try T3CodeWire.check(reply.error)
    guard let kinds = reply.result?.events else { throw T3CodeFailure.unreachable }
    for name in [T3CodeWire.needsInput, T3CodeWire.inputResolved] {
      guard kinds.contains(where: { $0.name == name && $0.delivery?.contains("push") != false }) else { throw T3CodeFailure.outdated }
    }
  }

  /// `since` is when the pass began that got no answer.
  private func fail(_ error: any Error, since: Date) {
    switch error as? T3CodeFailure {
    case .refused: refuse()
    case .outdated:
      disconnect()
      withdraw()
      status = .needsUpdate
    default:
      // The server is asked who it is again before it gets the token again.
      disconnect()
      status = .unreachable
      failures += 1
      let time = parts.now(), again = doubt != nil
      retry = time.addingTimeInterval(min(300, 5 * pow(2, Double(min(failures, 7) - 1))))
      if !again { doubt = since }
      // The rows may stay through one retry, and this was it.
      if again || overdue(time) { withdraw() }
    }
  }

  /// The 30 days are over, or T3 said no. The token is no use to anyone now.
  private func refuse() {
    if let environment { try? parts.tokens.remove(environment) }
    disconnect()
    withdraw()
    wasRefused = true
    status = .signInAgain
  }

  /// Takes back what was said of each live thread, which isn't an end. The rows wait here for T3's next list.
  private func withdraw() {
    doubt = nil
    settled = .distantPast // some may be put away meanwhile
    for id in rows.keys where rows[id]?.ended == nil && rows[id]?.away == false { takeBack(id) }
  }

  private func takeBack(_ id: String) {
    rows[id]?.away = true
    rows[id]?.open = []
    put(id)
  }

  /// A row that goes is news, whoever noticed it.
  private func passOn() { if outbox.contains(where: \.withdrawn) { tell() } }

  /// Drops the connection. The rows stay as last seen.
  private func disconnect() {
    generation += 1
    streams.values.forEach { $0.cancel() }
    streams = [:]
    environment = nil
    token = nil
    stale = true
  }

  /// The server's process is gone, and its agents with it.
  private func leave() {
    disconnect()
    server = nil
    doubt = nil
    status = .notRunning
    let time = parts.now()
    for id in rows.keys { end(id, at: time) }
  }

  // MARK: Events

  private func listen(_ name: String, _ found: T3CodeServer, _ token: T3CodeToken) {
    let mine = generation, web = parts.web
    streams[name] = Task {
      var reason: any Error = T3CodeFailure.unreachable
      do {
        let reply = try await web.open(T3CodeWire.call(found.origin, token: token.value, method: "events/stream", [
          "name": name, "cursor": NSNull(), "heartbeatMs": Int(T3CodeWire.heartbeat * 1_000)
        ]), stream: true, to: found)
        try T3CodeWire.check(reply.status)
        var lines = T3CodeWire.Lines()
        for try await part in reply.body {
          for message in try lines.add(part) { try receive(message, mine) }
        }
      } catch { reason = error }
      guard mine == generation else { return }
      fail(reason, since: parts.now())
      passOn()
    }
  }

  private func receive(_ data: Data, _ mine: Int) throws {
    try same(mine)
    guard let message = try? JSONDecoder().decode(T3CodeWire.Message<T3CodeWire.Nothing>.self, from: data) else {
      stale = true
      return
    }
    try T3CodeWire.check(message.error)
    switch message.method {
    case "notifications/events/active", "notifications/events/error": stale = true // the start, or a gap
    case "notifications/events/event":
      if let event = message.params?.data { apply(event) } else { stale = true }
    case "notifications/events/terminated":
      try T3CodeWire.check(message.params?.error)
      throw T3CodeFailure.unreachable
    default: break // a heartbeat, or something newer
    }
  }

  private func apply(_ event: T3CodeWire.Event) {
    guard let thread = event.threadId, let question = event.requestId else { stale = true; return }
    let time = parts.now(), at = min(T3CodeWire.date(event.occurredAt) ?? time, time)
    events += 1
    switch event.type {
    case T3CodeWire.needsInput:
      guard !answered.contains(question) else { return }
      guard var row = rows[thread], row.ended == nil, !row.away else {
        // Not listed yet. The list says who it is.
        stale = true
        return tell()
      }
      if row.open.count < 100 { row.open.insert(question) }
      row.touched = events
      rows[thread] = row
      if set(thread, .waiting, at) { tell() }
    case T3CodeWire.inputResolved:
      answered.append(question)
      if answered.count > 200 { answered.removeFirst(100) }
      // The list may know of another question that came before this connection.
      stale = true
      guard var row = rows[thread], row.ended == nil, !row.away else { return }
      row.open.remove(question)
      row.touched = events
      rows[thread] = row
      if row.open.isEmpty, row.state?.value == .waiting, set(thread, .working, at) { tell() }
    default: break
    }
  }

  private func tell() {
    guard !woke else { return }
    woke = true
    wake()
  }

  // MARK: The list

  /// Working threads show at the next sweep. With none, one look every 30 seconds is enough.
  private func list(_ found: T3CodeServer, _ token: T3CodeToken, _ time: Date) async throws {
    let live = rows.values.contains { $0.ended == nil && $0.state?.value != .yourTurn }
    guard stale || time.timeIntervalSince(listed) >= (live ? 4 : 30) else { return }
    let before = events, mine = generation
    stale = false
    do {
      let gone = Set(rows.lazy.filter(\.value.away).map(\.key))
      let now = try await threads(found, token, ["statuses": ["preparing", "queued", "starting", "running", "waiting"]])
      try same(mine)
      listed = time
      whole = now.whole
      for thread in now.threads where !thread.hidden { merge(thread, before, time) }
      if now.whole {
        let ids = Set(now.threads.lazy.filter { !$0.hidden }.map(\.id))
        for (id, row) in rows where row.ended == nil && row.touched <= before && !ids.contains(id) {
          rows[id]?.open = []
          comeBack(id)
          _ = set(id, .yourTurn, time)
        }
      }
      doubt = nil
      // Whether a finished thread was put away. T3 has no event for it, so look now and then.
      guard time.timeIntervalSince(settled) >= 300, rows.values.contains(where: { $0.state?.value == .yourTurn }) else { return }
      settled = time
      let open = try await threads(found, token, ["settled": false])
      try same(mine)
      guard open.whole else { return }
      let ids = Set(open.threads.lazy.filter { !$0.hidden }.map(\.id))
      for (id, row) in rows where row.state?.value == .yourTurn && row.touched <= before && !ids.contains(id) {
        // Put away while nobody told Orbit: its row is gone already, so it just stays away.
        if gone.contains(id) { takeBack(id) }
        end(id, at: time)
      }
    } catch {
      stale = true
      throw error
    }
  }

  /// `whole` only if every page came and nothing moved between them.
  private func threads(_ found: T3CodeServer, _ token: T3CodeToken, _ filter: [String: Any]) async throws
    -> (threads: [T3CodeWire.Thread], whole: Bool) {
    var threads: [T3CodeWire.Thread] = [], ids: Set<String> = [], cursor = 0
    let mine = generation
    for _ in 0..<10 {
      var ask = filter
      ask["allProjects"] = true
      ask["includeSubagents"] = false
      ask["limit"] = 100
      if cursor > 0 { ask["cursor"] = cursor }
      let data = try await parts.web.read(T3CodeWire.call(found.origin, token: token.value, method: "tools/call", [
        "name": "t3_thread_list", "arguments": ask
      ]), limit: 4_194_304, from: found)
      try same(mine)
      let reply = try JSONDecoder().decode(T3CodeWire.Message<T3CodeWire.Tool<T3CodeWire.Page>>.self, from: data)
      try T3CodeWire.check(reply.error)
      guard reply.result?.isError != true, let page = reply.result?.structuredContent else { throw T3CodeFailure.unreachable }
      for thread in page.threads where ids.insert(thread.id).inserted { threads.append(thread) }
      guard let next = page.nextCursor else { return (threads, ids.count == page.total) }
      guard next > cursor else { break }
      cursor = next
    }
    return (threads, false)
  }

  private func merge(_ thread: T3CodeWire.Thread, _ before: Int, _ time: Date) {
    var news = false
    let provider = thread.provider.flatMap { Self.names[$0] } ?? "T3 Code"
    if let row = rows[thread.id], row.provider != provider { end(thread.id, at: time) }
    if let row = rows[thread.id], row.provider == provider, row.ended == nil {
      if row.touched > before { return } // an event is newer than this list
    } else {
      // One that comes back after its end is a new run, not a late word about the old one.
      let ended = rows[thread.id].flatMap { $0.provider == provider ? $0.ended?.value : nil }
      let started = ended.map { Fact(value: max(time, $0.addingTimeInterval(0.001)), source: .t3code, at: time, estimated: true) }
        ?? thread.created.map { Fact(value: $0, source: .t3code, at: time) }
      rows[thread.id] = Row(thread: thread.id, provider: provider, key: key(thread.id, provider), started: started)
      news = started != nil
    }
    if comeBack(thread.id) { news = true }
    if !thread.waiting { rows[thread.id]?.open = [] }
    if let model = thread.model, rows[thread.id]?.model?.value != model {
      rows[thread.id]?.model = Fact(value: model, source: .t3code, at: time)
      news = true
    }
    let state: AgentSession.State?
    switch thread.status {
    case _ where thread.waiting: state = .waiting
    case "preparing", "queued", "starting", "running", "waiting": state = .working
    case "idle", "completed", "interrupted", "failed", "cancelled", "rolled_back": state = .yourTurn
    default: state = nil // newer than this Orbit, so it says nothing
    }
    let changed = state.map { set(thread.id, $0, time) } ?? false
    if news, !changed { put(thread.id) }
  }

  /// T3's own names for its providers. A second profile of one has a name of Sunny's own, so it isn't guessed.
  private static let names = ["claudeAgent": "Claude", "codex": "Codex", "cursor": "Cursor", "opencode": "OpenCode",
                              "antigravity": "Antigravity", "grok": "Grok"]

  private func key(_ thread: String, _ provider: String) -> NativeKey {
    let text = [provider, lastEnvironment ?? "", thread].joined(separator: "\0")
    return NativeKey(provider: provider, digest: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
  }

  // MARK: Reports

  private func set(_ id: String, _ state: AgentSession.State, _ at: Date) -> Bool {
    guard let row = rows[id], row.state?.value != state else { return false }
    // Always newer than what it replaces, or the store would keep the old one: an event can come after a later list.
    rows[id]?.state = Fact(value: state, source: .t3code, at: max(at, row.state?.at.addingTimeInterval(0.001) ?? at))
    put(id)
    return true
  }

  /// T3 vouches for it again. Its old state is no longer known, so the next one is news.
  @discardableResult
  private func comeBack(_ id: String) -> Bool {
    guard rows[id]?.away == true else { return false }
    rows[id]?.away = false
    rows[id]?.state = nil
    return true
  }

  private func end(_ id: String, at time: Date) {
    guard rows[id]?.ended == nil else { return }
    if rows[id]?.away == true { rows[id] = nil; return } // no row, so no end to show
    rows[id]?.state = Fact(value: .ended, source: .t3code, at: time)
    rows[id]?.ended = Fact(value: time, source: .t3code, at: time, estimated: true)
    rows[id]?.open = []
    put(id)
    // Ended ones stay a while for their link.
    let over = rows.filter { $0.value.ended != nil }
    if over.count > 100, let oldest = over.min(by: { $0.value.ended!.at < $1.value.ended!.at }) { rows[oldest.key] = nil }
  }

  private func put(_ id: String) {
    guard let row = rows[id] else { return }
    outbox.removeAll { $0.key == row.key }
    outbox.append(report(row))
  }

  private func report(_ row: Row) -> AgentReport {
    AgentReport(provider: row.provider, key: row.key, process: server?.process, sharedProcess: true,
                state: row.state, started: row.started, ended: row.ended, model: row.model, withdrawn: row.away)
  }
}
