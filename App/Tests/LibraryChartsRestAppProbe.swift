import AppKit
import ClipCore

/// The Library's Agents page keeps its list between visits, and its charts don't stay: out of sight they have no
/// clock, no motion and no pictures. Back again, the chosen chart is there and the list is right. All made up.
@main
@MainActor
enum LibraryChartsRestAppProbe {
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

  private static let now = Date(), source = Source(), live = Live(), names = ["Claude", "Codex", "Gemini"]
  /// Without a folder: Privacy mode hides that one too, and a change of it alone has the list built again.
  private static func report(_ i: Int, _ state: AgentSession.State, _ words: String, jobs: Int = 0, at: Date) -> AgentReport {
    AgentReport(provider: names[i], key: NativeKey(provider: names[i], digest: "\(i)"),
      state: Fact(value: state, source: .herdr, at: at), started: Fact(value: now.addingTimeInterval(-9_000 - Double(i)), source: .herdr, at: now),
      said: AgentSaid(place: "t\(i + 2)", name: nil, title: "Task \(i)", words: words, ask: nil, progress: nil, jobs: jobs, job: jobs > 0 ? "Job \(i)" : nil, since: at))
  }
  private static func tell(_ hub: OrbitWorkspace, _ reports: [AgentReport], until ok: () -> Bool) -> Bool {
    Task { await source.tell(reports) }
    let end = Date(timeIntervalSinceNow: 10)
    while !ok(), Date() < end { hub.pollDiscovery(idle: false); wait(0.01) }
    return ok()
  }
  private static func wait(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  private static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  private static func seen(_ view: NSView) -> [NSView] { all(view).filter { !$0.isHiddenOrHasHiddenAncestor } }
  private static func rows(_ page: SessionsPage) -> [SessionRow] { seen(page).compactMap { $0 as? SessionRow } }
  private static func ids(_ page: SessionsPage) -> Set<ObjectIdentifier> { Set(rows(page).map(ObjectIdentifier.init)) }
  private static func said(_ page: SessionsPage) -> String { rows(page).compactMap { $0.accessibilityLabel() }.joined(separator: "\n") }
  /// Every word in the page, read or spoken, also in what is hidden.
  private static func everything(_ page: SessionsPage) -> String {
    all(page).flatMap { [$0.accessibilityLabel(), $0.accessibilityValue() as? String, $0.toolTip, ($0 as? NSTextField)?.stringValue, ($0 as? NSButton)?.title] }
      .compactMap { $0 }.joined(separator: "\n")
  }
  private static func tells(_ page: SessionsPage) -> Bool { ["Task ", "summary", "tests", "Job "].contains { everything(page).contains($0) } }
  /// What the pane beside the list says aloud.
  private static func pane(_ page: SessionsPage) -> String {
    all(page).filter { String(describing: type(of: $0)) == "SessionDetail" }.compactMap { $0.accessibilityLabel() }.joined()
  }
  private static func hasSilk(_ page: SessionsPage) -> Bool { page.board.silk.layer?.sublayers?.first?.contents != nil }

  /// The headings of the list are those of the groups now.
  private static func checkHeads(_ page: SessionsPage, _ hub: OrbitWorkspace, _ when: String) {
    let groups = Dictionary(grouping: hub.data.sessions.map(hub.group)) { $0 }
    let wanted = groups.sorted { $0.key < $1.key }.map { "\($0.key.name)  \($0.value.count)" }
    let all = Set([AgentSessionGroup.needsYou, .working, .waiting, .running, .yourTurn, .over].map(\.name))
    let labels = seen(page).compactMap { $0 as? NSTextField }.filter { head in all.contains { head.stringValue.hasPrefix($0 + "  ") } }
    let heads = labels.sorted { $0.frame.minY < $1.frame.minY }.map(\.stringValue)
    check(heads == wanted, "\(when): the headings are right", (heads, wanted))
    check(labels.allSatisfy { label in rows(page).allSatisfy { !$0.frame.intersects(label.frame) } }, "\(when): no row stands over a heading")
    check(rows(page).count == names.count, "\(when): a row for each agent", rows(page).count)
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
    // The window counts as seen, so that whatever may move or tick does.
    var ticks = 0
    AgentMotionView.isSeen = { _ in true }
    AgentMotionView.reduceMotion = { false }
    PageClock.canBeSeen = { _ in true }
    PageClock.sleep = { _ in ticks += 1; try await Task.sleep(for: .milliseconds(20)) }
    AgentConnectSheet.home = .init()

    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-charts-rest-" + UUID().uuidString)!)
    let hour = Calendar.current.dateInterval(of: .hour, for: now)!.start
    live.hours = (0..<200).map { AgentUsageHour(hour: hour.addingTimeInterval(Double(-$0) * 3600), tokens: 1_000 + $0 * 37) }
    live.limits = [AgentLimit(provider: "Claude", window: "5 hours", used: 64, resets: now.addingTimeInterval(7_500), at: now)]
    hub.live = live
    OrbitWorkspace.shared = hub
    hub.startDiscovery(pageOpen: { true }, paused: { false })
    let start = now.addingTimeInterval(-60)
    func session(_ i: Int) -> WatchSession? { hub.data.sessions.first { $0.agent == names[i] } }
    func group(_ i: Int) -> AgentSessionGroup? { session(i).map(hub.group) }
    func news(_ i: Int) -> String { session(i).flatMap { AgentWords($0.id, hub: hub)?.news } ?? "" }
    check(tell(hub, [report(0, .working, "Reads the plan", at: start), report(1, .working, "Runs the tests", at: start),
                     report(2, .yourTurn, "Waits for the build", jobs: 2, at: start)]) { hub.data.sessions.count == 3 }, "three agents")

    let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
    let window = NSWindow(contentRect: page.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = page
    func open(agents: Bool) { page.show(agents: agents); page.layoutSubtreeIfNeeded() }
    func pick(_ tab: Int) { page.tabs.buttons[tab].run?(); page.layoutSubtreeIfNeeded() }

    // Every chart, left for Live Activity and for another section, and opened again.
    open(agents: true)
    weak var chart: AgentWeekCard?
    for (tab, name) in [(0, "Overview"), (2, "Usage"), (3, "Limits")] {
      for away in ["Live Activity", "another section"] {
        let when = "\(name), over \(away)"
        autoreleasepool {
          pick(tab)
          chart = page.board.week
          check(chart != nil && hasSilk(page) && page.board.silk.isMoving, "\(when): control, there is a chart and it moves")
          if away == "Live Activity" { open(agents: false) } else { page.stop() }
        }
        wait(0.05)
        check(chart == nil && page.board.week == nil && page.board.cards.isEmpty && !hasSilk(page), "\(when): out of sight no picture is left", (chart == nil, page.board.cards.count, hasSilk(page)))
        check(!page.board.moves && !page.board.silk.isMoving, "\(when): …and nothing moves")
        if away == "Live Activity" {
          check(page.tabs.isHidden && rows(page).count == names.count, "\(when): its own list is there", rows(page).count)
          check(seen(page).allSatisfy { !($0 is AgentPages) }, "\(when): …and no chart over it")
        } else {
          let before = ticks
          wait(0.12)
          check(ticks == before, "\(when): …and no clock runs", ticks - before)
        }
        page.refresh()
        check(page.board.week == nil && page.board.cards.isEmpty, "\(when): a refresh makes no chart out of sight")
        // In a pool of its own, as each event has in the app: the one of this whole run would keep the chart to the end.
        autoreleasepool {
          open(agents: true)
          check(page.tabs.selected == tab && page.board.week != nil && hasSilk(page) && !page.board.isHiddenOrHasHiddenAncestor, "\(when): back again, the chart is there")
          check(rows(page).isEmpty, "\(when): …without a row of the list", rows(page).count)
        }
        let before = ticks
        wait(0.12)
        check(ticks > before, "\(when): …and its clock runs")
      }
    }

    // The list was kept meanwhile, with its headings, and says what is so now.
    pick(1)
    checkHeads(page, hub, "Sessions after the charts")
    let kept = ids(page)
    open(agents: false)
    let other = ids(page)
    check(kept.isDisjoint(with: other), "control: Live Activity has rows of its own")
    open(agents: true)
    check(ids(page) == kept, "back from Live Activity: the same rows, not new ones")
    checkHeads(page, hub, "back from Live Activity")
    // Only the other list is built anew: each has headings of its own.
    guard let filters = all(page).first(where: { $0.accessibilityLabel() == "Filter sessions" }) as? StudySegments else { fatalError("no filters") }
    for filter in [1, 0] {
      open(agents: false)
      filters.buttons[filter].run?()
      page.layoutSubtreeIfNeeded()
      open(agents: true)
      check(ids(page) == kept, "back from Live Activity with filter \(filter): the same rows")
      checkHeads(page, hub, "back from Live Activity with filter \(filter)")
    }
    page.stop()
    check(tell(hub, [report(0, .working, "Writes the summary", at: start)]) { news(0).contains("summary") }, "Claude says something new", news(0))
    open(agents: true)
    check(said(page).contains("summary") && !said(page).contains("Reads the plan"), "back after new words: the rows say them", said(page))
    check(ids(page) == kept, "…and are the same rows")
    checkHeads(page, hub, "back after new words")

    // Away on a chart, and an agent goes into another group.
    pick(0)
    open(agents: false)
    check(tell(hub, [report(2, .yourTurn, "The build is done", at: Date())]) { group(2) == .yourTurn }, "the jobs of Gemini are done", group(2) as Any)
    open(agents: true)
    check(page.board.week != nil && page.tabs.selected == 0, "back after a change: Overview is there")
    pick(1)
    checkHeads(page, hub, "Sessions after the change")
    open(agents: false)
    check(tell(hub, [report(2, .yourTurn, "Waits for the build", jobs: 1, at: Date())]) { group(2) == .waiting }, "Gemini waits again", group(2) as Any)
    open(agents: true)
    checkHeads(page, hub, "back from Live Activity after a change")

    // Privacy mode comes on while the page is away. Read at once after the return, before anything is drawn.
    for (tab, name) in [(1, "Sessions"), (0, "Overview")] {
      for away in ["Live Activity", "another section"] {
        let when = "\(name), over \(away)"
        pick(1)
        check(tells(page), "\(when): control, the list says what they do")
        pick(tab)
        if away == "Live Activity" { open(agents: false) } else { page.stop() }
        hub.agentPrivacy = true
        page.show(agents: true)
        check(!tells(page), "\(when): Privacy mode holds at once, also in what is hidden", everything(page))
        page.show(agents: false)
        check(!tells(page), "\(when): …and in Live Activity", everything(page))
        page.show(agents: true)
        hub.agentPrivacy = false
        page.refresh()
      }
    }

    // The agents are disconnected under a chart: the list comes in its place, on the open page and after a return.
    for isAway in [false, true] {
      pick(0)
      if isAway { page.stop() }
      hub.live = nil
      if isAway { page.show(agents: true) } else { page.refresh() }
      check(page.board.isHiddenOrHasHiddenAncestor && rows(page).count == names.count, "disconnected, \(isAway ? "away" : "open"): the list is there and no chart", rows(page).count)
      hub.live = live
      page.refresh()
    }

    // An entry is removed while the page is away, then all of them.
    for tab in [1, 0] {
      let gone = tab == 1 ? 0 : 1, when = tab == 1 ? "Sessions" : "Overview"
      pick(1)
      check(everything(page).contains("Task \(gone)"), "\(when): control, the entry is there")
      pick(tab)
      open(agents: false)
      hub.update(activity: true) { data in data.sessions.removeAll { $0.agent == names[gone] } }
      page.show(agents: true)
      check(!everything(page).contains("Task \(gone)"), "\(when): a removed entry is gone at once, also from what is hidden", everything(page))
      page.show(agents: false)
      check(!everything(page).contains("Task \(gone)"), "\(when): …and from Live Activity", everything(page))
      open(agents: true)
    }
    pick(1)
    check(pane(page).contains(names[2]), "control: the pane speaks of the last entry", pane(page))
    open(agents: false)
    hub.update(activity: true) { $0.sessions.removeAll() }
    for agents in [true, false] {
      page.show(agents: agents)
      check(rows(page).isEmpty && pane(page).isEmpty && !tells(page), "all removed, \(agents ? "Agents" : "Live Activity"): the pane says nothing of the last one", (rows(page).count, pane(page)))
    }
    page.show(agents: true)

    // The Library closes.
    pick(3)
    autoreleasepool { page.close() }
    wait(0.05)
    let before = ticks
    wait(0.12)
    check(ticks == before && page.board.week == nil && page.board.cards.isEmpty && !hasSilk(page) && !page.board.moves, "closed, nothing is left and nothing runs")
    check(all(page).allSatisfy { !($0 is SessionRow) }, "…and no row either")
    window.contentView = nil
    hub.stopDiscovery()
    print("RESULT passed \(passed), missed \(missed)")
    if missed > 0 { print("FAIL"); exit(1) }
    print("PASS")
  }
}
