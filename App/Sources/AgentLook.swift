import AppKit
import ClipCore

/// How the Agents pages draw thirty days of tokens.
enum AgentChartStyle: String, CaseIterable { case bars = "Bars", area = "Area", line = "Line" }
/// The square that moves beside a session's words while its agent works.
enum AgentEffect: String, CaseIterable {
  case halftone = "Halftone", ascii = "ASCII", blocks = "Blocks", dither = "Dither", letters = "Letters"
  case rain = "Rain", build = "Build", ripple = "Ripple", orbits = "Orbits"
  case moon = "Moon", drape = "Drape"
}
/// The mark beside a working status, and in the wing of the closed notch.
enum AgentThinking: String, CaseIterable { case orbit = "Orbit", twoMoons = "Two moons", system = "System" }

/// The look of the Agents pages. Only the names of these choices are saved. A name that is gone means the first choice.
extension OrbitWorkspace {
  var agentChart: AgentChartStyle {
    get { choice("OrbitAgentChart") ?? .bars }
    set { choose(newValue.rawValue, "OrbitAgentChart") }
  }
  var agentEffect: AgentEffect {
    get { choice("OrbitAgentEffect") ?? .halftone }
    set { choose(newValue.rawValue, "OrbitAgentEffect") }
  }
  /// The square takes the colours of the Panel Background.
  var agentSquareInks: [NSColor] { AgentSquareInk.colours(defaults?.string(forKey: PanelBackgroundStyle.defaultsKey)) }
  var agentThinking: AgentThinking {
    get { choice("OrbitAgentThinking") ?? .orbit }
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
