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
  /// The line, when a source said it.
  let news: String?
  /// The same with room for a sentence, never the state again.
  let detail: String
  /// Privacy mode keeps back what it does now.
  let conceals: Bool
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
    let jobs = said?.jobs ?? 0, state = agent.state.value, failed = said?.failed == true || said?.ask == nil && told?.waits == .failed
    rank = switch state {
    case .waiting: .needsYou
    case .working: .working
    case .yourTurn: agent.awaitsJobs ? .working : .yourTurn
    case .running: .running
    case .ended: .over
    }
    moves = state == .working || agent.awaitsJobs
    // Its adapter knows that it asks, and its host's words are still about the work before.
    let isElsewhere = told?.waits == .elsewhere && said?.ask == nil
    self.state = agent.word
    let now = hidden ? nil : told?.action ?? said?.words
    conceals = hidden && state == .working && (told?.action ?? said?.words) != nil
    let percent = said?.progress.map { " · \($0)%" } ?? ""
    news = switch state {
    case .waiting: Self.asks(said, failed)
    case .working: now.map { $0 + percent }
    case .yourTurn where agent.awaitsJobs:
      "Waiting for " + (jobs == 1 ? "1 job" : "\(jobs) jobs") + (hidden ? "" : said?.job.map { " · " + $0 } ?? "")
    case .yourTurn, .running: now
    case .ended: nil
    }
    line = news ?? {
      switch state {
      case .waiting: "Asks you something"
      case .working: hidden ? "Working..." : percent.isEmpty ? "Working, no details yet" : "Working" + percent
      case .yourTurn: "Turn finished"
      case .running, .ended: agent.word
      }
    }()
    // The row says that it asks, and the state is beside it. Here is what its host knows, in quotes when it is the
    // agent's own question, or what to do.
    let own = hidden || isElsewhere ? nil : said?.words
    detail = switch state {
    case .waiting: own.map { said?.ask == .question ? "“\($0)”" : $0 } ?? (failed ? "Open its \(agent.place) to see what went wrong." : "Open its \(agent.place) to see what it asks.")
    case _ where conceals: "Hidden"
    case .working: news ?? (hidden ? line : "It works, and hasn’t said on what.")
    case .yourTurn: news ?? (hidden ? line : "It hasn’t said what it did.")
    case .running: news ?? "Nothing reports yet what it does."
    case .ended: line
    }
    since = switch state {
    case .working: agent.turnStarted?.value ?? said?.since ?? told?.turnStarted.map { Date(timeIntervalSince1970: Double($0)) }
    case .waiting where isElsewhere && agent.state.source.isAgent: agent.state.at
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

  private static func asks(_ said: AgentSaid?, _ failed: Bool) -> String? {
    switch said?.ask {
    case .permission: "Asks for permission"
    case .question: "Asks a question"
    case .auth: "Asks you to sign in"
    case nil: failed ? "Reports an error" : nil
    }
  }

  // MARK: Title

  /// The session's own title, else the name of its place, else its folder. Rows that would read the same add their place.
  @MainActor private static func title(_ agent: AgentSession, _ told: AgentDetails?, hub: OrbitWorkspace) -> String {
    guard !hub.agentPrivacy else { return agent.provider }
    func plain(_ agent: AgentSession, _ told: AgentDetails?) -> String { own(agent, told) ?? agent.project?.value ?? agent.provider }
    let title = plain(agent, told)
    guard let place = agent.said?.place, hub.detected.values.contains(where: {
      $0.id != agent.id && $0.ended == nil && plain($0, hub.agents.details[$0.id]) == title
    }) else { return title }
    return title + " · " + place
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

  /// For the list: one unit, so that its times rest. The right side has the exact one.
  func brief(at now: Date) -> String {
    ended != nil ? corner(at: now) : since.map { Self.rough(now.timeIntervalSince($0)) } ?? ""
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
