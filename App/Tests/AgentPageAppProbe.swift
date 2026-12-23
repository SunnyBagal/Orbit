import AppKit

/// The Agents page as a person with many panes sees it, without and with a connection: pictures, the hint of an agent
/// that isn't connected, the Connect sheet, and how fast the page is there. Everything is made up.
@main
@MainActor
enum AgentPageAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }

  private actor Source: AgentAdapter, AgentJumping, AgentReplying {
    var sent: [String] = [], next = AgentReply.sent
    func answer(_ reply: AgentReply) { next = reply }
    func reply(_ text: String, to session: AgentSession) async -> AgentReply { sent.append(text); return next }
    func open(_ session: AgentSession) async -> Bool { true }
    func bringForward() async -> Bool { true }
    func close() async {}
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport] = []
    func say(_ reports: [AgentReport]) { waiting += reports }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
  }

  private final class Live: AgentLiveSource {
    var requests: [AgentRequest] = []
    var usage: [AgentUsageDay] = [], limits: [AgentLimit] = []
    var updated: Date? = Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date())
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }

  /// Stands in for Claude Code's switch. `connected` counts as reading the files, `chosen` doesn't.
  private final class Connection: AgentConnection {
    let words = ClaudeConnect.explanation
    let usualFolder = home.appendingPathComponent(".claude", isDirectory: true)
    var chosen: [URL] = []
    var reads: [String] = [], writes = 0
    var connected: [URL] { reads.append("all"); return chosen }
    func proposal(_ folder: URL, connects: Bool) throws(AgentConnectTrouble) -> AgentConnectProposal {
      reads.append(folder.lastPathComponent)
      let text = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "Stop", "SessionEnd"]
        .map { "\(connects ? "+" : "-")     \"\($0)\": [{ \"hooks\": [{ \"type\": \"command\", \"command\": \"agents-helper\" }] }]," }.joined(separator: "\n")
      return AgentConnectProposal(folder: folder, connects: connects, text: text) { () throws(AgentConnectTrouble) in
        self.writes += 1
        self.chosen = self.chosen.filter { $0.path != folder.path } + (connects ? [folder] : [])
      }
    }
  }

  static let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
  static let now = Date()

  static func wait(_ hub: OrbitWorkspace, _ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: 5)
    while !done(), Date() < end { hub.pollDiscovery(idle: false); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    return done()
  }
  static func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
  static func words(_ view: NSView) -> [String] {
    ([view] + descendants(view)).filter { !$0.isHiddenOrHasHiddenAncestor }.flatMap { v in
      [v.accessibilityLabel(), v.accessibilityValue() as? String, v.toolTip, (v as? NSTextField)?.stringValue, (v as? NSTextView)?.string, (v as? StudyButton)?.title].compactMap { $0 }
    }
  }

  struct Pane {
    var name: String? = nil
    var title: String? = nil
    var msg: String? = nil
    var state: AgentSession.State
    var since: TimeInterval
    var provider = "Claude"
    var project = "Orbit"
    var ask: AgentSaid.Ask? = nil
    var jobs = 0
    var job: String? = nil
    var progress: Int? = nil
    var began: TimeInterval? = nil
  }

  /// Thirteen panes, nearly all Claude Code, most in one folder, open for days.
  static let thirteen: [Pane] = [
    Pane(name: "agents-page", msg: "Drawing the Connect sheet", state: .working, since: 1_640),
    Pane(name: "paste-queue", msg: "Asks to run a command", state: .waiting, since: 41, ask: .permission),
    Pane(name: "library-memory", msg: "swift test --filter Retention", state: .working, since: 318, progress: 40),
    Pane(name: "live-codex", msg: "All 353 checks pass", state: .yourTurn, since: 5_400),
    Pane(name: "performance", msg: "Started the long run", state: .yourTurn, since: 700, jobs: 2, job: "Measure idle memory"),
    Pane(title: "Split checkout into steps", msg: "Edit PaymentStep.tsx", state: .working, since: 116, project: "storefront"),
    Pane(msg: "Reading the brief", state: .working, since: 12),
    Pane(msg: "Wrote the report", state: .yourTurn, since: 88_000),
    Pane(name: "review", msg: "Which of the two should stay?", state: .waiting, since: 900, ask: .question),
    Pane(name: "queue-limits", msg: "cargo test queue", state: .working, since: 64, provider: "Codex", project: "library"),
    Pane(name: "user-guide", msg: "Updated the user guide", state: .yourTurn, since: 7_300, provider: "Codex", project: "docs"),
    Pane(name: "a-very-long-name-for-a-pane-that-does-one-thing-after-another", msg: "Comparing every still of the recording with ours, one after another, and writing each difference down", state: .working, since: 4_000),
    Pane(name: "timer", state: .yourTurn, since: 260),
  ]

  private static func report(_ i: Int, _ p: Pane) -> AgentReport {
    AgentReport(provider: p.provider, key: NativeKey(provider: p.provider, digest: "\(i)"),
      process: .init(pid: pid_t(70_000 + i), birth: UInt64((now.timeIntervalSince1970 - 3 * 86_400) * 1_000_000)),
      state: Fact(value: p.state, source: .herdr, at: now.addingTimeInterval(-p.since)),
      started: Fact(value: now.addingTimeInterval(-3 * 86_400 - Double(i)), source: .herdr, at: now),
      project: Fact(value: p.project, source: .herdr, at: now),
      said: AgentSaid(place: "t\(i + 2)", name: p.name, title: p.title, words: p.msg, ask: p.ask, progress: p.progress, jobs: p.jobs, job: p.job,
                      since: now.addingTimeInterval(-p.since)))
  }

  /// What Claude Code itself says about the same session.
  private static func own(_ i: Int, _ p: Pane) -> AgentReport? {
    p.began.map { AgentReport(provider: p.provider, key: NativeKey(provider: p.provider, digest: "\(i)"),
                              started: Fact(value: now.addingTimeInterval(-$0), source: .claude, at: now)) }
  }

  private static func world(_ panes: [Pane]) -> (hub: OrbitWorkspace, source: Source, live: Live) {
    let source = Source(), live = Live()
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-page-" + UUID().uuidString)!)
    hub.live = live
    OrbitWorkspace.shared = hub
    hub.startDiscovery(pageOpen: { true }, paused: { false })
    let reports = panes.enumerated().map { report($0, $1) } + panes.enumerated().compactMap { own($0, $1) }
    Task { await source.say(reports) }
    check(wait(hub) { hub.data.sessions.count == panes.count }, "\(panes.count) panes, as many rows", hub.data.sessions.count)
    return (hub, source, live)
  }

  static func page(_ hub: OrbitWorkspace) -> AgentDashboard {
    let page = AgentDashboard(hub: hub)
    page.frame = NSRect(x: 0, y: 0, width: 760, height: page.height(for: 760))
    page.refresh()
    page.layoutSubtreeIfNeeded()
    return page
  }

  static func save(_ view: NSView, _ name: String, scale: CGFloat = 2) throws {
    let folder = FileManager.default.currentDirectoryPath + "/pictures", size = view.bounds.size
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    view.layoutSubtreeIfNeeded()
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded()), pixelsHigh: Int((size.height * scale).rounded()),
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
    rep.size = size
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    NSColor.black.setFill()
    NSRect(origin: .zero, size: size).fill()
    NSGraphicsContext.restoreGraphicsState()
    view.cacheDisplay(in: view.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
  }

  static func id(_ hub: OrbitWorkspace, _ title: String) -> UUID? {
    hub.data.sessions.first { AgentWords($0.id, hub: hub)?.title == title }?.id
  }

  // MARK: Pictures

  /// Sunny's folders, with nothing connected.
  private static func unconnected() -> Connection {
    let claude = Connection()
    AgentConnectSheet.home = .init(claude: claude, codex: nil, folder: home, defaults: UserDefaults(suiteName: "orbit-page-" + UUID().uuidString)!)
    return claude
  }
  /// All that a page says, without its times.
  private static func still(_ page: AgentDashboard) -> [String] {
    words(page).map { $0.replacingOccurrences(of: #"\d+[dhms]( \d+[ms])?"#, with: "#", options: .regularExpression) }
  }

  static func many() throws {
    let claude = unconnected()
    let (hub, _, live) = world(thirteen)
    // The hint would take the page, so these are put aside here and drawn below.
    // The very first one of the process, then the page made again.
    var full: AgentDashboard! = nil, times: [Double] = []
    for _ in 0..<6 {
      var marks = [DispatchTime.now()]
      func mark() { marks.append(DispatchTime.now()) }
      full = AgentDashboard(hub: hub)
      mark()
      full.frame = NSRect(x: 0, y: 0, width: 760, height: full.height(for: 760))
      full.refresh()
      mark()
      full.layoutSubtreeIfNeeded()
      mark()
      let rep = full.bitmapImageRepForCachingDisplay(in: full.bounds)!
      full.cacheDisplay(in: full.bounds, to: rep)
      mark()
      let parts = zip(marks, marks.dropFirst()).map { Double($1.uptimeNanoseconds - $0.uptimeNanoseconds) / 1e6 }
      times.append(parts.reduce(0, +))
      print("FRAME with 13 agents " + String(format: "%.1f ms", times.last!) + ": made, filled, laid out, drawn " + parts.map { String(format: "%.1f", $0) }.joined(separator: " "))
    }
    check(times[0] < 100, "the first full frame in under 100 ms", times)
    try save(full, "13-first-frame", scale: 2.592)
    let begun = still(full)
    check(!full.card.isHidden && full.card.buttons?.connect.isHidden == false, "the first frame is the card with Turn on Allow")
    for _ in 0..<20 { hub.pollDiscovery(idle: false); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)); full.tick() }
    full.layoutSubtreeIfNeeded()
    check(still(full) == begun, "and says the same a moment later", (begun, still(full)))
    check(claude.reads.isEmpty, "the page reads no settings by itself", claude.reads)
    let titles = hub.data.sessions.compactMap { AgentWords($0.id, hub: hub)?.title }
    check(Set(titles).count == 13, "thirteen different titles", titles)
    // Sunny's complaint: a folder and "Working..." say nothing.
    for (i, pane) in thirteen.enumerated() {
      guard let s = hub.data.sessions.first(where: { hub.detected[$0.id]?.said?.place == "t\(i + 2)" }), let w = AgentWords(s.id, hub: hub), let row = full.sessions.rows[s.id] else {
        check(false, "a row for t\(i + 2)"); continue
      }
      let named = pane.name != nil || pane.title != nil
      check(named ? w.title != pane.project : w.title == "\(pane.project) · t\(i + 2)", "t\(i + 2) has a title of its own", w.title)
      let line = pane.state == .waiting ? pane.ask == .permission ? "Asks for permission" : "Asks a question" : pane.jobs > 0 ? "Waiting for 2 jobs" : pane.msg ?? "Turn finished"
      check(row.summary.contains(line) && w.line.hasPrefix(line), "t\(i + 2) says what it does", row.summary)
      check(w.detail != w.state && !w.detail.contains("Needs you"), "t\(i + 2): its state isn't said again", w.detail)
    }
    if !full.card.isHidden { full.tabs.tabs[1].performClick(nil); full.tick(); full.layoutSubtreeIfNeeded() }
    try save(full, "13-unconnected", scale: 2.592)
    for (name, title) in [("13-chosen-working", "Agents page"), ("13-chosen-jobs", "Performance"), ("13-chosen-your-turn", "Live codex"), ("13-chosen-asks", "Paste queue")] {
      guard let one = id(hub, title), let row = full.sessions.rows[one] else { check(false, "a row called \(title)", titles); continue }
      row.pick?()
      full.layoutSubtreeIfNeeded()
      try save(full, name, scale: 2.592)
      check(full.offer.isHidden == (name == "13-chosen-asks"), "\(title): the offer to connect stands in its middle, or Turn on Allow at its foot")
    }
    // One that asks takes no text: it would go into its question.
    if let foot = full.sessions.composer {
      check(foot.field.isHiddenOrHasHiddenAncestor && foot.off.isHidden, "an agent that asks has no reply field")
      check(!foot.open.isHidden && foot.open.title == "Open pane" && !foot.turnOn.isHidden, "but Open pane and Turn on Allow, as on the card", foot.open.title)
    }
    if let one = id(hub, "Review"), let row = full.sessions.rows[one] {
      row.pick?()
      full.layoutSubtreeIfNeeded()
      let foot = full.sessions.composer
      check(foot?.off.isHidden == true && foot?.turnOn.isHidden == true && foot?.open.title == "Open pane", "a question has Open pane alone")
      check(words(full).contains { $0.contains("“Which of the two should stay?”") }, "the agent's own question in quotes")
      try save(full, "13-chosen-question", scale: 2.592)
    }
    if let one = id(hub, "Paste queue") {
      full.sessions.rows[one]?.pick?()
      check(!words(full).contains { $0.contains("“Asks to run") }, "what Herdr knows isn't in quotes")
    }
    // Only Claude Code can have a reply; it has one when its turn is over.
    for (title, reply, off) in [("Live codex", true, false), ("Agents page", false, true), ("User guide", false, false), ("Queue limits", false, false)] {
      guard let one = id(hub, title), let row = full.sessions.rows[one] else { check(false, "a row called \(title)", titles); continue }
      row.pick?()
      full.layoutSubtreeIfNeeded()
      let foot = full.sessions.composer
      check((foot?.field.isHiddenOrHasHiddenAncestor == false, foot?.off.isHidden == false) == (reply, off) && foot?.open.isHidden == false, "\(title): field \(reply), greyed \(off)")
      try save(full, "13-reply-" + title.lowercased().replacingOccurrences(of: " ", with: "-"), scale: 2.592)
    }
    hub.stopDiscovery()
    try connected()
    _ = live
    for n in [1, 4, 40] {
      let (some, _, kept) = world((0..<n).map { i in var p = thirteen[(i * 5 + 5) % 13]; p.name = p.name.map { $0 + (i >= 13 ? " \(i)" : "") }; p.ask = nil; if p.state == .waiting { p.state = .working }; return p })
      try save(page(some), "\(n)-agents", scale: 2.592)
      some.stopDiscovery()
      _ = kept
    }
  }

  /// The same panes, connected: starts, numbers and commands for the Claude rows.
  static func connected() throws {
    let claude = unconnected()
    claude.chosen = [claude.usualFolder]
    var panes = thirteen
    (panes[0].began, panes[2].began, panes[5].began) = (2_400, 1_900, 515)
    let (hub, _, live) = world(panes), full = page(hub)
    full.tabs.tabs[1].performClick(nil)
    for (i, title) in ["Agents page", "Library memory", "Split checkout into steps"].enumerated() {
      guard let one = id(hub, title), let s = hub.data.sessions.first(where: { $0.id == one }) else { continue }
      hub.agents.record(s, AgentDetails(project: s.folder, model: "Opus 5.6", action: ["Edit AgentConnectSheet.swift", "Run swift test --filter Retention", "Edit PaymentStep.tsx"][i],
        input: 59_000 + i * 7_000, output: 93_000, cache: 17_300_000, context: 252_000, contextUsed: 149_000 - i * 40_000, rate: Double(14 + i * 30),
        turnStarted: Int(now.timeIntervalSince1970) - 116), at: Date())
    }
    if let one = id(hub, "Library memory") {
      _ = hub.agents.record(one, [
        AgentCommand(id: "1", text: "git status --short", started: now.addingTimeInterval(-90), ended: now.addingTimeInterval(-89)),
        AgentCommand(id: "2", text: "swift build -c release", started: now.addingTimeInterval(-80), ended: now.addingTimeInterval(-38)),
        AgentCommand(id: "3", text: "swift test --filter RetentionTests", started: now.addingTimeInterval(-36), ended: now.addingTimeInterval(-20), failed: true),
        AgentCommand(id: "4", text: "cd Packages/ClipCore && swift test --filter Retention --parallel 2>&1 | tee retention.log | tail -40", started: now.addingTimeInterval(-18)),
      ])
      full.refresh()
      full.sessions.rows[one]?.pick?()
      full.layoutSubtreeIfNeeded()
      check(words(full).contains { $0.contains("Session") } , "a session's own time")
      try save(full, "13-connected-command", scale: 2.592)
      check(words(full).contains { $0.contains("tee retention.log") }, "the whole command is on the page")
      check(words(full).contains { $0.contains("Opus 5.6 · Herdr") } && !words(full).contains { $0.contains("Host unknown") }, "the app that shows it, and no unknown host")
      let list = full.sessions.commands
      check(list.seen == 3 && list.unseen == 0, "all lines of the running command are in sight", (list.seen, list.unseen))
      check(list.command.frame.height.truncatingRemainder(dividingBy: AgentCommandList.line) == 0, "no half line", list.command.frame.height)
      _ = hub.agents.record(one, [AgentCommand(id: "4", text: "for file in " + (1...40).map { "Sources/File\($0).swift" }.joined(separator: " ") + "; do swiftformat $file; done", started: now.addingTimeInterval(-18))])
      full.refresh()
      full.layoutSubtreeIfNeeded()
      check(list.unseen > 0 && list.command.overflows, "a longer one says that it goes on, and scrolls", (list.seen, list.unseen))
      try save(full, "13-connected-long-command", scale: 2.592)
    }
    if let one = id(hub, "Split checkout into steps") { full.sessions.rows[one]?.pick?(); full.layoutSubtreeIfNeeded(); try save(full, "13-connected", scale: 2.592) }
    hub.agentPrivacy = true
    full.tick()
    try save(full, "13-privacy", scale: 2.592)
    hub.agentPrivacy = false
    hub.stopDiscovery()
    _ = live
  }

  // MARK: Order, movement and replies

  /// Those that need you, those at work, those whose turn is over. The chosen row stays chosen, and nothing moves off a window.
  /// In a window, rows glide to their new places and new words fade in. With Reduce Motion they are just there.
  static func glides() {
    AgentConnectSheet.home = .init()
    let still = AgentMotionView.reduceMotion
    defer { AgentMotionView.reduceMotion = still }
    for reduced in [false, true] {
      AgentMotionView.reduceMotion = { reduced }
      // Nobody asks here: a request would stand in front of the list, and what is hidden doesn't glide.
      let calm = thirteen.filter { $0.state != .waiting }, last = calm.count - 1
      let (hub, source, live) = world(calm), full = page(hub), list = full.sessions
      let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 760, height: full.frame.height))
      panel.contentView?.addSubview(full)
      full.tick()
      full.layoutSubtreeIfNeeded()
      check(!list.isHidden, "the list is in sight")
      func keys(_ name: String) -> Int { list.rows.values.count { $0.layer?.animation(forKey: name) != nil } }
      list.rows.values.forEach { $0.layer?.removeAllAnimations() }
      full.tick()
      full.layoutSubtreeIfNeeded()
      check(keys("place") == 0 && keys(kCATransition) == 0, "nothing new: nothing moves", (keys("place"), keys(kCATransition)))
      guard let chosen = id(hub, "Timer"), let row = list.rows[chosen] else { return check(false, "a row to move") }
      let before = row.frame.minY
      var next = calm[last]
      (next.state, next.msg, next.since) = (.working, "Counting seconds", 0)
      let news = report(last, next)
      Task { await source.say([news]) }
      check(wait(hub) { hub.detected[chosen]?.state.value == .working }, "it goes to work")
      full.tick()
      full.layoutSubtreeIfNeeded()
      check(row.frame.minY < before, "it belongs higher up", (before, row.frame.minY))
      if reduced {
        check(keys("place") == 0 && keys(kCATransition) == 0, "Reduce Motion: it is there at once", (keys("place"), keys(kCATransition)))
      } else {
        check(row.layer?.animation(forKey: "place") != nil && row.layer?.animation(forKey: kCATransition) != nil, "it glides there, and its new words fade in", row.layer?.animationKeys() as Any)
        check(keys(kCATransition) == 1, "only the one with new words fades", keys(kCATransition))
      }
      full.removeFromSuperview()
      hub.stopDiscovery()
      _ = live
    }
  }

  static func order() {
    AgentConnectSheet.home = .init()
    let (hub, source, live) = world(thirteen), full = page(hub), list = full.sessions
    full.tabs.tabs[1].performClick(nil)
    full.tick()
    full.layoutSubtreeIfNeeded()
    func top() -> [AgentSession.State] {
      hub.data.sessions.filter { list.rows[$0.id]?.isHidden == false }.sorted { list.rows[$0.id]!.frame.minY < list.rows[$1.id]!.frame.minY }
        .compactMap { hub.detected[$0.id]?.state.value }
    }
    // An agent whose jobs still work counts as working.
    let ranks = hub.data.sessions.sorted { list.rows[$0.id]!.frame.minY < list.rows[$1.id]!.frame.minY }.compactMap { AgentWords($0.id, hub: hub)?.rank }
    check(ranks.count == 13 && ranks == ranks.sorted(), "needs you, then working, then your turn", top())
    guard let chosen = id(hub, "Timer"), let row = list.rows[chosen] else { return check(false, "a row to choose") }
    row.pick?()
    full.layoutSubtreeIfNeeded()
    let before = row.frame.minY
    var next = thirteen[12]
    next.state = .working
    next.msg = "Counting seconds"
    next.since = 0
    let report = report(12, next)
    Task { await source.say([report]) }
    check(wait(hub) { hub.detected[chosen]?.state.value == .working }, "it goes to work")
    full.tick()
    full.layoutSubtreeIfNeeded()
    check(row.frame.minY < before && row.chosen, "its row goes up and stays chosen", (before, row.frame.minY, row.chosen))
    check(list.rows.values.filter { $0.chosen }.count == 1, "one row is chosen")
    check(list.rows.values.allSatisfy { $0.layer?.animation(forKey: "place") == nil }, "nothing moves off a window")
    hub.stopDiscovery()
    _ = live
  }

  /// One press sends one text. What didn't surely go in stays in the field.
  static func press() {
    AgentConnectSheet.home = .init()
    let (hub, source, live) = world([thirteen[3]]), full = page(hub)
    let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 760, height: 373), styleMask: .borderless, backing: .buffered, defer: true)
    window.contentView = full
    full.layoutSubtreeIfNeeded()
    guard let foot = full.sessions.composer else { return check(false, "a reply field") }
    func sent() -> [String] {
      let got = Got()
      Task { got.texts = await source.sent; got.done = true }
      _ = wait(hub) { got.done }
      return got.texts
    }
    func type(_ text: String) {
      foot.field.stringValue = text
      foot.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
    }
    type("   ")
    check(!foot.send.isEnabled, "nothing to send")
    type("Run them again")
    check(foot.send.isEnabled && sent().isEmpty, "typing sends nothing")
    Task { await source.answer(.unknown) }
    _ = sent()
    foot.send.run?()
    foot.send.run?()
    check(wait(hub) { words(foot).contains { $0.contains("may have gone in") } }, "an unknown end is said", words(foot))
    check(sent() == ["Run them again"] && foot.field.stringValue == "Run them again", "two presses, one text, and it stays in the field", sent())
    check(!foot.send.isEnabled, "no second press while that is said")
    window.contentView = nil
    hub.stopDiscovery()
    _ = live
  }
  final class Got { var texts: [String] = [], done = false }

  /// Every answer to a press has words of its own, and only "sent" says so.
  static func replies() {
    let all: [AgentReply] = [.sent, .unknown] + [.text, .agent, .command, .busy, .gone, .asks, .notYourTurn, .moved, .unsure, .silent].map { .refused($0) }
    let words = all.map(AgentDashboardComposer.words)
    check(Set(words.map(\.short)).count == all.count && Set(words.map(\.long)).count == all.count, "twelve answers, each in its own words")
    check(words[0].short == "Sent" && words.dropFirst(2).allSatisfy { $0.long.hasPrefix("Not sent") }, "a refusal says that nothing was sent")
    check(words[1].short.contains("may have gone in"), "an unknown end says it may have gone in")
    check(!words.contains { ($0.short + $0.long).contains("Approved") }, "never Approved")
  }

  // MARK: Not connected, and it asks

  static func hint() throws {
    let claude = Connection()
    AgentConnectSheet.home = .init(claude: claude, codex: nil, folder: home, defaults: UserDefaults(suiteName: "orbit-page-" + UUID().uuidString)!)
    let (hub, _, live) = world([thirteen[1], thirteen[0]])
    let g = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200, panelSize: NSSize(width: 440, height: 473))
    let banner = AgentRequestBanner(hub: hub)
    var turned: [String] = [], opened: [UUID] = []
    banner.connect = { provider, _ in turned.append(provider) }
    banner.open = { opened.append($0) }
    check(banner.update([g], animated: false), "an agent that isn't connected grows the notch too")
    guard let face = banner.faces.first, let buttons = face.buttons else { return check(false, "a banner") }
    face.layoutSubtreeIfNeeded()
    try save(face, "A3-banner-unconnected", scale: 2.592)
    let said = words(face).joined(separator: "\n")
    check(said.contains("Claude asks for permission") && said.contains("Paste queue · Asks to run a command"), "it says what Herdr knows", said)
    check(!buttons.connect.isHidden && !buttons.open.isHidden && buttons.allow.isHidden && buttons.deny.isHidden, "Turn on Allow and Open pane, and no Allow that can't work")
    check(buttons.open.title == "Open pane", "Open pane", buttons.open.title)
    hub.desk.now = { Date().addingTimeInterval(1) }
    buttons.connect.run?()
    buttons.open.run?()
    check(turned == ["Claude"] && opened.count == 1, "both buttons do something", (turned, opened))
    hub.desk.now = { Date().addingTimeInterval(13) }
    check(!banner.update([g], animated: false), "after 12 seconds it goes back into the badge")
    hub.desk.now = { Date() }
    banner.hide()

    let full = page(hub)
    check(!full.card.isHidden && words(full.card).contains { $0.contains("Asks to run a command") }, "the open page shows the card with the agent's own words")
    try save(full, "A1-card-unconnected", scale: 2.592)
    check(claude.reads.isEmpty, "nothing was read so far", claude.reads)
    full.card.buttons?.connect.run?()
    check(full.sheet.isHidden, "a press in the first half second was meant for what was there before")
    hub.desk.now = { Date().addingTimeInterval(1) }
    full.card.buttons?.connect.run?()
    full.layoutSubtreeIfNeeded()
    check(claude.reads.isEmpty == false || full.sheet.isHidden == false, "Turn on Allow opens the sheet")
    check(!full.sheet.isHidden && full.card.isHidden, "in place of the card")
    try save(full, "sheet-folders", scale: 2.592)
    check(claude.reads.isEmpty, "and reads no file before a folder is picked", claude.reads)
    let folders = AgentConnectSheet.home.claudeFolders.map(\.lastPathComponent)
    check(folders == [".claude", ".claude-b"], "the usual folder and the other one with a settings.json", folders)
    func press(_ name: String) {
      guard let b = (full.sheet.buttons + full.sheet.foot).first(where: { $0.accessibilityLabel()?.hasPrefix(name) == true }) else { return check(false, "a button \(name)", words(full.sheet)) }
      b.run?()
      full.layoutSubtreeIfNeeded()
    }
    press("Connect Claude Code, ~/.claude-b")
    check(claude.reads == [".claude-b"] && claude.writes == 0, "then only that folder's file, and nothing is written", (claude.reads, claude.writes))
    try save(full, "sheet-change", scale: 2.592)
    check(words(full.sheet).contains { $0.contains("SessionStart") } && words(full.sheet).contains { $0.contains("small helper") }, "the exact lines and what Orbit reads")
    check(!full.sheet.more.isHidden, "a sign that the text goes on")
    press("Cancel")
    check(claude.writes == 0, "Cancel writes nothing")
    press("Connect Claude Code, ~/.claude-b")
    press("Connect Claude Code, ~/.claude-b")
    check(claude.writes == 1 && claude.chosen.count == 1, "Connect writes once")
    check(full.sheet.more.isHidden, "no sign on a sheet that is whole")
    try save(full, "sheet-connected", scale: 2.592)
    press("Done")
    check(full.sheet.isHidden, "Done closes it")
    hub.stopDiscovery()

    // The offer in the middle of an agent that isn't connected, and its close button.
    claude.chosen = []
    let (calm, _, still) = world([thirteen[0], thirteen[3], thirteen[5]]), quiet = page(calm)
    check(!quiet.offer.isHidden, "one line offers to connect")
    check(quiet.sessions.inspector.bounds.contains(quiet.offer.frame), "inside the session")
    check(quiet.sessions.documentView!.frame.height <= quiet.sessions.contentSize.height + 0.5, "and cuts nothing off", quiet.sessions.documentView!.frame.height)
    try save(quiet, "offer", scale: 2.592)
    quiet.offer.no.run?()
    quiet.layoutSubtreeIfNeeded()
    check(quiet.offer.isHidden && page(calm).offer.isHidden, "closed once, it stays away")
    calm.stopDiscovery()

    try watch()

    // A question that only its pane can answer leaves the list in sight, with that row chosen.
    let (asks, _, last) = world([thirteen[0], thirteen[8]]), list = page(asks)
    check(list.card.isHidden && list.sessions.selected == id(asks, "Review") && list.tabs.tabs[1].asks, "a question for its pane leaves the list in sight")
    try save(list, "question-unconnected", scale: 2.592)
    asks.stopDiscovery()

    // A connected agent's request comes by itself, so nothing offers to connect it, not even in the moment before.
    let (known, _, soon) = world([thirteen[1], thirteen[0]]), asker = id(known, "Paste queue"), notch = AgentRequestBanner(hub: known)
    check(known.desk.hints(known).first?.hint.connects == true, "as long as it isn't connected, it is offered")
    if let asker, let s = known.data.sessions.first(where: { $0.id == asker }) {
      known.agents.record(s, AgentDetails(project: s.folder, model: "Opus 5.6"), at: Date())
      let early = page(known)
      early.sessions.rows[asker]?.pick?()
      early.layoutSubtreeIfNeeded()
      check(known.desk.hints(known).isEmpty && early.card.isHidden, "a connected agent that asks, before its request is here: no card", known.desk.hints(known).map(\.hint))
      check(!notch.update([g], animated: false), "and the notch doesn't grow yet")
      check(early.sessions.selected == asker && early.sessions.composer?.turnOn.isHidden == true && early.offer.isHidden, "no Turn on Allow at the foot of its row either")
      soon.requests = [AgentRequest(id: UUID(), session: asker, provider: "Claude", project: s.folder, kind: .command, tool: "Bash", body: "npm run build", asked: Date(), answers: [.deny, .allow])]
      early.tick()
      early.layoutSubtreeIfNeeded()
      check(!early.card.isHidden && early.card.buttons?.allow.isHidden == false && early.card.buttons?.connect.isHidden == true, "then Allow, and nothing to turn on")
      check(notch.update([g], animated: false) && notch.faces.first?.buttons?.connect.isHidden == true, "in the notch too")
      notch.hide()
    } else { check(false, "the pane that asks") }
    known.stopDiscovery()
    _ = (live, still, last, soon)
  }

  /// The Watch list: three rows with their own titles, and a way to the others.
  static func watch() throws {
    let (hub, _, live) = world(thirteen), list = NotchSessionsPage()
    var opened = 0
    list.onDashboard = { opened += 1 }
    list.frame = NSRect(x: 0, y: 0, width: 450, height: list.height(for: 450))
    list.refresh()
    list.layoutSubtreeIfNeeded()
    try save(list, "watch-list", scale: 2.592)
    let said = words(list)
    check(said.contains { $0.hasPrefix("Paste queue") } && said.contains { $0.hasPrefix("Review") }, "those that ask come first, by their titles", said)
    check(!said.contains { $0.contains("72h") || $0.contains("3d") }, "no pane's age", said)
    let all = descendants(list).compactMap { $0 as? StudyButton }.first { $0.title == "All agents" }
    all?.run?()
    check(opened == 1, "All agents leads to the ones that have no room")
    hub.stopDiscovery()
    _ = live
  }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    NSApp.appearance = NSAppearance(named: .darkAqua)
    LibraryWindow.benchOffscreen = true
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    // Only ever in the probe's private home.
    guard home.path.contains("/orbit-work/builds/") else { print("FAIL not a private home"); exit(1) }
    for name in [".claude", ".claude-b"] {
      try FileManager.default.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: home.appendingPathComponent(name + "/settings.json"))
    }
    try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude-empty"), withIntermediateDirectories: true)
    try many()
    order()
    glides()
    press()
    replies()
    try hint()
    print("PICTURES " + FileManager.default.currentDirectoryPath + "/pictures")
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS the Agents page with thirteen panes, a hint, the Connect sheet")
  }
}
