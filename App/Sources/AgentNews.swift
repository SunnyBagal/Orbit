import Foundation

/// One request as its adapter holds it, before it's joined to a row. In memory only.
struct AgentAsk: Equatable, Sendable {
  let id: UUID
  let key: NativeKey
  let provider: String
  var project: String?
  let kind: AgentRequest.Kind
  let tool, body: String
  var place: String? // Orbit's own words on where it would land, when that isn't simply the project
  var note: String? // the agent's own words, in quotes under its name
  let asked: Date
  var answers: Set<AgentRequest.Answer>
  var always: String?

  /// The agent's own words, so that none of them can pass for Orbit's. Nil when it said nothing.
  static func quote(_ words: String?, by agent: String) -> String? {
    guard let words else { return nil }
    // Every quote of its own becomes a single one, and two of those side by side one. What else looks like a quote is a number.
    var plain = String.UnicodeScalarView()
    for scalar in ClaudeInput.line(words).unicodeScalars {
      let new: Unicode.Scalar = "\"“”„‟‘’‛".unicodeScalars.contains(scalar) ? "'" : scalar
      if new != "'" || plain.last != "'" { plain.append(new) }
    }
    let line = AgentText(String(plain)).shown.trimmingCharacters(in: .whitespaces)
    return line.isEmpty ? nil : "\(agent) says: “\(line)”"
  }

  /// Why a card has only Open when nobody has tried Orbit's answers with this version of the agent.
  static func untried(_ agent: String, _ version: String?) -> String {
    guard let version else { return "Soltro can’t tell which version of \(agent) this is, so you can only open this." }
    return "Soltro hasn’t been tried with \(agent) \(AgentText(name: version).shown) yet, so you can only open this."
  }
}

/// One command an agent ran or runs. In memory only: never saved, never logged.
struct AgentCommand: Identifiable, Equatable, Sendable {
  let id: String // the agent's own ID of the call
  let text: String // the whole command, with hidden characters shown by their number
  var cut = false // longer than fits a note
  let started: Date
  var ended: Date? // nil while it runs
  var failed = false // the agent said so, never guessed
  var asked = false // a person was asked first, so `started` is when the agent wanted it, not when it ran
  var answered: Date? // Orbit's own yes, the only answer whose time it knows
  var took: TimeInterval? // as the agent measured it, without any wait

  /// How long it has run, or ran. The wait for an answer is no part of it, and nil means that nobody knows.
  func time(at now: Date) -> TimeInterval? {
    if ended != nil, let took { return took }
    return (asked ? answered : started).map { max(0, (ended ?? now).timeIntervalSince($0)) }
  }
}

/// What an adapter knows beyond its reports. The details and requests are everything it knows now.
struct AgentNews: Sendable {
  var details: [NativeKey: AgentDetails] = [:]
  /// Each session's running commands and the last finished ones, oldest first.
  var commands: [NativeKey: [AgentCommand]] = [:]
  var asks: [AgentAsk] = []
  var limits: [AgentLimit] = []
  var updated: Date?
  /// Tokens used since the last news.
  var spent = 0
}

/// An adapter with more to tell than a row holds. Claude Code is the first, Codex can be the next.
protocol AgentNewsAdapter: AgentAdapter {
  nonisolated var provider: String { get }
  /// Nil when nothing has changed since the last call, so the main thread stays asleep.
  func news() async -> AgentNews?
  /// The same, told whether a page shows commands now. While none does, a command alone is not news.
  func news(commands: Bool) async -> AgentNews?
  /// Sends one answer on the request's own connection, now or never. False when it wasn't sent.
  nonisolated func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool
}

extension AgentNewsAdapter {
  func news(commands: Bool) async -> AgentNews? { await news() }
}

/// The one source the Agents pages read. OrbitWorkspace owns it and gives it the news.
@MainActor
final class AgentLiveStore: AgentLiveSource {
  private var news: [AgentSource: AgentNews] = [:]
  private var adapters: [AgentSource: any AgentNewsAdapter] = [:]
  private var log: AgentUsageLog, hourLog: AgentHourLog
  /// Writes both files one after another, away from the main thread.
  private let files: DispatchQueue
  private(set) var requests: [AgentRequest] = []
  /// Nothing is answered behind a locked or sleeping screen.
  var locked: () -> Bool = { false }
  /// The row that stands for a session.
  var row: (NativeKey) -> UUID? = { _ in nil }
  /// Sources whose requests don't show now.
  var isHeld: (AgentSource) -> Bool = { _ in false }
  var onRequests: (() -> Void)?

  init(_ file: URL?) {
    let files = DispatchQueue(label: "com.sunnybagal.orbit.agent-counts", qos: .utility)
    self.files = files
    (log, hourLog) = (AgentUsageLog(file) { files.async(execute: $0) }, AgentHourLog(beside: file) { files.async(execute: $0) })
    // Old counts go at every start, even if no agent is ever connected again and nobody opens the page.
    log.trim(at: Date())
    hourLog.trim(at: Date())
  }

  var usage: [AgentUsageDay] { let now = Date(); log.trim(at: now); return log.usage(at: now) }
  var hours: [AgentUsageHour] { let now = Date(); hourLog.trim(at: now); return hourLog.usage(at: now) }
  var updated: Date? { news.values.compactMap(\.updated).max() }
  var limits: [AgentLimit] {
    let now = Date()
    return news.values.flatMap(\.limits).filter { $0.resets.map { $0 > now } ?? true }
  }

  func take(_ new: AgentNews, from adapter: any AgentNewsAdapter) {
    news[adapter.source] = new
    adapters[adapter.source] = adapter
    if new.spent > 0 {
      let now = Date()
      log.add(new.spent, adapter.provider, at: now)
      hourLog.add(new.spent, at: now)
    }
    arrange()
  }

  /// The sources were closed: nothing of theirs stays, except the days already counted.
  func clear() {
    news = [:]
    if !adapters.isEmpty { log.save(at: Date()); hourLog.save(at: Date()) }
    files.sync {} // Orbit may be quitting: what was counted is in the files first
    adapters = [:]
    arrange()
  }

  func asks(_ source: AgentSource) -> Bool { news[source]?.asks.isEmpty == false }

  /// Also when rows changed: a request shows only while it has one. False when the requests are the same as before.
  @discardableResult
  func arrange() -> Bool {
    let now: [AgentRequest] = news.filter { !isHeld($0.key) }.values.flatMap(\.asks).sorted { ($0.asked, $0.id.uuidString) < ($1.asked, $1.id.uuidString) }.compactMap { ask in
      guard let row = row(ask.key) else { return nil }
      return AgentRequest(id: ask.id, session: row, provider: ask.provider, project: ask.project, kind: ask.kind, tool: ask.tool,
                          body: ask.body, place: ask.place,
                          note: ask.place == nil && ask.note == nil ? nil : [ask.place, ask.note].compactMap { $0 }.joined(separator: " "), asked: ask.asked, answers: ask.answers, always: ask.always)
    }
    guard now != requests else { return false }
    requests = now
    onRequests?()
    return true
  }

  func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool {
    guard !locked(), let request = requests.first(where: { $0.id == id }), request.answers.contains(answer),
          let source = news.first(where: { $0.value.asks.contains { $0.id == id } })?.key, let adapter = adapters[source] else { return false }
    // Whatever comes of it, this card has had its one answer.
    let sent = adapter.answer(id, answer)
    news[source]?.asks.removeAll { $0.id == id }
    arrange()
    return sent
  }
}
