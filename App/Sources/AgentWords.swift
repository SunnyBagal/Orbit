import AppKit

/// What every page says about one agent: the same title, the same words and the same time, wherever it shows.
/// The time is that of its turn or its state. How long its process has run says nothing: people clear a session
/// and start another in the same place.
struct AgentWords: Equatable {
  /// Groups in the order the pages show them.
  enum Rank: Int, Comparable {
    case needsYou, working, running, yourTurn, over
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
  }

  let title: String
  /// What it does now, or did last.
  let line: String
  /// The line, unless it only repeats the state.
  var news: String? { line == state || line == "Working..." ? nil : line }
  /// The state alone, in a word or two.
  let state: String
  let rank: Rank
  /// Something works: the agent, or a job it waits for.
  let moves: Bool
  /// What the time counts, and since when. Nil when no source knows.
  let since: Date?
  let clock: String
  /// When the agent said this session began, and nothing else.
  let began: Date?
  /// When it ended. A guess when nobody saw it.
  let ended: Date?
  let guessed: Bool

  @MainActor init?(_ id: UUID, hub: OrbitWorkspace) {
    guard let agent = hub.agent(id) else { return nil }
    let told = hub.agents.details[id], hidden = hub.agentPrivacy, said = agent.said
    title = Self.title(agent, told, hub: hub)
    let jobs = said?.jobs ?? 0, state = agent.state.value
    rank = switch state {
    case .waiting: .needsYou
    case .working: .working
    case .yourTurn: agent.awaitsJobs ? .working : .yourTurn
    case .running: .running
    case .ended: .over
    }
    moves = state == .working || agent.awaitsJobs
    self.state = agent.word
    let now = hidden ? nil : told?.action ?? said?.words
    let percent = said?.progress.map { " · \($0)%" } ?? ""
    line = switch state {
    case .waiting: Self.asks(said)
    case .working: (now ?? "Working...") + percent
    case .yourTurn where agent.awaitsJobs:
      "Waiting for " + (jobs == 1 ? "1 job" : "\(jobs) jobs") + (hidden ? "" : said?.job.map { " · " + $0 } ?? "")
    case .yourTurn: now ?? agent.word
    case .running: now ?? agent.word
    case .ended: agent.word
    }
    since = switch state {
    case .working: agent.turnStarted?.value ?? said?.since
    case .waiting, .yourTurn: said?.since ?? (agent.state.source.isAgent ? agent.state.at : nil)
    case .running, .ended: nil
    }
    clock = switch rank {
    case .working where agent.awaitsJobs: "Waiting"
    case .needsYou: "Asked"
    case .yourTurn: "Finished"
    default: "Turn"
    }
    began = agent.began
    ended = agent.ended?.value
    guessed = agent.ended?.estimated == true
  }

  private static func asks(_ said: AgentSaid?) -> String {
    switch said?.ask {
    case .permission: "Asks for permission"
    case .question: "Asks a question"
    case .auth: "Asks you to sign in"
    case nil: said?.failed == true ? "Reports an error" : "Needs you"
    }
  }

  // MARK: Title

  /// The session's own title, else the name of its place, else its folder. Rows that share a bare folder add their place.
  @MainActor private static func title(_ agent: AgentSession, _ told: AgentDetails?, hub: OrbitWorkspace) -> String {
    guard !hub.agentPrivacy else { return agent.provider }
    if let own = own(agent, told) { return own }
    let bare = agent.project?.value ?? agent.provider
    guard let place = agent.said?.place, hub.detected.values.contains(where: {
      $0.id != agent.id && $0.ended == nil && ($0.project?.value ?? $0.provider) == bare && own($0, hub.agents.details[$0.id]) == nil
    }) else { return bare }
    return bare + " · " + place
  }

  private static func own(_ agent: AgentSession, _ told: AgentDetails?) -> String? {
    let dull = [agent.provider, "Claude Code", agent.project?.value, told?.project].compactMap { $0?.lowercased() }
    for title in [told?.title, agent.said?.title, agent.said?.name.map(readable)] {
      if let title, !dull.contains(title.lowercased()) { return title }
    }
    return nil
  }

  /// "agents-page" is "Agents page". A name with capitals or spaces of its own stays as it is.
  static func readable(_ name: String) -> String {
    guard !name.contains(where: { $0.isUppercase || $0.isWhitespace }) else { return name }
    let words = name.split(whereSeparator: { $0 == "-" || $0 == "_" }).joined(separator: " ")
    return words.isEmpty ? name : words.prefix(1).uppercased() + words.dropFirst()
  }

  // MARK: Time

  /// "1m 56s" of a turn or a request. Nil when no source knows when it began.
  func time(at now: Date) -> String? { since.map { WatchSession.span(now.timeIntervalSince($0)) } }

  /// For a corner of a row: exact while something runs, one unit once it rests.
  func corner(at now: Date) -> String {
    if let ended { return (guessed ? "~" : "") + Self.rough(now.timeIntervalSince(ended)) }
    guard let since else { return "" }
    let seconds = now.timeIntervalSince(since)
    return rank == .yourTurn ? Self.rough(seconds) : WatchSession.span(seconds)
  }

  /// As VoiceOver says it.
  func spokenTime(at now: Date) -> String? {
    let time = corner(at: now)
    guard !time.isEmpty else { return nil }
    if ended != nil { return "ended " + time.spokenTime + " ago" }
    switch rank {
    case .needsYou: return "asked " + time + " ago"
    case .yourTurn: return "finished " + time + " ago"
    default: return "for " + time
    }
  }

  private static func rough(_ seconds: TimeInterval) -> String {
    let n = Int(max(0, seconds))
    return n < 60 ? "\(n)s" : n < 3_600 ? "\(n / 60)m" : n < 86_400 ? "\(n / 3_600)h" : "\(n / 86_400)d"
  }

  /// On the notch's black: green works, orange needs you, the rest is quiet.
  @MainActor var ink: NSColor {
    switch rank {
    case .needsYou: NotchInk.orange
    case .working, .running: NotchInk.mint
    case .yourTurn, .over: NotchInk.quiet
    }
  }
}
