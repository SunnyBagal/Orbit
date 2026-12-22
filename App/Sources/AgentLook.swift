import AppKit

/// How the Agents pages draw thirty days of tokens.
enum AgentChartStyle: String, CaseIterable { case bars = "Bars", area = "Area", line = "Line" }
/// The strip that moves under a session while its agent works.
enum AgentEffect: String, CaseIterable { case dots = "Dots", wave = "Wave", lanes = "Lanes" }
/// The mark beside a working status, and in the wing of the closed notch.
enum AgentThinking: String, CaseIterable { case orbits = "Orbits", globe = "Globe", ring = "Ring" }

/// The look of the Agents pages. Only the names of these choices are saved.
extension OrbitWorkspace {
  var agentChart: AgentChartStyle {
    get { choice("OrbitAgentChart") ?? .bars }
    set { choose(newValue.rawValue, "OrbitAgentChart") }
  }
  var agentEffect: AgentEffect {
    get { choice("OrbitAgentEffect") ?? .dots }
    set { choose(newValue.rawValue, "OrbitAgentEffect") }
  }
  var agentThinking: AgentThinking {
    get { choice("OrbitAgentThinking") ?? .orbits }
    set { choose(newValue.rawValue, "OrbitAgentThinking") }
  }
  /// Privacy mode: titles, folders, commands and activity stay hidden wherever Orbit shows an agent.
  var agentPrivacy: Bool {
    get { defaults?.bool(forKey: "OrbitAgentPrivacy") ?? false }
    set { choose(newValue, "OrbitAgentPrivacy") }
  }
  private func choice<Style: RawRepresentable>(_ key: String) -> Style? where Style.RawValue == String {
    defaults?.string(forKey: key).flatMap(Style.init)
  }
  private func choose(_ value: Any, _ key: String) {
    defaults?.set(value, forKey: key)
    onChange?(true)
    onLibraryChange?(true)
  }
}

extension AgentDetails {
  /// What privacy mode leaves: the numbers and the model.
  var hidden: AgentDetails {
    var left = self
    (left.title, left.project, left.action, left.summary, left.plan, left.completed) = (nil, nil, nil, nil, nil, nil)
    return left
  }
}

extension WatchSession {
  /// The folder a detected agent works in, unless privacy mode hides it.
  @MainActor var folder: String? { OrbitWorkspace.shared.agentPrivacy ? nil : discovered?.project?.value }

  /// "1m 56s", as the Agents pages show a turn or a session.
  static func span(_ seconds: TimeInterval) -> String {
    let n = Int(max(0, seconds))
    if n < 60 { return "\(n)s" }
    if n < 3_600 { return "\(n / 60)m \(n % 60)s" }
    if n < 86_400 { return "\(n / 3_600)h \(n / 60 % 60)m" }
    return "\(n / 86_400)d \(n / 3_600 % 24)h"
  }
}
