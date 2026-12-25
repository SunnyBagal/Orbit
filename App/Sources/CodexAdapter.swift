import CryptoKit
import Foundation

/// Codex's sessions, from the shared server that Codex itself runs, one for each folder the person connected.
/// It only connects: it never starts, stops, updates or restarts a server.
///
/// Each server gets two connections. What the first one brings waits until Orbit's clipboard check. The second refuses
/// everything but requests, so only a request can wake Orbit. A thread is joined while it works and left when it rests,
/// because a joined thread stays loaded. Titles, commands and file names are in memory only.
actor CodexAdapter: AgentNewsAdapter {
  /// The versions whose late answers were tried and never reached another request (T284's check).
  static let tested: Set<String> = ["0.179.0", "0.180.0"]
  static let threadLimit = 200, requestLimit = 32
  private static let patience = 0.1 // seconds that one check may wait for a server's replies
  private static let flood = 0.2 // and that it may read from a server that never stops

  enum Status: Equatable, Sendable { case notRunning, unreachable, connected, untested }

  nonisolated let source = AgentSource.codex
  nonisolated let provider = CodexAdapter.name
  static let name = "Codex"
  private nonisolated let queue = DispatchSerialQueue(label: "com.sunnybagal.orbit.codex", qos: .utility)
  nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

  private let projects: @Sendable () -> Bool
  private let clock: @Sendable () -> Date
  private let wake: @Sendable () -> Void
  private var homes: [Home]
  private var asks: [Ask] = []
  private var called: [AgentAsk] = [] // the cards Orbit was last called for, or was told
  private var over: [NativeKey: Date] = [:]
  private var out: [AgentReport] = []
  private var updated: Date?
  private var spent = 0
  private var fresh = false, closed = false
  private var listed: [String: [NativeKey]] = [:] // what CodexClients was told
  private var showing = true // folder names are on

  private enum Call { case hello, list, limits, read(String), join(String), leave }

  /// One connection. Its requests, their numbers and the threads it joined end with it.
  private final class Link {
    let pipe: CodexPipe
    var calls: [Int: (call: Call, at: Date)] = [:]
    var next = 1
    var joined: Set<String> = []
    var refused: [String: (times: Int, until: Date)] = [:] // sessions the server didn't let Orbit join
    var isReady = false
    init(_ pipe: CodexPipe) { self.pipe = pipe }
    /// Replies that come at once. The limits can take the server a trip to its own maker.
    var isWaiting: Bool { calls.values.contains { if case .limits = $0.call { false } else { true } } }
  }

  /// A class like its rows: each message looks at it several times.
  private final class Home {
    let folder: String
    var facts, requests: Link?
    var status = Status.notRunning
    var retry = Date.distantPast, failures = 0
    var isSlow = false // it left a check waiting, so the next ones don't
    var threads: [String: Row] = [:]
    var unread: [String] = []
    var limits: [AgentLimit] = []
    var limitsFrom: (bytes: [UInt8], message: CodexMessage)? // their last announcement, as it came and as it was read
    var version: String? // as it says itself
    var path: String? // the socket it is or was connected to
    init(_ folder: String) { self.folder = folder }
  }

  /// Its own steps are at the end of this file. A class, because a check looks at every row, and each look at a struct this size copies it.
  fileprivate final class Row {
    let key: NativeKey
    var started: Fact<Date>
    var parent, title, project, folder, model: String?
    var isPassing = false
    var status: CodexMessage.Status?
    var sent = false // an answer was sent, which doesn't prove that Codex took it
    var at: Date // of the state
    var told: AgentSession.State?
    var turn: String?, turnStart: Int? // milliseconds
    var tools: [(id: String, words: String)] = []
    var files: [String: [CodexMessage.Change]] = [:]
    var commands: [AgentCommand] = [] // oldest first
    var total: CodexMessage.Count?
    var counted: CodexMessage.Count? // the total that `spent` already has
    var context, contextUsed: Int?
    var rate: Double?
    var isCounted = false // a request of this turn has ended
    var from, to, done: Int? // when this request to the model began, last gave something, and its tools ended
    var changed = true
    var isActive: Bool { if case .active = status { true } else { false } }
    init(key: NativeKey, started: Fact<Date>, at: Date) { (self.key, self.started, self.at) = (key, started, at) }
  }

  private struct Ask {
    let id = UUID()
    let home: Int
    let link: Link
    let number: CodexMessage.ID
    let thread: String
    let message: CodexMessage
    let bytes: [UInt8] // as it came
    let project: AgentPlace.Folder?
    let asked: Date
    var isCrowded = false // another request of this session was open at the same time, or had its number
    var told: AgentAsk? // what the person sees
  }

  /// `projects` is the switch for folder names. `wake` is called for a request that came, went or reads differently, and for nothing else.
  init(_ folders: [String], projects: @escaping @Sendable () -> Bool, wake: @escaping @Sendable () -> Void,
       clock: @escaping @Sendable () -> Date = { Date() }) {
    homes = folders.map { Home($0) }
    (self.projects, self.wake, self.clock) = (projects, wake, clock)
  }

  // MARK: AgentAdapter

  func snapshot() -> [AgentReport]? {
    look()
    guard !homes.contains(where: { $0.status == .unreachable }) else { return nil }
    out = []
    return homes.indices.flatMap { i in homes[i].threads.keys.sorted().compactMap { report(i, $0) } }
  }

  func changes() -> [AgentReport] {
    if projects() != showing {
      showing.toggle()
      fresh = true
      for i in homes.indices { for id in homes[i].threads.keys { homes[i].threads[id]!.changed = true } }
    }
    look()
    for i in homes.indices {
      // Only what goes out is put in order. That's mostly nothing, or a few of many.
      let new = homes[i].threads.compactMap { id, row in row.changed || state(i, id) != row.told ? id : nil }
      for id in new.sorted() {
        if let report = report(i, id) { out.append(report) }
      }
    }
    defer { out = [] }
    return out
  }

  func news() -> AgentNews? {
    guard fresh else { return nil }
    fresh = false
    var news = AgentNews(updated: updated, spent: spent)
    spent = 0
    for home in homes {
      for row in home.threads.values where row.parent == nil && !row.isPassing {
        news.details[row.key] = details(row)
        if !row.commands.isEmpty { news.commands[row.key] = row.commands }
      }
      for limit in home.limits where !news.limits.contains(limit) { news.limits.append(limit) }
    }
    for i in asks.indices {
      asks[i].told = card(asks[i])
      if let card = asks[i].told { news.asks.append(card) }
    }
    called = news.asks
    return news
  }

  /// The screen is locked or asleep. The server would keep everything Orbit doesn't read, so Orbit hangs up.
  /// The next check connects again, and the server then repeats every request that's still open.
  /// Nobody listens to a wake now, so that check tells what became of the cards.
  func rest() {
    for i in homes.indices { hangUp(i, retry: .distantPast) }
    list()
  }

  func close() async { // async, or a direct call would take the protocol's empty one
    closed = true
    rest()
    for i in homes.indices { (homes[i].threads, homes[i].limits, homes[i].status) = ([:], [], .notRunning) }
    (out, over) = ([], [:])
    list()
  }

  func status(_ folder: String) -> Status? { homes.first { $0.folder == folder }?.status }

  // MARK: The connections

  private func look() {
    guard !closed else { return }
    for i in homes.indices {
      if homes[i].facts == nil { connect(i) }
      drain(i)
      follow(i)
      settle(i)
    }
    call()
    list()
  }

  /// The sessions with a row, by server. They stay while Orbit has hung up, and so does this.
  private func list() {
    var now: [String: [NativeKey]] = [:]
    for home in homes {
      let rows = home.threads.sorted { $0.key < $1.key }.map(\.value).filter { $0.parent == nil && !$0.isPassing }
      if let path = home.path, !rows.isEmpty { now[path] = rows.map(\.key) }
    }
    guard now != listed else { return }
    listed = now
    CodexClients.shared.list(now, for: ObjectIdentifier(self))
  }

  /// Orbit asks for news only when a page is open, once a minute, or when it's called. So every way a card can change ends here.
  private func call() {
    let cards = asks.compactMap(card)
    guard cards != called else { return }
    (called, fresh) = (cards, true)
    wake()
  }

  /// Where Codex keeps the socket: a link into a folder for temporary files, which changes, so it's followed each time.
  static func socket(in folder: String) -> String? {
    guard let path = realpath(folder + "/app-server-control/app-server-control.sock", nil) else { return nil }
    defer { free(path) }
    return ChatChannel.socketID(String(cString: path)) == nil ? nil : String(cString: path)
  }

  private func connect(_ i: Int) {
    let now = clock()
    guard now >= homes[i].retry || homes[i].retry > now + 60 else { return }
    guard let path = Self.socket(in: homes[i].folder), let pipe = CodexPipe(path) else {
      // Nobody listens, so the server and its sessions are gone.
      homes[i].status = .notRunning
      homes[i].retry = now + 5
      for id in homes[i].threads.keys.sorted() { end(i, id, guess: true) }
      if !homes[i].limits.isEmpty { (homes[i].limits, fresh) = ([], true) }
      return
    }
    homes[i].status = .unreachable // until it answers
    homes[i].isSlow = false
    (homes[i].facts, homes[i].path) = (Link(pipe), path)
  }

  private func hangUp(_ i: Int, retry: Date) {
    guard homes[i].facts != nil || homes[i].requests != nil else { return }
    homes[i].facts?.pipe.close()
    homes[i].requests?.pipe.close()
    (homes[i].facts, homes[i].requests, homes[i].unread, homes[i].retry) = (nil, nil, [], retry)
    drop { $0.home == i }
    for id in homes[i].threads.keys {
      // What happens meanwhile isn't counted: Orbit counts only while it's connected.
      homes[i].threads[id]!.counted = nil
      homes[i].threads[id]!.rest()
    }
    fresh = true
  }

  private func fail(_ i: Int) {
    homes[i].failures += 1
    homes[i].status = .unreachable
    hangUp(i, retry: clock() + Self.pause(homes[i].failures))
  }

  /// Before the next try, in seconds: longer each time, and never more than a minute.
  private static func pause(_ failures: Int) -> Double { min(60, 5 * pow(2, Double(min(failures, 5) - 1))) }

  /// Waits a moment for replies that are on their way, so a join or a new connection doesn't take several checks.
  private func settle(_ i: Int) {
    let start = DispatchTime.now().uptimeNanoseconds
    while !homes[i].isSlow, let facts = homes[i].facts {
      let links = [facts, homes[i].requests].compactMap { $0 }
      guard links.contains(where: { $0.isWaiting || !$0.isReady }) else { break }
      let left = Self.patience - Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
      guard left > 0 else { homes[i].isSlow = true; break }
      _ = CodexPipe.wait(links.map(\.pipe), Int32(left * 1000) + 1)
      drain(i)
      follow(i)
    }
    // A server that owes a reply for this long isn't one Orbit can follow.
    let now = clock()
    for link in [homes[i].facts, homes[i].requests].compactMap({ $0 }) {
      if link.calls.values.contains(where: { now >= $0.at + 30 }) { return fail(i) }
    }
  }

  private func send(_ link: Link, _ call: Call, _ method: String, _ params: String) {
    let text = #"{"id":\#(link.next),"method":"\#(method)","params":\#(params)}"#
    if link.pipe.send(Array(text.utf8)) { link.calls[link.next] = (call, clock()) }
    link.next += 1
  }

  private func hello(_ link: Link, without names: [String]) {
    send(link, .hello, "initialize", #"{"clientInfo":{"name":"orbit","title":"Soltro","version":"1"},"capabilities":{"experimentalApi":false,"requestAttestation":false,"optOutNotificationMethods":\#(CodexMessage.json(names))}}"#)
  }

  /// Takes everything that waits, the facts first: what a request is about comes there.
  /// Each has its own time, so many facts can't hold up a request. The next check goes on from there.
  /// False when there may be more about the requests than it read.
  @discardableResult
  private func drain(_ i: Int) -> Bool {
    var isWhole = true
    for link in [homes[i].facts, homes[i].requests].compactMap({ $0 }) {
      let isFacts = link === homes[i].facts, end = DispatchTime.now() + Self.flood
      while true {
        if !link.isReady, link.calls.isEmpty, link.pipe.isOpen {
          // The way in must be open before the first word.
          for bytes in link.pipe.read() { take(i, link, bytes) }
          hello(link, without: isFacts ? CodexMessage.unwanted : CodexMessage.unwanted + CodexMessage.wanted)
          if link.calls.isEmpty { break }
        }
        let before = link.pipe.received
        for bytes in link.pipe.read() { take(i, link, bytes) }
        // The system holds only 8 KB, so more may be right behind it. Often that's the rest of one long message.
        guard link.pipe.received != before, link.pipe.isOpen, CodexPipe.wait([link.pipe], link.pipe.isPartway ? 5 : 1) else { break }
        guard DispatchTime.now() < end else { isWhole = isWhole && isFacts; break }
      }
      guard link.pipe.isOpen, link === homes[i].facts || link === homes[i].requests else {
        if link === homes[i].facts || link === homes[i].requests { fail(i) }
        return false
      }
      // Half a message may be the word that a request is over.
      if link.pipe.isPartway { isWhole = false }
    }
    return isWhole
  }

  /// Joins what works, leaves what rests, and reads what's new.
  private func follow(_ i: Int) {
    guard let facts = homes[i].facts, facts.isReady else { return }
    let now = clock()
    let reading = facts.calls.values.count { if case .read = $0.call { true } else { false } }
    for id in homes[i].unread.prefix(max(0, 50 - reading)) { send(facts, .read(id), "thread/read", #"{"threadId":\#(CodexMessage.json(id))}"#) }
    homes[i].unread.removeFirst(min(homes[i].unread.count, max(0, 50 - reading)))
    for link in [facts, homes[i].requests].compactMap({ $0 }) where link.isReady {
      for (id, row) in homes[i].threads where row.isActive && !link.joined.contains(id) {
        if let until = link.refused[id]?.until, now < until, until <= now + 60 { continue }
        link.joined.insert(id)
        send(link, .join(id), "thread/resume", #"{"threadId":\#(CodexMessage.json(id)),"excludeTurns":true}"#)
      }
      for id in link.joined where homes[i].threads[id]?.isActive != true { leave(link, id) }
    }
  }

  private func leave(_ link: Link, _ id: String) {
    link.joined.remove(id)
    drop { $0.link === link && $0.thread == id }
    send(link, .leave, "thread/unsubscribe", #"{"threadId":\#(CodexMessage.json(id))}"#)
  }

  // MARK: What comes in

  private func take(_ i: Int, _ link: Link, _ bytes: [UInt8]) {
    // Every busy session announces the plan's limits after each step, mostly in the very same bytes: those aren't read again.
    let known = homes[i].limitsFrom?.bytes == bytes ? homes[i].limitsFrom?.message : nil
    guard let message = known ?? CodexMessage(bytes) else { return }
    if message.method == nil { return reply(i, link, message) }
    if let number = message.id { return ask(i, link, number, message, bytes) }
    if message.method == "serverRequest/resolved" {
      guard let number = message.resolved else { return }
      return drop { $0.link === link && $0.number == number }
    }
    guard link === homes[i].facts else { return }
    learn(i, message)
    if known == nil, message.method == "account/rateLimits/updated", bytes.count <= 4096 { homes[i].limitsFrom = (bytes, message) }
  }

  private func reply(_ i: Int, _ link: Link, _ message: CodexMessage) {
    guard case .number(let number) = message.id, let (call, _) = link.calls.removeValue(forKey: number) else { return }
    homes[i].isSlow = false
    switch call {
    case .hello:
      guard !message.failed, let home = message.home, let agent = message.agent, Self.same(home, homes[i].folder),
            link.pipe.send(Array(#"{"method":"initialized"}"#.utf8)) else { return link.pipe.close() }
      link.isReady = true
      guard link === homes[i].facts else { return }
      (homes[i].failures, homes[i].retry) = (0, .distantPast)
      send(link, .list, "thread/loaded/list", "{}")
      send(link, .limits, "account/rateLimits/read", "null")
      homes[i].version = Self.version(agent)
      let isTested = homes[i].version.map(Self.tested.contains) == true
      homes[i].status = isTested ? .connected : .untested
      if isTested {
        // Without the second one, nothing could be answered in time or taken back.
        guard let path = Self.socket(in: homes[i].folder), let pipe = CodexPipe(path) else { return link.pipe.close() }
        let requests = Link(pipe)
        homes[i].requests = requests
        pipe.listen(on: queue) { [weak self] in self?.assumeIsolated { $0.hear(i) } }
      }
    case .list:
      guard let loaded = message.loaded else { return link.pipe.close() }
      for id in homes[i].threads.keys.sorted() where !loaded.contains(id) { end(i, id, guess: true) }
      homes[i].unread = Array(loaded.prefix(Self.threadLimit))
    case .limits: if !message.failed { learn(i, limits: message) }
    case .read(let id), .join(let id):
      if case .join = call {
        let times = (link.refused[id]?.times ?? 0) + 1
        link.refused[id] = message.failed ? (times, clock() + Self.pause(times)) : nil
      }
      if message.failed { link.joined.remove(id) }
      if link === homes[i].facts, let thread = message.thread, thread.id == id { learn(i, thread) }
    case .leave: break
    }
  }

  /// Something came on the connection that carries only requests.
  private func hear(_ i: Int) {
    guard homes[i].requests != nil else { return }
    drain(i)
    call()
  }

  private func learn(_ i: Int, _ message: CodexMessage) {
    if message.method == "account/rateLimits/updated" { return learn(i, limits: message) }
    if let thread = message.thread { return learn(i, thread) }
    guard let id = message.threadID else { return }
    guard homes[i].threads[id] != nil else {
      // A session that was opened again isn't announced, only its state is.
      if message.status != nil, message.status != .unloaded, !homes[i].unread.contains(id), homes[i].unread.count < Self.threadLimit { homes[i].unread.append(id) }
      return
    }
    updated = clock()
    fresh = true
    if message.method == "thread/closed" || message.method == "thread/deleted" || message.status == .unloaded { return end(i, id) }
    let row = homes[i].threads[id]!
    if let status = message.status { row.set(status, clock()) }
    switch message.method {
    case "thread/name/updated": row.title = Self.text(message.name)
    case "thread/settings/updated": if let model = Self.text(message.model) { (row.model, row.changed) = (model, true) }
    default: break
    }
    guard row.isActive else { return }
    if let turn = message.turnID, turn != row.turn {
      row.rest()
      (row.turn, row.turnStart, row.changed) = (turn, Self.start(of: turn, before: clock()), true)
    }
    if let changes = message.changes, let item = message.itemID { row.files[item] = changes }
    if let item = message.item {
      if row.parent == nil { row.note(item, message, clock(), asked: asks.contains { $0.home == i && $0.thread == id && $0.message.itemID == item.id }) }
      if let words = Self.words(item) {
        if message.method == "item/started" {
          if item.type == "fileChange" { row.files[item.id] = item.changes }
          row.tools = (row.tools.filter { $0.id != item.id } + [(item.id, words)]).suffix(16)
          row.to = message.started ?? row.to
        } else {
          row.tools.removeAll { $0.id == item.id }
          row.files[item.id] = nil
          row.done = [row.done, message.completed].compactMap { $0 }.max()
        }
      } else if ["agentMessage", "reasoning", "plan"].contains(item.type) {
        row.to = [row.to, message.completed].compactMap { $0 }.max()
      }
    }
    if let total = message.total, let last = message.last { count(total, last, message.room, row) }
  }

  /// One request to the model has ended. Codex gives the thread's whole and this request's part.
  private func count(_ total: CodexMessage.Count, _ last: CodexMessage.Count, _ room: Int?, _ row: Row) {
    let isFirst = !row.isCounted
    row.isCounted = true
    if let old = row.counted {
      spent += max(0, total.input + total.output - old.input - old.output)
      // The turn's first request, unless Orbit came too late to see that one.
      if isFirst, total.output - old.output == last.output { row.from = row.turnStart }
    } else {
      spent += last.input + last.output
    }
    (row.total, row.counted) = (total, total)
    row.contextUsed = last.all > 0 ? last.all : row.contextUsed
    row.context = room.flatMap { $0 > 0 ? $0 : nil } ?? row.context
    if let from = row.from, let to = row.to, to > from, last.output > 0 {
      let rate = Double(last.output) * 1000 / Double(to - from)
      if rate <= 100_000 { row.rate = rate }
    }
    (row.from, row.to, row.done) = (row.done ?? row.to, nil, nil)
  }

  private func learn(_ i: Int, _ thread: CodexMessage.Thread) {
    let now = clock()
    fresh = true
    if homes[i].threads[thread.id] == nil {
      guard homes[i].threads.count < Self.threadLimit, thread.status != .unloaded else { return }
      let key = Self.key(thread.id, in: homes[i].folder)
      // One that comes back after its end is a new run, not a late word about the old one.
      let created = thread.created.flatMap { $0 > 0 && $0 < now.timeIntervalSince1970 + 60 ? Date(timeIntervalSince1970: $0) : nil }
      let started = over[key].map { Fact(value: max(now, $0 + 0.001), source: source, at: now, estimated: true) }
        ?? Fact(value: created ?? now, source: source, at: now, estimated: created == nil)
      homes[i].threads[thread.id] = Row(key: key, started: started, at: now)
    }
    let row = homes[i].threads[thread.id]!
    row.parent = thread.parent
    row.isPassing = thread.isPassing
    row.title = Self.text(thread.name)
    row.folder = thread.folder
    row.project = ClaudeInput.last(thread.folder)
    row.model = Self.text(thread.model) ?? row.model
    if let status = thread.status { row.set(status, now) }
    row.changed = true
  }

  private func learn(_ i: Int, limits message: CodexMessage) {
    // Other limits, of one model for example, aren't the plan's.
    guard message.limit == nil || message.limit == "codex" else { return }
    let now = clock()
    for window in message.windows {
      guard let used = window.used, (0...100).contains(used), let minutes = window.minutes, minutes > 0 else { continue }
      let name = Self.window(minutes)
      let resets = window.resets.flatMap { $0 > 0 && $0 < 32_503_680_000 ? Date(timeIntervalSince1970: Double($0)) : nil }
      homes[i].limits.removeAll { $0.window == name }
      homes[i].limits.append(AgentLimit(provider: Self.name, window: name, used: Int(used.rounded()), resets: resets, at: now))
      (fresh, updated) = (true, now)
    }
  }

  /// The server let go of the session: nobody has it open any more.
  private func end(_ i: Int, _ id: String, guess: Bool = false) {
    guard let row = homes[i].threads.removeValue(forKey: id) else { return }
    for link in [homes[i].facts, homes[i].requests] { link?.joined.remove(id); link?.refused[id] = nil }
    drop { $0.home == i && $0.thread == id }
    let now = max(clock(), row.at + 0.001), end = Fact(value: now, source: source, at: now, estimated: guess)
    if over.count >= 400, let oldest = over.min(by: { $0.value < $1.value })?.key { over[oldest] = nil }
    over[row.key] = now
    fresh = true
    guard row.parent == nil, !row.isPassing else { return }
    out.append(AgentReport(provider: Self.name, key: row.key, state: Fact(value: .ended, source: source, at: now, estimated: guess), ended: end))
  }

  // MARK: Requests

  /// Those for a person. Orbit never replies to any other: the server waits for the one that can.
  private static let known = ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput",
                              "item/permissions/requestApproval", "mcpServer/elicitation/request"]

  private func ask(_ i: Int, _ link: Link, _ number: CodexMessage.ID, _ message: CodexMessage, _ bytes: [UInt8]) {
    var isTaken = false
    if let old = asks.firstIndex(where: { $0.link === link && $0.number == number }) {
      guard asks[old].bytes != bytes else { return } // the same one, told again
      // Two with one number: nobody could say which of them an answer reaches. The old card goes, and the new one only opens.
      asks.remove(at: old)
      (fresh, isTaken) = (true, true)
    }
    // The second connection has them all. Without one, for an untested version, they can only be shown.
    guard link === homes[i].requests || homes[i].requests == nil, let method = message.method, Self.known.contains(method),
          let thread = message.threadID, link.joined.contains(thread), let row = homes[i].threads[thread], asks.count < Self.requestLimit else { return }
    let now = clock(), said = message.started.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    var ask = Ask(home: i, link: link, number: number, thread: thread, message: message, bytes: bytes, project: AgentPlace.folder(row.folder),
                  asked: said.map { $0 < now && $0 > now - 7 * 86_400 ? $0 : now } ?? now, isCrowded: isTaken)
    let root = root(i, thread)
    for other in asks.indices where asks[other].home == i && self.root(i, asks[other].thread) == root { (asks[other].isCrowded, ask.isCrowded) = (true, true) }
    // The files were named on the other connection just before.
    if method.contains("fileChange"), let item = message.itemID, homes[i].threads[thread]?.files[item] == nil, let facts = homes[i].facts, link !== facts,
       CodexPipe.wait([facts.pipe], 50) {
      for bytes in facts.pipe.read() { take(i, facts, bytes) }
      guard homes[i].threads[thread] != nil else { return }
    }
    asks.append(ask)
    if let c = homes[i].threads[thread]?.commands.firstIndex(where: { $0.id == message.itemID && $0.ended == nil }) {
      (homes[i].threads[thread]!.commands[c].asked, homes[i].threads[thread]!.commands[c].answered) = (true, nil)
    }
    (fresh, updated) = (true, now)
  }

  private func drop(_ isGone: (Ask) -> Bool) {
    let before = asks.count
    asks.removeAll(where: isGone)
    if before != asks.count { fresh = true }
  }

  /// What the card says, and which answers it may have.
  private func card(_ ask: Ask) -> AgentAsk? {
    guard let row = homes[ask.home].threads[ask.thread], let top = homes[ask.home].threads[root(ask.home, ask.thread)] else { return nil }
    let message = ask.message, method = message.method ?? ""
    var kind = AgentRequest.Kind.other, body = "", whole = false, place = AgentPlace.Finding()
    if method.contains("commandExecution"), message.kind ?? "command" == "command", let command = message.command, !command.value.isEmpty {
      kind = .command
      body = Self.plain(command.value)
      whole = !command.cut && message.folder?.cut != true && ClaudeAdapter.isPlain(command.value)
      place = AgentPlace.look([message.folder?.value].compactMap { $0 }, runs: true, project: row.folder)
    } else if method.contains("fileChange") {
      kind = .edit
      let changes = message.itemID.flatMap { row.files[$0] } ?? []
      body = changes.map { Self.line($0, row.folder) }.joined(separator: "\n")
      whole = !changes.isEmpty && changes.allSatisfy { !$0.isCut && !$0.path.isEmpty && !$0.path.utf8.contains(0x0A) && $0.to?.utf8.contains(0x0A) != true && ["add", "delete", "update"].contains($0.kind) }
      if !changes.isEmpty { place = AgentPlace.look(changes.flatMap { [$0.path, $0.to].compactMap { $0 } }, runs: false, project: row.folder) }
    }
    place = place.since(ask.project)
    let tool = method.contains("commandExecution") ? "commandExecution" : method.contains("fileChange") ? "fileChange" : method.split(separator: "/").dropFirst().joined(separator: "/")
    var card = AgentAsk(id: ask.id, key: top.key, provider: Self.name, project: showing ? top.project : nil, kind: kind, tool: tool,
                        body: body.isEmpty ? tool : ClaudeAdapter.visible(body),
                        place: place.words, note: AgentAsk.quote(message.reason, by: Self.name), asked: ask.asked, answers: [])
    if kind != .other, homes[ask.home].status == .untested {
      card.place = [place.words, AgentAsk.untried(Self.name, homes[ask.home].version)].compactMap { $0 }.joined(separator: " ")
    }
    guard whole, place.isInside, ClaudeAdapter.isPlain(body), message.others.isEmpty, message.place ?? "local" == "local",
          ask.link === homes[ask.home].requests, homes[ask.home].status == .connected,
          !ask.isCrowded, row.parent == nil, !helperWaits(ask.home, ask.thread) else { return card }
    if reply(ask, .allow) != nil { card.answers.insert(.allow) }
    if reply(ask, .deny) != nil { card.answers.insert(.deny) }
    if let rule = rule(ask), case let words = AgentText(name: rule.map(Self.quoted).joined(separator: " ")), words.isPlain {
      card.answers.insert(.always)
      card.always = "Commands that start with " + words.shown + ", in every project that uses this Codex folder, and outside Codex’s sandbox"
    }
    return card
  }

  /// The one rule the server offers with this request.
  private func rule(_ ask: Ask) -> [String]? {
    let rules = (ask.message.offers ?? []).compactMap { if case .rule(let rule) = $0 { rule } else { nil } }
    guard rules.count == 1, rules[0].allSatisfy({ ClaudeAdapter.isPlain($0) && !$0.contains(where: \.isNewline) }),
          rules[0].joined(separator: " ").count <= 400 else { return nil }
    return rules[0]
  }

  /// Only what the server offers for this request. Without a list, those that are always there.
  /// For a command, Codex offers "cancel" as its no: it refuses, and the turn ends, as with No in the terminal.
  private func reply(_ ask: Ask, _ answer: AgentRequest.Answer) -> String? {
    let offers = ask.message.offers ?? [.accept, .decline]
    switch answer {
    case .allow: return offers.contains(.accept) ? #""accept""# : nil
    case .deny: return offers.contains(.decline) ? #""decline""# : offers.contains(.cancel) ? #""cancel""# : nil
    case .always: return rule(ask).map { #"{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":\#(CodexMessage.json($0))}}"# }
    }
  }

  nonisolated func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool {
    queue.sync { assumeIsolated { $0.send(id, answer) } }
  }

  private func send(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool {
    guard let i = asks.first(where: { $0.id == id })?.home else { return false }
    defer { call() }
    // It may have been answered in the terminal a moment ago. If Orbit can't tell, nothing goes out, and the page gets its card again.
    guard drain(i) else { called = []; return false }
    // Exactly what the person saw, still open, on the connection it came on.
    guard let ask = asks.first(where: { $0.id == id }), let card = card(ask), card == ask.told, card.answers.contains(answer),
          let decision = reply(ask, answer) else { return false }
    let now = clock(), sent = ask.link.pipe.send(Array(#"{"id":\#(ask.number.json),"result":{"decision":\#(decision)}}"#.utf8))
    drop { $0.id == id }
    if sent { homes[i].threads[ask.thread]?.sent = true }
    if sent, answer != .deny, let c = homes[i].threads[ask.thread]?.commands.firstIndex(where: { $0.id == ask.message.itemID && $0.ended == nil }) {
      homes[i].threads[ask.thread]!.commands[c].answered = now
    }
    if !ask.link.pipe.isOpen { fail(i) }
    return sent
  }

  // MARK: What it says

  private func root(_ i: Int, _ id: String) -> String {
    var id = id
    for _ in 0..<16 { guard let parent = homes[i].threads[id]?.parent, homes[i].threads[parent] != nil else { break }; id = parent }
    return id
  }

  /// One of its helpers asks for something.
  private func helperWaits(_ i: Int, _ id: String) -> Bool {
    // Few are helpers, so that's asked first: this runs for every row at every check.
    homes[i].threads.contains { $0.value.parent != nil && !$0.value.sent && $0.value.status == .active(waits: true) && $0.key != id && root(i, $0.key) == id }
  }

  private func state(_ i: Int, _ id: String) -> AgentSession.State? {
    guard let row = homes[i].threads[id], row.parent == nil, !row.isPassing else { return nil }
    if helperWaits(i, id) { return .waiting }
    switch row.status {
    case .active(let waits): return waits && !row.sent ? .waiting : .working
    case .idle: return .yourTurn
    case .failed: return .waiting
    case nil, .unloaded: return .running
    }
  }

  private func report(_ i: Int, _ id: String) -> AgentReport? {
    homes[i].threads[id]!.changed = false
    guard let state = state(i, id) else { return nil }
    if state != homes[i].threads[id]!.told {
      // Always newer than what it replaces, or the store would keep the old one.
      homes[i].threads[id]!.at = max(clock(), homes[i].threads[id]!.at + 0.001)
      homes[i].threads[id]!.told = state
    }
    let row = homes[i].threads[id]!
    func fact(_ text: String?) -> Fact<String>? { text.map { Fact(value: $0, source: source, at: row.at) } }
    let turn = row.turnStart.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    return AgentReport(provider: Self.name, key: row.key, state: Fact(value: state, source: source, at: row.at, estimated: state == .running || (row.sent && state == .working)),
                       started: row.started, turnStarted: turn.map { Fact(value: $0, source: source, at: $0) },
                       project: showing ? fact(row.project) : nil, model: fact(row.model))
  }

  private func details(_ row: Row) -> AgentDetails {
    var details = AgentDetails()
    details.project = showing ? row.project : nil
    details.title = row.title ?? details.project
    details.model = row.model
    details.action = row.tools.last?.words
    (details.context, details.contextUsed, details.rate) = (row.context, row.contextUsed, row.rate)
    details.turnStarted = row.turnStart.map { $0 / 1000 }
    // Codex counts what came from the cache as input too.
    if let total = row.total { (details.input, details.output, details.cache) = (total.input - total.cached, total.output, total.cached) }
    return details
  }

  // MARK: Words

  private static func text(_ value: String?) -> String? {
    value.map(ClaudeInput.line).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
  }

  /// Short words for a tool. Nil for what isn't one, such as a message.
  static func words(_ item: CodexMessage.Item) -> String? {
    switch item.type {
    case "commandExecution":
      if let first = item.actions.first, item.actions.allSatisfy({ ["read", "search", "listFiles"].contains($0.type) }) {
        switch first.type {
        case "read": return ClaudeInput.line("Read " + (ClaudeInput.last(first.name) ?? "a file"))
        case "search": return "Search"
        default: return "List files"
        }
      }
      let lines = plain(item.command?.value ?? "").split(whereSeparator: \.isNewline)
      guard let first = lines.first else { return "Run a command" }
      return ClaudeInput.line("Run " + first + (lines.count > 1 ? " …" : ""))
    case "fileChange":
      guard let first = item.changes.first else { return "Edit files" }
      let verb = ["add": "Write ", "delete": "Delete "][first.kind] ?? "Edit "
      return ClaudeInput.line(verb + (ClaudeInput.last(first.path) ?? "a file") + (item.changes.count > 1 ? " and \(item.changes.count - 1) more" : ""))
    case "webSearch": return "Search"
    case "imageView": return "View an image"
    case "imageGeneration": return "Make an image"
    case "contextCompaction": return "Compact the context"
    case "mcpToolCall", "dynamicToolCall", "collabAgentToolCall": return text(item.tool) ?? "Use a tool"
    default: return nil
    }
  }

  private static func line(_ change: CodexMessage.Change, _ folder: String?) -> String {
    let path = inside(change.path, folder)
    switch change.kind {
    case "add": return "Add " + path
    case "delete": return "Delete " + path
    default: return change.to.map { "Move \(path) to \(inside($0, folder))" } ?? path
    }
  }

  /// The part below the session's own folder, or else the whole path.
  private static func inside(_ path: String, _ folder: String?) -> String {
    guard let folder, folder != "/", let part = AgentPlace.below(path, folder), !part.isEmpty,
          !part.utf8.split(separator: UInt8(ascii: "/")).contains(where: { $0.elementsEqual("..".utf8) }) else { return path }
    return part
  }

  /// Codex runs a command as `/bin/zsh -lc '…'`. This is the command inside, or all of it when it has any other shape
  /// or when that isn't one of the system's own shells: another program can have the same name.
  /// Byte by byte, as the shell reads it: to Swift a quote and a mark on it are one other character.
  static func plain(_ command: String) -> String {
    guard let shell = shells.first(where: { command.utf8.starts(with: $0.utf8) }) else { return command }
    let all = Array(command.utf8), quote = UInt8(ascii: "'"), double = UInt8(ascii: "\""), escape = UInt8(ascii: "\\"), line = UInt8(ascii: "\n")
    var at = shell.utf8.count, inner: [UInt8] = []
    while at < all.count {
      let first = all[at]
      at += 1
      switch first {
      case quote:
        guard let end = all[at...].firstIndex(of: quote) else { return command }
        inner += all[at..<end]
        at = end + 1
      case double:
        while true {
          guard at < all.count else { return command }
          let next = all[at]
          at += 1
          if next == double { break }
          if next == UInt8(ascii: "$") || next == UInt8(ascii: "`") { return command } // the outer shell would change these first
          guard next == escape else { inner.append(next); continue }
          guard at < all.count, all[at] != line else { return command }
          if !"\"\\$`".utf8.contains(all[at]) { inner.append(escape) }
          inner.append(all[at])
          at += 1
        }
      case escape:
        guard at < all.count, all[at] != line else { return command }
        inner.append(all[at])
        at += 1
      default:
        guard isBare(first), first != UInt8(ascii: "=") || !inner.isEmpty else { return command } // more than one word, or shell signs
        inner.append(first)
      }
    }
    return inner.isEmpty ? command : String(decoding: inner, as: UTF8.self)
  }

  /// Means only itself to a shell, also without quotes. But zsh takes `=ls` for the path of `ls`.
  private static func isBare(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
    default: "-_./=:,@%+".utf8.contains(byte)
    }
  }

  /// Not a regular expression: Swift would build it anew for each command, which was most of the cost of busy sessions.
  private static let shells = ["zsh", "bash", "sh"].flatMap { ["/bin/\($0) -lc ", "/bin/\($0) -c "] }

  /// One word of a rule, so that where it ends can be seen.
  private static func quoted(_ word: String) -> String {
    !word.isEmpty && word.utf8.first != UInt8(ascii: "=") && word.utf8.allSatisfy(isBare) ? word : ClaudeSettings.shell(word)
  }

  static func window(_ minutes: Int) -> String {
    for (size, name) in [(1440, "day"), (60, "hour")] where minutes % size == 0 { return "\(minutes / size) \(name)" + (minutes == size ? "" : "s") }
    return "\(minutes) minutes"
  }

  /// Codex's turn IDs are UUIDs of version 7, which begin with their time in milliseconds.
  static func start(of turn: String, before now: Date) -> Int? {
    guard let id = UUID(uuidString: turn)?.uuid, id.6 >> 4 == 7 else { return nil }
    let time = [id.0, id.1, id.2, id.3, id.4, id.5].reduce(0) { $0 << 8 | Int($1) }
    return time > 1_500_000_000_000 && Double(time) <= now.timeIntervalSince1970 * 1000 + 1000 ? time : nil
  }

  /// "orbit/0.179.0 (Mac OS …) …" is 0.179.0.
  static func version(_ agent: String) -> String? {
    agent.split(separator: " ").first?.split(separator: "/", maxSplits: 1).dropFirst().first.map(String.init)
  }

  private static func same(_ a: String, _ b: String) -> Bool {
    guard let a = realpath(a, nil) else { return false }
    defer { free(a) }
    guard let b = realpath(b, nil) else { return false }
    defer { free(b) }
    return strcmp(a, b) == 0
  }

  static func key(_ thread: String, in folder: String) -> NativeKey {
    let text = [name, folder, thread].joined(separator: "\0")
    return NativeKey(provider: name, digest: SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined())
  }
}

private extension CodexAdapter.Row {
  /// The turn is over, or what happens in it isn't known any more.
  func rest() {
    (turn, turnStart, tools, files, rate, isCounted, from, to, done) = (nil, nil, [], [:], nil, false, nil, nil, nil)
    commands.removeAll { $0.ended == nil } // Codex gives an interrupted command no end
  }

  /// The agent's own shell commands: the newest eight that run and the last three that ended. Not those a person typed into Codex.
  func note(_ item: CodexMessage.Item, _ message: CodexMessage, _ now: Date, asked: Bool) {
    guard item.type == "commandExecution", ["agent", "unifiedExecStartup", nil].contains(item.source) else { return }
    func date(_ time: Int?) -> Date { time.map { Date(timeIntervalSince1970: Double($0) / 1000) }.flatMap { $0 < now && $0 > now - 7 * 86_400 ? $0 : nil } ?? now }
    let i = commands.firstIndex { $0.id == item.id }
    if message.method == "item/started" {
      guard i == nil, let command = item.command, !command.value.isEmpty else { return }
      commands.append(AgentCommand(id: item.id, text: ClaudeAdapter.visible(CodexAdapter.plain(command.value)), cut: command.cut, started: date(message.started), asked: asked))
      let running = commands.indices.filter { commands[$0].ended == nil }
      if running.count > 8 { commands.remove(at: running[0]) } // the newest eight
    } else if let i {
      // "declined" never ran.
      guard item.status == "completed" || item.status == "failed" else { commands.remove(at: i); return }
      commands[i].ended = max(date(message.completed), commands[i].started)
      commands[i].failed = item.status == "failed"
      let done = commands.indices.filter { commands[$0].ended != nil }
      if done.count > 3 { for i in done.sorted(by: { commands[$0].ended! < commands[$1].ended! }).dropLast(3).sorted(by: >) { commands.remove(at: i) } }
    }
  }

  func set(_ new: CodexMessage.Status, _ now: Date) {
    guard new != status else { return }
    status = new
    sent = false
    if !isActive { rest() }
    changed = true
  }
}
