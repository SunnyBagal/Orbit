import Foundation

/// One permission request an agent is waiting on. In memory only: never saved, never logged.
struct AgentRequest: Identifiable, Equatable, Sendable {
  enum Kind: Sendable { case command, edit, other }
  enum Answer: Sendable { case deny, always, allow }
  let id: UUID // one open connection, never reused
  let session: UUID // the row's WatchSession.id
  let provider: String
  var project: String?
  let kind: Kind
  let tool: String // the agent's own name for the tool
  let body: String // the whole command, or the file it wants to change
  var place: String? // Orbit's own words on where it would land. With no answers, the reason can be here.
  var note: String? // `place`, then the agent's own words in quotes under its name, so neither can pass for the other
  let asked: Date
  var answers: Set<Answer> // empty: it can only be answered in its own app
  var always: String? // the exact rule Always would add
}

/// Tokens one agent used on one day, counted only while it was connected.
struct AgentUsageDay: Equatable, Sendable {
  let day: Date // the day's start, in the zone it was counted in
  let provider: String
  var tokens: Int
}

/// One plan limit as the agent itself reported it.
struct AgentLimit: Equatable, Sendable {
  let provider: String
  let window: String // "5 hours", "7 days"
  let used: Int // percent
  var resets: Date?
  let at: Date
}

/// What the Agents pages read and the only thing they may call.
@MainActor
protocol AgentLiveSource: AnyObject {
  var requests: [AgentRequest] { get } // oldest first
  var usage: [AgentUsageDay] { get } // the last 30 days
  var hours: [AgentUsageHour] { get } // the last 30 days, all agents together
  var limits: [AgentLimit] { get }
  var updated: Date? { get }
  /// True when it was sent. Never means the agent accepted it.
  func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool
}

extension AgentLiveSource {
  /// A source that counts only days.
  var hours: [AgentUsageHour] { [] }
}
