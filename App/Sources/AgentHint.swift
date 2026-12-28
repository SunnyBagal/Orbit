import Foundation

/// An agent asks, but Orbit can't see what: nobody connected it, or it asks something only its own app can answer.
/// The card and the banner then say what its host knows, and offer what does help.
struct AgentHint: Equatable {
  /// "asks for permission", after the agent's name.
  let asks: String
  /// Which session, in the words of its row.
  var about: String
  /// What its host knows about it, in quotes when it is the agent's own question. Nil in Privacy mode.
  let said: String?
  /// The switch that would bring Allow and Deny here isn't on.
  let connects: Bool
  /// The button that shows it where it runs.
  let open: String?
  var explanation: String {
    connects ? "Soltro can’t see what it asks yet. Turn on Allow to read and answer such requests here."
      : "Answer it where the agent runs. Soltro can’t answer this kind for you."
  }
}

extension AgentRequestDesk {
  /// How long the closed notch stays grown for a hint. Then the badge says it.
  static let hintStays: TimeInterval = 12

  /// Rows that wait for the person without a request Orbit could answer, the newest first.
  func hints(_ hub: OrbitWorkspace) -> [(request: AgentRequest, hint: AgentHint)] {
    let asked = Set((hub.live?.requests ?? []).map(\.session))
    var live: Set<UUID> = []
    let all = hub.data.sessions.compactMap { s -> (request: AgentRequest, hint: AgentHint)? in
      guard let agent = hub.detected[s.id], agent.ended == nil, agent.state.value == .waiting, !asked.contains(s.id),
            let words = AgentWords(s.id, hub: hub) else { return nil }
      let told = hub.agents.details[s.id], said = agent.said
      guard said.map({ !$0.failed }) ?? (told?.waits == .elsewhere) else { return nil }
      // Its source hasn't answered since the screen came back. If it still asks then, it's the same hint.
      if hub.isUnheard(agent.state.source) {
        live.insert(s.id)
        return nil
      }
      let connected = told != nil, permission = said?.ask == .permission || said?.ask == nil
      // A connected agent's request arrives by itself, a moment before or after its host's word. A subagent's never does.
      if connected, permission, told?.waits != .elsewhere { return nil }
      let hint = AgentHint(asks: words.line.prefix(1).lowercased() + words.line.dropFirst(), about: words.title, said: hub.agentPrivacy || said?.words == nil || connected && said?.ask == nil ? nil : words.detail,
                           connects: !connected && permission && AgentConnectSheet.offers(agent.provider), open: hub.openTitle(s.id))
      guard hint.connects || hint.open != nil else { return nil }
      let id = hintID(s.id, since: said?.since)
      live.insert(s.id)
      return (AgentRequest(id: id, session: s.id, provider: agent.provider, kind: .other, tool: "", body: "",
                           asked: words.since ?? now(), answers: []), hint)
    }
    forgetHints(keeping: live)
    return all.sorted { $0.request.asked > $1.request.asked }
  }
}
