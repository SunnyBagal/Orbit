import AppKit

/// What the person did with the requests an agent waits on, shared by the card and the banner.
/// In memory only, and forgotten with the request.
@MainActor
final class AgentRequestDesk {
  enum Phase: Equatable { case asks, sent, failed }
  struct Item: Equatable {
    let request: AgentRequest
    let phase: Phase
    /// How many wait, this one included.
    var count: Int
    /// Privacy mode hides what it is about.
    let covered: Bool
    /// Set when Orbit knows that an agent asks, but not what.
    var hint: AgentHint?
    /// The title of its row, which says which of two panes asks. Nil when nothing but the agent's name is known.
    var title: String?

    /// Which one asks, after the agent's name: the title in quotes, as it can be anybody's words, then the project.
    var who: String? {
      guard !covered else { return nil }
      guard let title, title != request.project else { return request.project }
      let project = request.project.flatMap { title.hasPrefix($0 + " · ") ? nil : $0 }
      return [title.quoted, project].compactMap { $0 }.joined(separator: " · ")
    }

    /// The same but for the title of its row and how many wait behind it, which can change at any time. Then there is nothing
    /// new to agree to, and the buttons stay: a press on them, their first moment and the keyboard's place go on.
    func asksTheSame(as other: Item) -> Bool {
      var same = other
      (same.title, same.count) = (title, count)
      if let hint { same.hint?.about = hint.about }
      return self == same
    }
  }

  static let armDelay: TimeInterval = 0.5
  static let sentStays: TimeInterval = 1.2
  /// Longer, as it asks for something: the answer has to be given elsewhere.
  static let unsentStays: TimeInterval = 4
  /// Only probes replace this.
  var now: () -> Date = { Date() }
  /// Something here changed without the source: the pages look again.
  var changed: (() -> Void)?
  private var phases: [UUID: Phase] = [:]
  private var uncovered: Set<UUID> = []
  private var announced: Set<UUID> = []
  /// One ID for each time a row asks, so it is spoken once and can be put aside. `seen` is when Orbit first knew.
  private var hinted: [UUID: (id: UUID, since: Date?, seen: Date)] = [:]
  /// The answer just sent, which stays for a moment even when its source has already let it go.
  private var sent: (request: AgentRequest, at: Date)?
  /// The answer that didn't go out. Its source has mostly let the request go, and nobody may take that for a yes or a no.
  private var unsent: (request: AgentRequest, at: Date)?

  /// The oldest request that still waits, else the newest agent that asks something Orbit can't answer.
  /// The closed notch wants only `fresh` ones of those.
  func item(_ hub: OrbitWorkspace, fresh: Bool = false) -> Item? {
    if var item = item(hub.live, privacy: hub.agentPrivacy) {
      item.title = AgentWords(item.request.session, hub: hub)?.title
      if item.title == item.request.provider { item.title = nil }
      return item
    }
    let hints = hints(hub).filter { !fresh || hintLeft($0.request) > 0 }
    // The page offers first what a switch would bring here.
    let first = fresh ? hints.first : hints.first { $0.hint.connects } ?? hints.first
    return first.map { Item(request: $0.request, phase: .asks, count: hints.count, covered: false, hint: $0.hint) }
  }

  func hintID(_ row: UUID, since: Date?) -> UUID {
    if let old = hinted[row], old.since == since { return old.id }
    let new = (id: UUID(), since: since, seen: now())
    hinted[row] = new
    announced.subtract(announced.filter { id in !hinted.values.contains { $0.id == id } && phases[id] == nil })
    return new.id
  }
  func forgetHints(keeping rows: Set<UUID>) { hinted = hinted.filter { rows.contains($0.key) } }
  /// Seconds the closed notch still shows it. One that had waited for a minute when Orbit found it is no news.
  func hintLeft(_ request: AgentRequest) -> TimeInterval {
    guard let hint = hinted[request.session], hint.seen.timeIntervalSince(request.asked) < 60 else { return 0 }
    return max(0, Self.hintStays - now().timeIntervalSince(hint.seen))
  }

  func item(_ live: AgentLiveSource?, privacy: Bool) -> Item? {
    let requests = live?.requests ?? [], ids = Set(requests.map(\.id))
    phases = phases.filter { ids.contains($0.key) }
    uncovered.formIntersection(ids)
    announced.formIntersection(ids.union(hinted.values.map(\.id)))
    if let sent, now().timeIntervalSince(sent.at) < Self.sentStays {
      return Item(request: sent.request, phase: .sent, count: 1, covered: privacy)
    }
    sent = nil
    if let unsent, now().timeIntervalSince(unsent.at) >= Self.unsentStays { self.unsent = nil }
    let waiting = requests.filter { phases[$0.id] != .sent }
    guard let first = waiting.first else {
      // Never in place of a request that waits.
      return unsent.map { Item(request: $0.request, phase: .failed, count: 1, covered: privacy) }
    }
    if first.id != unsent?.request.id { unsent = nil }
    return Item(request: first, phase: phases[first.id] ?? .asks, count: waiting.count,
                covered: privacy && !uncovered.contains(first.id))
  }

  func waits(_ live: AgentLiveSource?) -> Bool { live?.requests.contains { phases[$0.id] != .sent } == true }

  func answer(_ request: AgentRequest, _ answer: AgentRequest.Answer, _ live: AgentLiveSource?) {
    // Only for what the person read: the same request can say something else by now, wherever the button still is.
    guard let live, live.requests.contains(request), phases[request.id] == nil, request.answers.contains(answer) else { return }
    // Before the call: the source may drop the request, and look here again, inside it.
    phases[request.id] = .sent
    sent = (request, now())
    unsent = nil
    if live.answer(request.id, answer) {
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.sentStays + 0.05) { [weak self] in self?.changed?() }
    } else {
      sent = nil
      phases[request.id] = .failed
      // A Codex card that was answered in the terminal just goes.
      if request.provider == ClaudeAdapter.name { unsent = (request, now()) }
      DispatchQueue.main.asyncAfter(deadline: .now() + Self.unsentStays + 0.05) { [weak self] in self?.changed?() }
    }
    changed?()
  }

  func uncover(_ id: UUID) {
    uncovered.insert(id)
    changed?()
  }

  /// True once for each request, so it is spoken once whatever shows it.
  func announces(_ id: UUID) -> Bool { announced.insert(id).inserted }
}

extension AgentRequest {
  var question: String {
    switch kind {
    case .command: "Run command?"
    case .edit: "Edit file?"
    case .other: "Use \(tool.visible)?"
    }
  }
  /// "Run command · npm run build".
  var line: String { lineAsWritten.visible }
  /// The same before its hidden characters are made to show.
  var lineAsWritten: String {
    switch kind {
    case .command: "Run command · " + body
    case .edit: "Edit file · " + body
    case .other: tool + " · " + body
    }
  }
  /// The place it is about. Never the command.
  func spoken(_ hint: AgentHint) -> String { [provider + " " + hint.asks, hint.about == provider ? nil : hint.about].compactMap { $0 }.joined(separator: ", ") }
  func spoken(_ who: String?, covered: Bool) -> String {
    covered ? provider + " needs permission" : [provider + " needs permission", question, who].compactMap { $0 }.joined(separator: ", ")
  }
}

extension String {
  /// In quotes that nothing in it can close.
  var quoted: String { "“" + visible.map { "\"“”„‟".contains($0) ? "'" : String($0) }.joined() + "”" }

  /// What a command really says: a character that can't be seen, or that reorders the others, shows as its number.
  var visible: String {
    guard unicodeScalars.contains(where: Self.hides) else { return self }
    return unicodeScalars.reduce(into: "") { text, scalar in
      if Self.hides(scalar) { text += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}" } else { text.unicodeScalars.append(scalar) }
    }
  }
  private static func hides(_ scalar: Unicode.Scalar) -> Bool {
    if scalar == "\n" || scalar == "\t" || scalar == " " { return false }
    switch scalar.properties.generalCategory {
    case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .unassigned, .surrogate: return true
    default: return scalar.properties.isDefaultIgnorableCodePoint
    }
  }
}

/// The buttons of one request. They belong to that request for good: when another takes its place, new ones are made,
/// so a press that began on the old one can never answer the new.
@MainActor
final class AgentRequestButtons {
  let deny, always, allow, show, open, connect: StudyButton

  init(_ item: AgentRequestDesk.Item, hub: OrbitWorkspace, open run: @escaping (UUID) -> Void,
       connect turnOn: @escaping (String) -> Void = { _ in }) {
    let request = item.request, desk = hub.desk, shown = desk.now()
    func button(_ title: String, _ look: StudyButton.Look = .notchCircle, _ act: @escaping @MainActor () -> Void) -> StudyButton {
      let b = StudyButton(title, look: look, palette: .night) {
        // A press meant for what was there a moment ago does nothing.
        guard desk.now().timeIntervalSince(shown) >= AgentRequestDesk.armDelay else { return }
        act()
      }
      b.fontSize = 12
      b.fontWeight = 550
      b.lift = 0.18
      return b
    }
    func answer(_ answer: AgentRequest.Answer) { desk.answer(request, answer, hub.live) }
    deny = button("Deny") { answer(.deny) }
    always = button("Always") { answer(.always) }
    allow = button("Allow") { answer(.allow) }
    show = button("Show") { desk.uncover(request.id) }
    open = button(item.hint?.open ?? "Open") { run(request.session) }
    connect = button("Turn on Allow", .notchHot) { turnOn(request.provider) }
    connect.isHidden = item.hint?.connects != true
    connect.toolTip = "Shows what connecting \(request.provider) changes, before anything does"
    connect.setAccessibilityHelp(connect.toolTip)
    let asks = item.phase == .asks
    deny.isHidden = !asks || !request.answers.contains(.deny)
    allow.isHidden = !asks || !request.answers.contains(.allow)
    always.isHidden = !asks || item.covered || !request.answers.contains(.always) || request.always == nil
    show.isHidden = !asks || !item.covered
    open.isHidden = item.hint.map { $0.open == nil } ?? !(item.phase == .failed || asks && request.answers.isEmpty)
    open.toolTip = "Open \(request.provider)"
    open.setAccessibilityLabel("Open \(request.provider)")
    if item.covered { allow.block("Show the request first") }
    if !item.covered, let rule = request.always?.visible {
      let help = "Always allows: " + rule
      always.toolTip = help
      always.setAccessibilityHelp(help)
    }
    for (b, name) in [(deny, "Deny"), (always, "Always allow"), (allow, "Allow"), (show, "Show the request")] { b.setAccessibilityLabel(name) }
  }

  /// They were taken away. One that is still held, or that VoiceOver still knows, answers nothing more.
  func end() { for b in [deny, always, allow] { b.run = nil } }
}
