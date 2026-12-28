import CryptoKit
import Foundation
import Security

/// Claude Code's own word on its sessions, from the hooks the person connected (ClaudeConnect).
/// Notes wait in a socket that Orbit empties on the clipboard check it makes anyway. Only a request wakes it.
/// Everything is in memory: titles, commands and file names are never saved or logged.
actor ClaudeAdapter: AgentNewsAdapter {
  /// The versions whose late answers were tried and never reached another request (T284's check).
  static let tested: Set<String> = ["2.1.355", "2.1.356", "2.1.357", "2.1.358"]
  /// The requests that ended since the last call.
  typealias Reader = (Date) -> [ClaudeTokens.Request]
  static let sessionLimit = 200, requestLimit = 32, runningLimit = 8, endedLimit = 3, commandLimit = 4000
  private static let room = 1 << 20 // bytes of notes that can wait, some thousands

  nonisolated let source = AgentSource.claude
  private nonisolated let queue = DispatchSerialQueue(label: ClaudeChannel.name, qos: .utility)
  nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

  private let folder: String?
  private let reader: @Sendable () -> Reader?
  private let projects: @Sendable () -> Bool
  private let isHelper: @Sendable (Int32) -> Bool
  private let version: @Sendable (pid_t) -> String?
  private let alive: @Sendable (AgentProcess.ID) -> Bool
  private let clock: @Sendable () -> Date
  private let wake: @Sendable () -> Void

  private var notes: ClaudeDoor?
  private var door: ClaudeDoor?
  private var tokens: Reader?
  private var spent = 0
  private var closed = false
  private var retry = Date.distantPast, tried = Date.distantPast, looked = Date.distantPast
  private var sessions: [String: Session] = [:]
  private var over: [(session: String, at: UInt64)] = []
  private var lines: [Int32: Line] = [:]
  private var limits: [AgentLimit] = []
  private var updated: Date?
  private var out: [AgentReport] = []
  private var fresh = false, freshCommands = false
  private var showing = true // folder names are on

  fileprivate struct Session {
    let key: NativeKey
    let process: AgentProcess.ID
    var state: AgentSession.State?
    var guess = false
    var failed = false // it waits because its turn ended with an error
    var elsewhere = false // it asks something that never comes as a request
    var last: UInt64 = 0 // the newest event that set the state
    var turned: UInt64 = 0 // when a subagent's prompt last changed what the row says
    var started, turn: UInt64?
    var project, title, model: String?
    var named = false // the model's own display name, which beats its ID
    var context, contextUsed: Int?
    var used = (input: 0, output: 0, cache: 0) // since Orbit first heard of it
    var rate: Double?
    var tools: [(use: String, words: String)] = []
    var done: [String] = []
    var commands: [Command] = []
    var asked: [Asked] = []
    var agents: Set<String> = [] // subagents whose prompt is open in Claude Code
    var changed = true
    struct Command { var value: AgentCommand; var isOver = false } // over: its batch is, and no end came yet
    /// A prompt for a command. Without its text only that some command waits is known.
    struct Asked { let text: String?, at: Date; var answered: Date?, isFound = false }
    var told: (facts: Facts, last: UInt64, at: Date)?

    /// What a report says, apart from its time.
    struct Facts: Equatable {
      let state: AgentSession.State?, guess: Bool, started, turn: UInt64?, project, model: String?
    }
    func facts(_ showing: Bool) -> Facts {
      Facts(state: shown, guess: guess, started: started, turn: turn, project: showing ? project : nil, model: model)
    }

    /// What the row says: the session's own state, unless one of its subagents asks.
    var shown: AgentSession.State? { agents.isEmpty ? state : .waiting }
  }

  /// One helper's connection. It carries one request, and gets at most one answer.
  private struct Line {
    let source: DispatchSourceRead
    let since: Date
    var bytes: [UInt8] = []
    var ask: AgentAsk?
    var message: ClaudeMessage?
    var place = AgentPlace.Finding() // what the card says about it
    var session = ""
    var at: UInt64 = 0
    var crowded = false // another request of this session was open at the same time
  }

  /// `projects` is the switch for folder names. `wake` is called for a request that came or went, and for nothing else.
  /// Only probes pass the rest.
  init(projects: @escaping @Sendable () -> Bool, wake: @escaping @Sendable () -> Void,
       tokens: @escaping @Sendable () -> Reader? = { nil }, folder: String? = ClaudeChannel.folder,
       isHelper: @escaping @Sendable (Int32) -> Bool = { ChatChannel.isOurs($0, ClaudeChannel.name) },
       version: @escaping @Sendable (pid_t) -> String? = ClaudeAdapter.version,
       alive: @escaping @Sendable (AgentProcess.ID) -> Bool = { $0.isCurrent },
       clock: @escaping @Sendable () -> Date = { Date() }) {
    (self.projects, self.wake, self.folder, reader) = (projects, wake, folder, tokens)
    (self.isHelper, self.version, self.alive, self.clock) = (isHelper, version, alive, clock)
  }

  // MARK: AgentAdapter

  func snapshot() -> [AgentReport]? {
    open()
    drain()
    guard notes != nil else { return nil }
    out = []
    return sessions.keys.sorted().compactMap { report($0) }
  }

  func changes() -> [AgentReport] {
    if projects() != showing {
      showing.toggle()
      fresh = true
      for id in sessions.keys { sessions[id]!.changed = true }
    }
    open()
    drain()
    count()
    look()
    let now = clock()
    for id in sessions.keys.sorted() where sessions[id]!.changed {
      let session = sessions[id]!, facts = session.facts(showing)
      if let told = session.told, told.facts == facts {
        if told.last == session.last { sessions[id]!.changed = false; continue } // only its details changed
        // The same again. It still counts against what others say, but a busy session says it many times a second.
        if now >= told.at, now < told.at + 2 { continue }
      }
      sessions[id]!.told = (facts, session.last, now)
      if let report = report(id) { out.append(report) }
    }
    defer { out = [] }
    return out
  }

  func news() -> AgentNews? { tell(commands: false) }
  // Async like the protocol's own version, or callers would get that one instead.
  func news(commands: Bool) async -> AgentNews? { tell(commands: commands) }

  private func tell(commands: Bool) -> AgentNews? {
    guard fresh || commands && freshCommands else { return nil }
    fresh = false
    if commands { freshCommands = false }
    var news = AgentNews(asks: lines.values.compactMap { shown($0) }, limits: limits, updated: updated, spent: spent)
    spent = 0
    for session in sessions.values {
      news.details[session.key] = details(session)
      if commands, !session.shownCommands.isEmpty { news.commands[session.key] = session.shownCommands }
    }
    return news
  }

  /// Only for probes: a session's commands without asking for news.
  func commands(_ session: String) -> [AgentCommand] { sessions[session]?.shownCommands ?? [] }

  func close() async {
    closed = true
    for fd in Array(lines.keys) { hangUp(fd) }
    door?.close()
    notes?.close()
    (door, notes, tokens) = (nil, nil, nil)
    (sessions, over, limits, out) = ([:], [], [], [])
  }

  // MARK: The two ways in

  /// Opens them on the first check, and again when another copy of Orbit had them. It never waits.
  private func open() {
    let now = clock()
    guard !closed, notes == nil, now >= retry, let folder else { return }
    retry = now + 5
    guard let notes = ClaudeDoor(folder, ClaudeChannel.notes(in: folder), SOCK_DGRAM, room: Self.room) else { return }
    guard let door = ClaudeDoor(folder, ClaudeChannel.requests(in: folder), SOCK_STREAM, room: 0) else { return notes.close() }
    (self.notes, self.door) = (notes, door)
    door.listen(on: queue) { [weak self] in self?.assumeIsolated { $0.accept() } }
  }

  /// Reads the notes that wait, at most as much as fits there at once. What comes meanwhile is for the next check.
  /// No note has ever woken Orbit.
  private func drain() {
    guard let notes else { return }
    var room = [UInt8](repeating: 0, count: ClaudeMessage.noteLimit + 1), waiting: [ClaudeMessage] = [], total = 0
    while total < Self.room {
      let count = recv(notes.fd, &room, room.count, MSG_DONTWAIT)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { break }
      total += max(count, 64)
      if count <= ClaudeMessage.noteLimit, let message = ClaudeMessage(Array(room.prefix(count))), message.event != .asks { waiting.append(message) }
    }
    for message in waiting.sorted(by: { $0.at < $1.at }) { take(message) }
    if total > Self.room / 4 { doubt() }
  }

  /// The tokens of the requests that ended since the last check.
  private func count() {
    let now = clock()
    guard !closed else { return }
    if tokens == nil, now >= tried + 5 {
      tried = now
      tokens = reader()
    }
    for request in tokens?(now) ?? [] {
      spent += request.input + request.output
      updated = now
      fresh = true
      guard var session = sessions[request.session] else { continue }
      session.used = (session.used.input + request.input, session.used.output + request.output, session.used.cache + request.cache)
      if session.turn != nil, let rate = request.rate { session.rate = rate }
      sessions[request.session] = session
    }
  }

  /// So many notes waited that some may have been lost, as behind a long lock. What a session did last isn't known.
  private func doubt() {
    for id in sessions.keys {
      sessions[id]!.state = .running
      sessions[id]!.tools = []
      sessions[id]!.agents = []
      sessions[id]!.turn = nil
      sessions[id]!.last = stamp(clock())
      sessions[id]!.changed = true
    }
    for fd in Array(lines.keys) { hangUp(fd) }
    fresh = true
  }

  private func accept() {
    guard let door else { return }
    let fd = Darwin.accept(door.fd, nil, nil)
    guard fd >= 0 else {
      // Without a free file number the door would stay ready and spin, so it closes instead.
      if ![EAGAIN, EINTR, ECONNABORTED].contains(errno) { door.close() }
      return
    }
    ChatChannel.prepare(fd)
    guard isHelper(fd) else { Darwin.close(fd); return }
    if lines.count >= Self.requestLimit {
      // One that never said what it wants makes room. A real request is never pushed out.
      guard let idle = lines.filter({ $0.value.ask == nil }).min(by: { $0.value.since < $1.value.since })?.key else { Darwin.close(fd); return }
      hangUp(idle)
    }
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self] in self?.assumeIsolated { $0.read(fd) } }
    source.setCancelHandler { Darwin.close(fd) }
    lines[fd] = Line(source: source, since: clock())
    source.activate()
  }

  private func read(_ fd: Int32) {
    guard var line = lines[fd] else { return }
    var room = [UInt8](repeating: 0, count: 32 * 1024)
    let count = Darwin.read(fd, &room, room.count)
    if count < 0, errno == EAGAIN || errno == EINTR { return }
    // Its helper has gone, or says more than its one request.
    guard count > 0, line.ask == nil else { return hangUp(fd) }
    line.bytes += room.prefix(count)
    guard line.bytes.count >= 4 else { lines[fd] = line; return }
    let length = line.bytes.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
    guard (1...ClaudeMessage.askLimit).contains(length), line.bytes.count <= 4 + length else { return hangUp(fd) }
    guard line.bytes.count == 4 + length else { lines[fd] = line; return }
    drain() // an answer given in the terminal comes before this request
    guard let message = ClaudeMessage(Array(line.bytes.dropFirst(4))), message.event == .asks, let id = take(message),
          sessions[id]!.last == message.at else { return hangUp(fd) }
    line.bytes = []
    line.place = Self.place(message)
    line.ask = ask(message, sessions[id]!, line.place)
    (line.message, line.session, line.at) = (message, id, message.at)
    let others = lines.filter { $0.value.ask != nil && $0.value.session == id }.keys
    line.crowded = !others.isEmpty || !sessions[id]!.agents.isEmpty
    for other in others { lines[other]!.crowded = true }
    lines[fd] = line
    fresh = true
    wake()
  }

  /// Closes one connection. Its helper then ends without an answer, so Claude Code's own prompt stays.
  private func hangUp(_ fd: Int32) {
    guard let line = lines.removeValue(forKey: fd) else { return }
    line.source.cancel()
    if line.ask != nil { fresh = true; wake() }
  }

  nonisolated func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool {
    queue.sync { assumeIsolated { $0.send(id, answer) } }
  }

  private func send(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool {
    drain() // the person may have answered in the terminal a moment ago
    guard let (fd, line) = lines.first(where: { $0.value.ask?.id == id }), shown(line)?.answers.contains(answer) == true else { return false }
    // A link can lead elsewhere since the card came, and the project can be another folder.
    if answer != .deny, let message = line.message, case let now = Self.place(message).since(line.place.project), now != line.place {
      lines[fd]!.place = now
      lines[fd]!.ask!.place = now.words
      (lines[fd]!.ask!.answers, lines[fd]!.ask!.always) = ([], nil)
      fresh = true
      wake()
      return false
    }
    let byte = switch answer {
    case .deny: ClaudeAnswer.deny.rawValue
    case .always: ClaudeAnswer.always.rawValue
    case .allow: ClaudeAnswer.allow.rawValue
    }
    let now = clock(), sent = Darwin.send(fd, [byte], 1, 0) == 1
    if sent, answer != .deny, let i = sessions[line.session]?.asked.firstIndex(where: { $0.at == Self.date(line.at) }) {
      sessions[line.session]!.asked[i].answered = now
      sessions[line.session]!.settle()
      freshCommands = true
    }
    if sent, sessions[line.session]?.state == .waiting, !lines.contains(where: { $0.key != fd && $0.value.session == line.session && $0.value.ask != nil }) {
      sessions[line.session]!.state = .working
      sessions[line.session]!.guess = true // sent, which doesn't prove that Claude Code took it
      sessions[line.session]!.last = max(stamp(clock()), line.at + 1)
      sessions[line.session]!.changed = true
    }
    hangUp(fd)
    return sent
  }

  // MARK: Events

  /// Returns the session's ID when the message counts.
  @discardableResult
  private func take(_ message: ClaudeMessage) -> String? {
    let id = message.session, now = stamp(clock())
    let process = AgentProcess.ID(pid: message.pid, birth: message.birth)
    guard message.at >= message.birth, message.at <= now + 1_000_000,
          !over.contains(where: { $0.session == id && $0.at >= message.at }) else { return nil }
    if let known = sessions[id], known.process != process {
      guard process.birth > known.process.birth || !alive(known.process) else { return nil }
      sessions[id] = nil // resumed in a new process
    }
    if sessions[id] == nil {
      guard message.event != .ended, sessions.count < Self.sessionLimit, alive(process) else { return nil }
      sessions[id] = Session(key: Self.key(id), process: process)
      // One process has one session at a time, so an older one was left.
      for (other, session) in sessions where other != id && session.process == process {
        if session.last > message.at { sessions[id] = nil; return nil }
        leave(other, at: message.at)
      }
    }
    var session = sessions[id]!
    defer { sessions[id]?.changed = true; (fresh, freshCommands) = (true, true) }
    updated = clock()
    if let agent = message.agent {
      // A subagent's work isn't the session's. Only its prompt counts, and any later event ends that.
      let before = session.shown
      if message.event == .waits {
        session.agents.insert(agent)
        for (fd, line) in lines where line.session == id && !line.crowded {
          lines[fd]!.crowded = true
          if line.ask != nil { wake() } // its buttons go now, not at the next news
        }
      } else {
        session.agents.remove(agent)
      }
      // Newer than what it replaces, or the store would keep the old one.
      if session.shown != before { session.turned = max(message.at, session.last + 1, session.turned + 1) }
      sessions[id] = session
      return id
    }
    session.learn(message)
    if message.event == .status {
      learn(message)
      sessions[id] = session
      return id
    }
    if message.event == .tool, let use = message.use, let words = message.action, !session.done.contains(use),
       message.at >= session.turn ?? 0 {
      session.tools = (session.tools + [(use, words)]).suffix(16)
      if let body = message.body { session.run(use, body, cut: message.cut, at: Self.date(message.at)) }
      session.settle() // its prompt can be here before it
    }
    if [.toolDone, .toolFailed, .toolGone].contains(message.event), let use = message.use {
      session.end(use, message.event, at: Self.date(message.at), took: message.took)
      session.tools.removeAll { $0.use == use }
      session.done = (session.done + [use]).suffix(16)
    }
    // A reminder of a prompt that is known says nothing new.
    if message.event == .asks && message.tool == "Bash" || message.event == .waits && message.at > session.last && session.state != .waiting {
      session.asked = (session.asked + [.init(text: message.body.map(Self.visible), at: Self.date(message.at))]).suffix(16)
      session.settle()
    }
    if message.event == .batchDone { session.batchDone(Self.date(message.at)) }
    guard message.at > session.last else { sessions[id] = session; return id }
    session.last = message.at
    session.guess = false
    if ![.compacted, .agentDone].contains(message.event) {
      // A reminder of a request that came says nothing new, not even once that one has gone.
      session.elsewhere = message.event == .waits && (session.elsewhere || session.failed || session.state != .waiting)
      session.failed = message.event == .turnFailed
    }
    switch message.event {
    case .started:
      session.state = .yourTurn
      session.started = message.at
      session.rest()
      session.commands = []
    case .prompt:
      session.rest()
      (session.state, session.turn) = (.working, message.at)
    case .tool, .toolDone, .toolFailed, .toolGone, .batchDone: session.state = .working
    case .asks, .waits: session.state = .waiting
    case .turnDone:
      session.state = .yourTurn
      let agents = session.agents // one in the background can still ask
      session.rest()
      session.agents = agents
    case .interrupted:
      session.state = .yourTurn
      session.rest()
    case .turnFailed:
      session.state = .waiting
      session.rest()
    case .ended:
      sessions[id] = session
      leave(id, at: message.at)
      return nil
    case .compacted, .agentDone, .status: break
    }
    sessions[id] = session
    // The next event of a session ends its card. A reminder of the same prompt isn't one.
    if message.event != .asks, message.event != .waits {
      for (fd, line) in lines where line.session == id && line.at < message.at { hangUp(fd) }
    }
    return id
  }

  /// The session is over: Claude Code said so, or its process has another one or is gone.
  private func leave(_ id: String, at: UInt64, guess: Bool = false) {
    guard let session = sessions.removeValue(forKey: id) else { return }
    over = (over + [(id, at)]).suffix(64)
    let end = Fact(value: Self.date(at), source: source, at: Self.date(at), estimated: guess)
    out.append(AgentReport(provider: Self.name, key: session.key, process: session.process,
                           state: Fact(value: .ended, source: source, at: end.at, estimated: guess), ended: end))
    for (fd, line) in lines where line.session == id { hangUp(fd) }
    fresh = true
  }

  /// Ends what no event will: a process that was killed. Every 5 seconds at most, on a check Orbit makes anyway.
  private func look() {
    let now = clock()
    guard now >= looked + 5 || now < looked else { return }
    looked = now
    for (id, session) in sessions where !alive(session.process) { leave(id, at: stamp(now), guess: true) }
  }

  private func learn(_ message: ClaudeMessage) {
    let at = Self.date(message.at)
    for (name, window) in [("5 hours", message.fiveHours), ("7 days", message.sevenDays)] {
      guard let window else { continue }
      let old = limits.firstIndex { $0.window == name }
      if let old, limits[old].at > at { continue }
      let new = AgentLimit(provider: Self.name, window: name, used: Int(window.used),
                           resets: window.resets > 0 && window.resets < 32_503_680_000 ? Date(timeIntervalSince1970: Double(window.resets)) : nil, at: at)
      if let old { limits[old] = new } else { limits.append(new) }
    }
  }

  // MARK: What it says

  private func report(_ id: String) -> AgentReport? {
    guard let session = sessions[id] else { return nil }
    sessions[id]!.changed = false
    let at = Self.date(max(session.last, session.turned, session.process.birth))
    func fact(_ text: String?) -> Fact<String>? { text.map { Fact(value: $0, source: source, at: at) } }
    func fact(_ time: UInt64?) -> Fact<Date>? { time.map { Fact(value: Self.date($0), source: source, at: Self.date($0)) } }
    return AgentReport(provider: Self.name, key: session.key, process: session.process,
                       state: Fact(value: session.shown ?? .running, source: source, at: at, estimated: session.guess || session.shown == nil),
                       started: fact(session.started), turnStarted: fact(session.turn),
                       project: showing ? fact(session.project) : nil, model: fact(session.model))
  }

  private func details(_ session: Session) -> AgentDetails {
    let project = showing ? session.project : nil
    var details = AgentDetails()
    details.title = session.title ?? project
    details.project = project
    details.model = session.model
    details.action = session.tools.last?.words
    details.context = session.context
    details.contextUsed = session.contextUsed
    details.turnStarted = session.turn.map { Int($0 / 1_000_000) }
    if session.used.output > 0 { (details.input, details.output, details.cache) = (session.used.input, session.used.output, session.used.cache) }
    details.rate = session.rate
    if !session.agents.isEmpty || session.elsewhere { details.waits = .elsewhere } else if session.failed { details.waits = .failed }
    return details
  }

  /// Where it would land. A command works in its folder, an edit on its file.
  private static func place(_ message: ClaudeMessage) -> AgentPlace.Finding {
    switch kind(message) {
    case .command: AgentPlace.look([message.folder].compactMap { $0 }, runs: true, project: message.root)
    case .edit: AgentPlace.look([message.body].compactMap { $0 }, runs: false, project: message.root)
    case .other: AgentPlace.Finding()
    }
  }

  private static func kind(_ message: ClaudeMessage) -> AgentRequest.Kind {
    switch message.tool {
    case "Bash": .command
    case "Edit", "Write", "NotebookEdit": .edit
    default: .other
    }
  }

  private func ask(_ message: ClaudeMessage, _ session: Session, _ place: AgentPlace.Finding) -> AgentAsk {
    let tool = message.tool ?? "", body = message.body ?? "", kind = Self.kind(message)
    let words = [place.words, message.background ? "Runs in the background." : nil].compactMap { $0 }
    var ask = AgentAsk(id: UUID(), key: session.key, provider: Self.name, project: session.project, kind: kind,
                       tool: ClaudeInput.line(tool), body: body.isEmpty ? ClaudeInput.line(tool) : Self.visible(body),
                       place: words.isEmpty ? nil : words.joined(separator: " "), note: AgentAsk.quote(message.note, by: Self.name), asked: Self.date(message.at), answers: [])
    guard kind != .other else { return ask }
    let version = version(message.pid), isTested = version.map(Self.tested.contains) == true
    if !isTested { ask.place = (words + [AgentAsk.untried("Claude Code", version)]).joined(separator: " ") }
    guard isTested, place.isInside, message.whole, !message.cut, Self.isPlain(body),
          alive(AgentProcess.ID(pid: message.pid, birth: message.birth)) else { return ask }
    ask.answers = [.deny, .allow]
    if let rule = message.rule, rule.tool == tool, let reach = rule.place.words(message.reach) {
      let words = AgentText(name: "\(rule.tool)(\(rule.content))")
      guard words.isPlain else { return ask } // its reach stands behind it, and has to be clear
      ask.answers.insert(.always)
      ask.always = words.shown + ", " + reach
    }
    return ask
  }

  private func shown(_ line: Line) -> AgentAsk? {
    guard var ask = line.ask else { return nil }
    if !showing { ask.project = nil }
    if line.crowded { (ask.answers, ask.always) = ([], nil) }
    return ask
  }

  /// The whole of it can be read at a glance, as it is.
  static func isPlain(_ text: String) -> Bool { AgentText(text).isPlain }
  static func visible(_ text: String) -> String { AgentText(text).shown }

  /// "claude-opus-5-5" is "Opus 5.5". Anything of another shape stays as it is.
  static func modelName(_ id: String) -> String {
    guard let match = id.wholeMatch(of: /claude-([a-z]+)-(\d{1,2})(?:-(\d{1,2}))?(?:-\d{8})?(?:\[.*\])?/) else { return id }
    return match.1.capitalized + " " + match.2 + (match.3.map { "." + $0 } ?? "")
  }

  nonisolated let provider = ClaudeAdapter.name
  static let name = "Claude"
  private static func date(_ stamp: UInt64) -> Date { Date(timeIntervalSince1970: Double(stamp) / 1_000_000) }
  private func stamp(_ date: Date) -> UInt64 { UInt64(max(0, date.timeIntervalSince1970) * 1_000_000) }

  /// Session IDs are unique on their own, so the folder isn't part of it.
  static func key(_ session: String) -> NativeKey { NativeKey(provider: name, digest: SHA256.hash(data: Data((name + "\n" + session).utf8)).map { String(format: "%02x", $0) }.joined()) }

  /// The version of the running program, from the part its maker signed. The name of its folder proves nothing.
  /// Nil for any other program, and for Claude Code from npm, which runs in Node.
  @Sendable static func version(_ pid: pid_t) -> String? { version(pid, by: ChatChannel.requirement("com.anthropic.claude-code", team: "Q6L2SF6YDW")) }

  static func version(_ pid: pid_t, by rule: String) -> String? {
    var file: SecStaticCode?, found: CFDictionary?
    // The second check covers the Info.plist that has the number, and leaves out the 80 MB of code that the first one saw run.
    guard let code = ChatChannel.program(pid), ChatChannel.matches(code, rule),
          SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
          SecStaticCodeCheckValidity(file, SecCSFlags(rawValue: kSecCSDoNotValidateExecutable | kSecCSDoNotValidateResources), nil) == errSecSuccess,
          SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &found) == errSecSuccess,
          let info = (found as? [String: Any])?[kSecCodeInfoPList as String] as? [String: Any] else { return nil }
    return info["CFBundleShortVersionString"] as? String
  }
}

private extension ClaudeAdapter.Session {
  /// Between turns nothing runs. A command whose end never came is neither ok nor failed, so it goes.
  mutating func rest() {
    (turn, tools, agents, rate, asked) = (nil, [], [], nil, [])
    commands.removeAll { $0.value.ended == nil }
  }

  var shownCommands: [AgentCommand] { commands.filter { !$0.isOver }.map(\.value) }

  mutating func run(_ use: String, _ body: String, cut: Bool, at: Date) {
    guard !commands.contains(where: { $0.value.id == use }) else { return }
    let text = ClaudeAdapter.visible(body), long = text.count > ClaudeAdapter.commandLimit
    commands.append(Command(value: AgentCommand(id: use, text: long ? String(text.prefix(ClaudeAdapter.commandLimit)) : text, cut: cut || long, started: at)))
    let running = commands.filter { $0.value.ended == nil }
    if running.count > ClaudeAdapter.runningLimit { commands.removeAll { $0.value.id == running[0].value.id } }
  }

  /// A command somebody was asked about counts from the answer. Claude Code doesn't say which call a prompt is for, so its
  /// text has to. Two that read the same have no time, and nor has any that may be the one when the text says nothing.
  mutating func settle() {
    var found: [Int: [Date?]] = [:]
    for a in asked.indices.filter({ asked[$0].text != nil }) + asked.indices.filter({ asked[$0].text == nil }) {
      let ask = asked[a]
      let open = commands.indices.filter { commands[$0].value.started <= ask.at && commands[$0].value.ended.map { $0 > ask.at } ?? true }
      let same = open.filter { i in
        ask.text.map { let c = commands[i].value; return c.cut ? $0.utf8.starts(with: c.text.utf8) : $0.utf8.elementsEqual(c.text.utf8) } ?? false
      }
      if !same.isEmpty { asked[a].isFound = true }
      // One whose command was here and has gone is about no other.
      if same.isEmpty, ask.isFound { continue }
      for i in same.isEmpty ? open.filter({ found[$0] == nil }) : same { found[i, default: []].append(same.count == 1 ? ask.answered : nil) }
    }
    for (i, answers) in found {
      commands[i].value.asked = true
      commands[i].value.answered = answers.count == 1 ? answers[0] : nil
    }
  }

  mutating func end(_ use: String, _ event: ClaudeEvent, at: Date, took: UInt64?) {
    guard let i = commands.firstIndex(where: { $0.value.id == use && $0.value.ended == nil }) else { return }
    if event == .toolGone { commands.remove(at: i); return }
    commands[i].isOver = false
    commands[i].value.ended = at
    commands[i].value.took = took.map { Double($0) / 1000 }
    commands[i].value.failed = event == .toolFailed
    let ended = commands.filter { $0.value.ended != nil }.sorted { $0.value.ended! < $1.value.ended! }
    if ended.count > ClaudeAdapter.endedLimit { commands.removeAll { $0.value.id == ended[0].value.id } }
  }

  /// Every tool of the batch is settled, the refused ones too. An end can still be on its way.
  mutating func batchDone(_ at: Date) {
    tools = []
    commands.removeAll { $0.isOver }
    for i in commands.indices where commands[i].value.ended == nil && commands[i].value.started <= at { commands[i].isOver = true }
  }

  mutating func learn(_ message: ClaudeMessage) {
    func text(_ value: String?) -> String? { value.map { ClaudeInput.line($0).trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 } }
    title = text(message.title) ?? title
    project = text(message.project) ?? project
    if let name = text(message.model) {
      if message.event == .status { (model, named) = (name, true) } else if !named { model = ClaudeAdapter.modelName(name) }
    }
    func count(_ value: UInt64?) -> Int? { value.flatMap { (1...1_000_000_000_000).contains($0) ? Int($0) : nil } }
    context = count(message.context) ?? context
    contextUsed = count(message.contextUsed) ?? contextUsed
  }
}

extension ClaudeRule.Place {
  /// Exactly how far the rule reaches. Nil when Orbit can't say, and then there is no Always.
  func words(_ reach: ClaudeReach?) -> String? {
    switch self {
    case .session: "for this session"
    // Kept in the main checkout, also when a worktree asked. Each folder and worktree of the repository follows it.
    case .localSettings: reach.map { $0 == .repository ? "in this whole Git repository and all its worktrees, for you" : "in sessions started in this folder, for you" }
    case .projectSettings: nil // where it goes hasn't been tried
    case .userSettings: "in every project that uses this Claude Code folder"
    }
  }
}

/// A socket of Orbit's own in the private folder. Its actor alone uses it.
final class ClaudeDoor {
  let fd: Int32
  private let path: String
  private let id: ino_t
  private var source: DispatchSourceRead?
  private var isOpen = true

  /// Nil when the folder isn't private, or something else has the place.
  init?(_ folder: String, _ path: String, _ type: Int32, room: Int) {
    let new = path + ".new"
    guard mkdir(folder, 0o700) == 0 || errno == EEXIST, ChatChannel.isPrivateFolder(folder),
          Self.isFree(path, type), Self.isFree(new, type) else { return nil }
    unlink(new)
    guard let fd = ChatChannel.open(new, type: type, with: { bind($0, $1, $2) }) else { return nil }
    var size = Int32(room)
    // Renamed only once it's ready: a helper that sees the name can use it. This also replaces a leftover.
    guard room == 0 || setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4) == 0, chmod(new, 0o600) == 0,
          type != SOCK_STREAM || Darwin.listen(fd, 32) == 0,
          let id = ChatChannel.socketID(new), rename(new, path) == 0 else { Darwin.close(fd); unlink(new); return nil }
    (self.fd, self.path, self.id) = (fd, path, id)
  }

  /// Nothing there, or a socket of ours that nobody listens to any more.
  private static func isFree(_ path: String, _ type: Int32) -> Bool {
    var info = stat()
    if lstat(path, &info) != 0 { return errno == ENOENT }
    guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK else { return false }
    guard let fd = ChatChannel.open(path, type: type, with: { connect($0, $1, $2) }) else { return errno == ECONNREFUSED }
    Darwin.close(fd)
    return false
  }

  func listen(on queue: DispatchQueue, _ handler: @escaping @Sendable () -> Void) {
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler(handler: handler)
    source.setCancelHandler { [fd] in Darwin.close(fd) }
    self.source = source
    source.activate()
  }

  func close() {
    guard isOpen else { return }
    isOpen = false
    if ChatChannel.socketID(path) == id { unlink(path) } // never another copy's
    if let source { source.cancel() } else { Darwin.close(fd) }
  }

  deinit { close() }
}
