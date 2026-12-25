import AppKit
import ClipCore

/// The Library's Agents page left and opened again: with Overview chosen, and after an agent went into another group.
/// Then Privacy mode over every one of the four pages, in the Library and in the notch. Every agent and number is made up.
@main
@MainActor
enum LibraryAgentsReturnAppProbe {
  private static var passed = 0, missed = 0
  private static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }

  private actor Source: AgentAdapter {
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport] = []
    func tell(_ reports: [AgentReport]) { waiting += reports }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
    func close() async {}
  }
  /// The hub holds it weakly.
  private final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], hours: [AgentUsageHour] = [], limits: [AgentLimit] = []
    var updated: Date? = Date()
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }

  private static let now = Date(), source = Source(), live = Live()
  private static func report(_ i: Int, _ state: AgentSession.State, jobs: Int = 0, at: Date) -> AgentReport {
    AgentReport(provider: ["Claude", "Codex", "Gemini"][i], key: NativeKey(provider: ["Claude", "Codex", "Gemini"][i], digest: "\(i)"),
      state: Fact(value: state, source: .herdr, at: at), started: Fact(value: now.addingTimeInterval(-9_000 - Double(i)), source: .herdr, at: now),
      project: Fact(value: "storefront", source: .herdr, at: now),
      said: AgentSaid(place: "t\(i + 2)", name: nil, title: "SECRETTITLE\(i)", words: "SECRETMSG\(i)", ask: nil, progress: nil, jobs: jobs, job: jobs > 0 ? "SECRETJOB\(i)" : nil, since: at))
  }
  private static func tell(_ hub: OrbitWorkspace, _ reports: [AgentReport], until ok: () -> Bool) -> Bool {
    Task { await source.tell(reports) }
    let end = Date(timeIntervalSinceNow: 10)
    while !ok(), Date() < end { hub.pollDiscovery(idle: false); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    return ok()
  }

  private static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  private static func seen(_ view: NSView) -> [NSView] { all(view).filter { !$0.isHiddenOrHasHiddenAncestor } }
  /// Every word on it, read or spoken.
  private static func words(_ view: NSView) -> String {
    seen(view).flatMap { v -> [String?] in
      [v.accessibilityLabel(), v.accessibilityValue() as? String, v.toolTip, (v as? NSTextField)?.stringValue, (v as? NSTextView)?.string, (v as? NSButton)?.title, (v as? AgentProviderRow)?.summary]
    }.compactMap { $0 }.joined(separator: "\n")
  }

  /// The headings of the list are those of the groups now, and nothing in it lies on anything else.
  private static func checkList(_ page: SessionsPage, _ hub: OrbitWorkspace, _ when: String) {
    let groups = hub.data.sessions.map(hub.group), names = Set([AgentSessionGroup.needsYou, .working, .waiting, .running, .yourTurn, .over].map(\.name))
    let wanted = Dictionary(grouping: groups) { $0 }.sorted { $0.key < $1.key }.map { "\($0.key.name)  \($0.value.count)" }
    let heads = seen(page).compactMap { $0 as? NSTextField }.filter { head in names.contains { head.stringValue.hasPrefix($0 + "  ") } }.sorted { $0.frame.minY < $1.frame.minY }
    check(heads.map(\.stringValue) == wanted, "\(when): the headings are right", (heads.map(\.stringValue), wanted))
    let rows = seen(page).compactMap { $0 as? SessionRow }
    check(rows.count == groups.count, "\(when): a row for each agent", rows.count)
    let parts = (heads as [NSView] + rows).map(\.frame).sorted { $0.minY < $1.minY }
    check(zip(parts, parts.dropFirst()).allSatisfy { $0.maxY <= $1.minY + 0.5 }, "\(when): nothing in the list lies on anything else", parts)
  }
  /// The parts of the page itself: tabs, charts, list, footer, pane.
  private static func checkApart(_ page: SessionsPage, _ when: String) {
    let parts = page.subviews.filter { !$0.isHidden && !($0 is NSTextField) && !$0.frame.isEmpty }
    for (i, a) in parts.enumerated() {
      for b in parts.dropFirst(i + 1) { check(!a.frame.insetBy(dx: 1, dy: 1).intersects(b.frame.insetBy(dx: 1, dy: 1)), "\(when): two parts lie on each other", (a, b)) }
    }
  }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    AgentMotionView.isSeen = { _ in false }
    AgentConnectSheet.home = .init()
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agents-return-" + UUID().uuidString)!)
    let hour = Calendar.current.dateInterval(of: .hour, for: now)!.start
    live.hours = (0..<200).map { AgentUsageHour(hour: hour.addingTimeInterval(Double(-$0) * 3600), tokens: 1_000 + $0 * 37) }
    live.limits = [AgentLimit(provider: "Claude", window: "5 hours", used: 64, resets: now.addingTimeInterval(7_500), at: now)]
    hub.live = live
    OrbitWorkspace.shared = hub
    hub.startDiscovery(pageOpen: { true }, paused: { false })
    let start = now.addingTimeInterval(-60)
    check(tell(hub, [report(0, .working, at: start), report(1, .working, at: start), report(2, .yourTurn, jobs: 2, at: start)]) { hub.data.sessions.count == 3 }, "three agents")
    func group(_ provider: String) -> AgentSessionGroup? { hub.data.sessions.first { $0.agent == provider }.map(hub.group) }
    check(group("Codex") == .working && group("Gemini") == .waiting, "one waits for its jobs", (group("Codex") as Any, group("Gemini") as Any))

    for (width, height) in [(900.0, 620.0), (690, 500)] {
      let size = "\(Int(width)) wide", page = SessionsPage(frame: NSRect(x: 0, y: 0, width: width, height: height))
      let window = NSWindow(contentRect: page.frame, styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = page
      func open(agents: Bool) { page.show(agents: agents); page.layoutSubtreeIfNeeded() }
      func pick(_ tab: Int) { page.tabs.buttons[tab].run?(); page.layoutSubtreeIfNeeded() }
      open(agents: true)
      checkList(page, hub, "\(size), first visit")
      checkApart(page, "\(size), Sessions")

      // Away with Overview chosen, over Live Activity and over a page of another kind.
      pick(0)
      for (away, name) in [(true, "Live Activity"), (false, "another section")] {
        if away {
          open(agents: false)
          check(page.tabs.isHidden && page.board.isHiddenOrHasHiddenAncestor && !seen(page).filter { $0 is SessionRow }.isEmpty, "\(size): \(name) shows its list and no chart")
          checkApart(page, "\(size), \(name)")
        } else { page.stop() }
        open(agents: true)
        check(page.tabs.selected == 0 && !page.tabs.isHidden, "\(size), back from \(name): Overview is still chosen", page.tabs.selected)
        check(!page.board.isHiddenOrHasHiddenAncestor && page.board.week != nil, "\(size), back from \(name): its chart is there")
        check(seen(page).filter { $0 is SessionRow }.isEmpty, "\(size), back from \(name): no row of the list")
        checkApart(page, "\(size), back from \(name)")
      }
      pick(1)
      check(page.board.isHiddenOrHasHiddenAncestor, "\(size): Sessions after Overview shows no chart")
      checkList(page, hub, "\(size), Sessions after Overview")

      // An agent goes into another group while the page is away, and then while it is open.
      page.stop()
      check(tell(hub, [report(1, .yourTurn, at: Date())]) { group("Codex") == .yourTurn }, "\(size): Codex is done")
      open(agents: true)
      checkList(page, hub, "\(size), back after a change")
      check(tell(hub, [report(2, .yourTurn, at: Date())]) { group("Gemini") == .yourTurn }, "\(size): the jobs of Gemini are done")
      page.refresh()
      checkList(page, hub, "\(size), a change on the open page")
      check(tell(hub, [report(1, .working, at: Date()), report(2, .yourTurn, jobs: 2, at: Date())]) { group("Codex") == .working && group("Gemini") == .waiting }, "\(size): both work again")
      page.refresh()
      checkList(page, hub, "\(size), and back again")

      check(words(page).contains("SECRET"), "\(size): the open list says what they do")
      hub.agentPrivacy = true
      for (tab, name) in ["Overview", "Sessions", "Usage", "Limits"].enumerated() {
        pick(tab)
        page.refresh()
        let said = words(page)
        check(!said.isEmpty && !said.contains("SECRET"), "\(size), Privacy mode: \(name) in the Library", said)
      }
      hub.agentPrivacy = false
      page.stop()
      window.contentView = nil
    }

    let full = AgentDashboard(hub: hub)
    full.frame = NSRect(x: 0, y: 0, width: 760, height: full.height(for: 760))
    full.refresh()
    full.layoutSubtreeIfNeeded()
    full.tabs.picked?(1)
    check(words(full).contains("SECRET"), "the notch says what they do")
    hub.agentPrivacy = true
    for (tab, name) in ["Overview", "Sessions", "Usage", "Limits"].enumerated() {
      full.tabs.picked?(tab)
      full.refresh()
      full.layoutSubtreeIfNeeded()
      let said = words(full)
      check(!said.isEmpty && !said.contains("SECRET"), "Privacy mode: \(name) in the notch", said)
    }
    hub.stopDiscovery()
    print("RESULT passed \(passed), missed \(missed)")
    if missed > 0 { print("FAIL"); exit(1) }
    print("PASS")
  }
}
