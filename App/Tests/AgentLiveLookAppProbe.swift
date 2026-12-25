import AppKit

/// The Agents pages with made-up agents and a made-up live source: what each page says, and pictures of it.
/// Nothing here reads a real agent, folder or setting.
@main @MainActor
enum AgentLiveLookAppProbe {
  static var passed = 0, missed = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { missed += 1; print("MISS " + what) }
  }

  private actor Source: AgentAdapter, AgentJumping {
    func open(_ session: AgentSession) async -> Bool { true }
    func bringForward() async -> Bool { true }
    func close() async {}
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport]
    init(_ waiting: [AgentReport]) { self.waiting = waiting }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] {
      defer { waiting = [] }
      return waiting
    }
  }

  final class Live: AgentLiveSource {
    var requests: [AgentRequest] = []
    var usage: [AgentUsageDay] = []
    var limits: [AgentLimit] = []
    var updated: Date?
    var works = true
    private(set) var answered: [(id: UUID, answer: AgentRequest.Answer)] = []
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { answered.append((id, answer)); return works }
  }

  static func wait(_ done: () -> Bool) -> Bool {
    let end = Date(timeIntervalSinceNow: 5)
    while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    return done()
  }

  /// The host has no asset catalog. Its manifest names the checkout it was built from.
  static func logos() throws {
    let manifest = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
    guard let match = manifest.firstMatch(of: /name:"ClipCore",path:"([^"]+)\/Packages\/ClipCore"/) else { return check(false, "the checkout") }
    let files = FileManager.default, catalog = URL(fileURLWithPath: String(match.1) + "/App/Resources/Assets.xcassets/CompanyLogos")
    for set in try files.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil) where set.pathExtension == "imageset" {
      guard let file = try files.contentsOfDirectory(at: set, includingPropertiesForKeys: nil).first(where: { $0.pathExtension != "json" }),
            let image = NSImage(contentsOf: file) else { check(false, "a logo"); continue }
      image.setName(set.deletingPathExtension().lastPathComponent)
      art.append(image)
    }
  }
  static var art: [NSImage] = []

  static func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }

  /// Every word a person could see, hover or hear in a view.
  static func words(_ view: NSView) -> [String] {
    [view.accessibilityLabel(), view.accessibilityValue() as? String, view.accessibilityHelp(), view.toolTip,
     (view as? NSTextField)?.stringValue, (view as? NSTextField)?.placeholderString, (view as? NSButton)?.title]
      .compactMap { $0 } + view.subviews.flatMap(words)
  }

  struct Agent {
    var name: String, state: AgentSession.State, started: TimeInterval, details: AgentDetails?, project: String? = nil
  }

  static func world(_ agents: [Agent], live: Live?) -> OrbitWorkspace {
    let now = Date()
    let reports = agents.enumerated().map { i, a in
      AgentReport(provider: a.name, key: NativeKey(provider: a.name, digest: "\(i)"),
        state: Fact(value: a.state == .ended ? .working : a.state, source: .herdr, at: now),
        started: Fact(value: now.addingTimeInterval(-a.started), source: .herdr, at: now),
        ended: a.state == .ended ? Fact(value: now, source: .herdr, at: now) : nil,
        project: a.project.map { Fact(value: $0, source: .herdr, at: now) })
    }
    let source = Source(reports)
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-look-" + UUID().uuidString)!)
    hub.live = live
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    hub.pollDiscovery(idle: false)
    let count = agents.count
    check(wait { hub.data.sessions.count == count }, "\(count) agents, \(hub.data.sessions.count) rows")
    for s in hub.data.sessions {
      if let d = agents.first(where: { $0.name == s.agent && abs(s.started.timeIntervalSince(now.addingTimeInterval(-$0.started))) < 1 })?.details {
        hub.agents.record(s, d, at: now)
      }
    }
    return hub
  }

  static func page(_ hub: OrbitWorkspace) -> AgentDashboard {
    let page = AgentDashboard(hub: hub)
    page.frame = NSRect(x: 0, y: 0, width: 760, height: page.height(for: 760))
    page.refresh()
    page.tick()
    page.layoutSubtreeIfNeeded()
    return page
  }

  static func save(_ view: NSView, _ name: String, scale: CGFloat = 2) throws {
    let folder = FileManager.default.currentDirectoryPath + "/pictures"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let size = view.bounds.size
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

  static func stamp(_ ago: TimeInterval) -> Int { Int(Date().timeIntervalSince1970 - ago) }

  /// As many rows as the recording shows: four at work and two that ended.
  static func four() -> [Agent] {
    [Agent(name: "Claude", state: .working, started: 720, details: AgentDetails(title: "Split the parser into steps", project: "storefront", model: "Opus 5.5",
        action: "Edit ParserStep.swift", input: 21_000, output: 12_000, rate: 117, turnStarted: stamp(31))),
     Agent(name: "Claude", state: .working, started: 515, details: AgentDetails(title: "Rewrite checkout page", project: "storefront", model: "Opus 5.5",
        action: "Run npm run typecheck", input: 59_000, output: 93_000, cache: 17_300_000, context: 252_000, contextUsed: 149_000, rate: 14, turnStarted: stamp(116))),
     Agent(name: "Codex", state: .working, started: 900, details: AgentDetails(title: "Add a limit to the queue", project: "library", action: "Run cargo test queue")),
     Agent(name: "Copilot", state: .working, started: 400, details: AgentDetails(title: "Update the user guide", project: "docs", action: "Edit README.md")),
     Agent(name: "Cursor", state: .ended, started: 3_600, details: nil, project: "site"),
     Agent(name: "Gemini", state: .ended, started: 2_000, details: nil, project: "notes")]
  }

  // MARK: Sessions

  static func sessions() throws {
    let live = Live()
    live.updated = Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date())
    let hub = world(four(), live: live), full = page(hub), list = full.sessions
    guard let first = hub.data.sessions.first(where: { hub.agents.details[$0.id]?.rate == 14 }), let row = list.rows[first.id] else { return check(false, "a row for Claude") }
    _ = hub.agents.record(first.id, [
      AgentCommand(id: "1", text: "git status --short", started: Date(timeIntervalSinceNow: -88), ended: Date(timeIntervalSinceNow: -87)),
      AgentCommand(id: "2", text: "npm install", started: Date(timeIntervalSinceNow: -80), ended: Date(timeIntervalSinceNow: -51)),
      AgentCommand(id: "3", text: "npm run lint", started: Date(timeIntervalSinceNow: -40), ended: Date(timeIntervalSinceNow: -31), failed: true),
      AgentCommand(id: "4", text: "npm run typecheck", started: Date(timeIntervalSinceNow: -12)),
    ])
    _ = row.sendAction(row.action, to: row.target)
    full.tick()
    let said = words(full)
    check(said.contains("npm run typecheck") && said.contains { $0.contains("Failed after 9s: npm run lint") && $0.contains("OK after 29s: npm install") }, "the running command and the last ones, with state and time")
    for tab in ["Overview", "Sessions", "Usage", "Limits"] { check(said.contains(tab), "a tab for \(tab)") }
    check(full.tabs.selected == 1 && !full.tabs.isHiddenOrHasHiddenAncestor, "Sessions is the page that opens")
    check(said.contains { $0.hasSuffix("9:41") && $0.hasPrefix("Updated") }, "Updated 9:41")
    check(said.contains { $0.contains("1m 5") } && !said.contains { $0.contains("00:01:") && $0.contains("Turn") }, "a turn reads 1m 56s")
    check(said.contains("Reply to Claude..."), "Reply to Claude...")
    check(list.composer?.open.title == "Open pane" && list.composer?.open.isHidden == false, "Open pane, as on the card")
    check(AgentUsageChart.amount(152_000) == "152K" && AgentUsageChart.amount(17_300_000) == "17.3M", "K and M in every region")
    check(list.composer?.off.isHidden == false && list.composer?.off.toolTip?.isEmpty == false && list.composer?.send.isEnabled != true, "Reply is off, with its reason")
    check(list.folder.accessibilityLabel() == "Completed" && list.folder.accessibilityValue() as? String == "2, collapsed", "the Completed folder and its count")
    let ended = hub.data.sessions.first { $0.agent == "Cursor" }!
    check(list.rows[ended.id]?.summary.contains("Ended") == true, "its row keeps its own word")
    check(row.toolTip?.contains("Herdr") == true && said.contains { $0.contains("Claude · storefront · Opus 5.5 · Herdr") }, "the app is in the tooltip and the second line")
    check(!said.contains { $0.contains("Live details") }, "nothing promises details")
    let movers = descendants(list).compactMap { $0 as? AgentMotionView }
    check(movers.count == 2 && movers.allSatisfy { $0.running && !$0.isMoving }, "off a window nothing moves")
    try save(full, "A2-sessions", scale: 2.592)

    // With its folder open, an ended row and one that waits.
    _ = list.folder.sendAction(list.folder.action, to: list.folder.target)
    full.tick()
    full.layoutSubtreeIfNeeded()
    try save(full, "sessions-folder")
    let other = list.rows[ended.id]!
    _ = other.sendAction(other.action, to: other.target)
    full.tick()
    check(movers.allSatisfy { !$0.running && $0.isHidden }, "an ended session has no moving part")
    try save(full, "sessions-ended")

    // Many, with no details at all, and one that waits.
    let names = ["Claude", "Codex", "Gemini", "Cursor", "Grok"]
    let many = world((0..<12).map { i in
      Agent(name: names[i % 5], state: i == 2 ? .waiting : i % 3 == 0 ? .working : .running, started: Double(60 + i * 700), details: nil, project: "folder-\(i)")
    }, live: nil)
    let long = page(many)
    check(!words(long).contains("Overview") && !long.heading.isHidden, "without a live source: the page as it was, no tabs")
    try save(long, "sessions-many")
    check(long.sessions.rows.count == 12, "twelve rows")
    let bare = page(world([], live: live))
    check(!bare.empty.isHiddenOrHasHiddenAncestor, "no agents: the page says so")
    try save(bare, "sessions-none")
  }

  // MARK: Requests

  static let base = Date()
  static func request(_ hub: OrbitWorkspace, _ body: String = "npm run build", kind: AgentRequest.Kind = .command, ago: TimeInterval = 4,
                      answers: Set<AgentRequest.Answer> = [.deny, .always, .allow], agent: String = "Claude") -> AgentRequest {
    AgentRequest(id: UUID(), session: hub.data.sessions.first { $0.agent == agent }!.id, provider: agent, project: "storefront", kind: kind,
                 tool: "Bash", body: body, note: "Build the shop for release", asked: base.addingTimeInterval(-ago), answers: answers,
                 always: answers.contains(.always) ? "Bash(npm run build:*), in every project that uses this Claude Code folder" : nil)
  }

  /// How many bright points stand in a part of a view, at one point each.
  static func ink(_ view: NSView, _ part: NSRect) -> Int {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height), bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return 0 }
    rep.size = view.bounds.size
    view.cacheDisplay(in: view.bounds, to: rep)
    return (Int(part.minY)..<Int(part.maxY)).reduce(0) { sum, y in
      sum + (Int(part.minX)..<min(Int(part.maxX), rep.pixelsWide)).count { (rep.colorAt(x: $0, y: y)?.brightnessComponent ?? 0) > 0.35 && (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.35 }
    }
  }

  /// Without a word beside its command.
  static func bare(_ request: AgentRequest) -> AgentRequest {
    var request = request
    (request.place, request.note) = (nil, nil)
    return request
  }

  static func press(_ button: NSButton?) {
    guard let button, button.isEnabled, !button.isHidden else { return check(false, "a button to press: \(button?.title ?? "none")") }
    _ = button.sendAction(button.action, to: button.target)
  }

  static func card() throws {
    let live = Live(), hub = world(four(), live: live)
    var clock = base
    hub.desk.now = { clock }
    let full = page(hub), card = full.card
    hub.desk.changed = { full.tick() }
    check(card.isHidden && !full.sessions.isHidden, "no request, no card")
    live.requests = [request(hub)]
    full.tick()
    full.layoutSubtreeIfNeeded()
    check(!card.isHidden && full.sessions.isHidden, "a request takes the page's whole body")
    var said = words(card)
    check(said.contains("Run command?") && said.contains("Claude · \(AgentWords(live.requests[0].session, hub: hub)!.title.quoted) · storefront") && card.text.string == "npm run build", "the question, the place and the command")
    check(card.clock.stringValue == "4s" && said.contains { $0.contains("Build the shop for release") }, "its clock and description: \(card.clock.stringValue)")
    guard let buttons = card.buttons else { return check(false, "buttons") }
    check(!buttons.deny.isHidden && !buttons.always.isHidden && !buttons.allow.isHidden && buttons.show.isHidden && buttons.open.isHidden, "Deny, Always, Allow")
    check(buttons.always.toolTip == "Always allows: Bash(npm run build:*), in every project that uses this Claude Code folder" && buttons.always.accessibilityHelp() == buttons.always.toolTip, "Always shows its exact rule")
    for b in [buttons.deny, buttons.always, buttons.allow] { check(b.keyEquivalent.isEmpty, "\(b.title) has no shortcut") }
    check(descendants(card).contains { $0 is AgentUsageCanvas && !$0.isHiddenOrHasHiddenAncestor && $0.frame.height > 0
      && $0.accessibilityLabel() == "Always allows: Bash(npm run build:*), in every project that uses this Claude Code folder" }, "how far Always reaches is on the card, before a press")
    try save(card, "A1-card", scale: 2.592)
    press(buttons.allow)
    clock = base.addingTimeInterval(0.4)
    press(buttons.deny)
    check(live.answered.isEmpty && !card.isHidden, "nothing happens in the first half second")
    clock = base.addingTimeInterval(3)
    full.tick()
    check(card.buttons === buttons && card.clock.stringValue == "7s", "the clock runs, the buttons stay")
    press(buttons.allow)
    check(live.answered.count == 1 && live.answered.first?.answer == .allow, "then Allow is sent, once")
    full.tick()
    check(words(card).contains("Sent") && card.buttons?.allow.isHidden == true && card.buttons?.deny.isHidden == true, "the card says Sent")
    try save(card, "card-sent")
    press2(buttons.deny)
    check(live.answered.count == 1, "a second press on the old card sends nothing")
    live.requests = []
    full.tick()
    check(!card.isHidden, "Sent stays a moment after the source let it go")
    clock = base.addingTimeInterval(6)
    full.tick()
    check(card.isHidden && !full.sessions.isHidden, "then the sessions are back")

    // Two wait: the oldest first, and new buttons for the next.
    let one = request(hub, "git push origin notes", ago: 30), two = request(hub, "docs/guide.md", kind: .edit, ago: 5, answers: [.deny, .allow])
    live.requests = [one, two]
    full.tick()
    check(card.text.string == one.body && card.clock.stringValue.hasPrefix("1 of 2"), "the oldest first, 1 of 2: \(card.clock.stringValue)")
    let old = card.buttons
    clock = clock.addingTimeInterval(1)
    live.requests = [two]
    full.tick()
    check(card.text.string == two.body && card.buttons !== old && words(card).contains("Edit file?"), "the next takes its place")
    check(card.buttons?.always.isHidden == true, "no Always without a rule")
    let before = live.answered.count
    press2(old?.allow)
    check(live.answered.count == before, "a press that began on the old card answers nothing: its request has left")
    press(card.buttons?.deny)
    check(live.answered.count == before, "a changed card waits half a second again")
    clock = clock.addingTimeInterval(2)
    full.tick()
    check(card.text.string == two.body && !words(card).contains("Sent"), "the next is still there, and nothing was sent")
    press(card.buttons?.deny)
    check(live.answered.count == before + 1 && live.answered.last?.id == two.id && live.answered.last?.answer == .deny, "after the wait it is answered, once")
    clock = clock.addingTimeInterval(1)
    live.requests = []
    clock = clock.addingTimeInterval(3)
    full.tick()

    // It didn't go out; and one that can't be answered here.
    live.works = false
    live.requests = [request(hub)]
    full.tick()
    clock = clock.addingTimeInterval(1)
    press(card.buttons?.allow)
    check(words(card).contains { $0.hasPrefix("Not sent") } && card.buttons?.open.isHidden == false, "an answer that didn't go out says so, with Open")
    var opened: UUID?
    full.review = { opened = $0 }
    let elsewhere = request(hub, answers: [])
    live.requests = [elsewhere]
    full.tick()
    clock = clock.addingTimeInterval(1)
    said = words(card)
    check(said.contains { $0.hasPrefix("Answer this in Claude. Build the shop") } && card.buttons?.allow.isHidden == true && card.buttons?.deny.isHidden == true, "no answers: it says where")
    try save(card, "card-elsewhere")
    press(card.buttons?.open)
    check(opened == elsewhere.session, "Open goes to its app")

    // A long command scrolls; nothing in it hides.
    live.requests = [request(hub, (1...40).map { "echo line \($0)" }.joined(separator: "\n"))]
    full.tick()
    full.layoutSubtreeIfNeeded()
    check(card.command.overflows && card.command.acceptsFirstResponder && words(card).contains("Scroll to see all of it"), "a long command scrolls and says so")
    try save(card, "card-long")
    // Why there is no Allow stands on the card whole, whatever comes before it.
    let place = "Runs in ~/Projects/storefront/node_modules/.cache/build, outside the project."
    for (i, note) in [AgentAsk.untried("Claude Code", "2.1.400"), place + " " + AgentAsk.untried("Claude Code", "2.1.400")].enumerated() {
      var one = request(hub, (1...12).map { "echo line \($0)" }.joined(separator: "\n"), answers: [])
      one.note = note
      live.requests = [one]
      full.tick()
      full.layoutSubtreeIfNeeded()
      check(card.noteFits && words(card).contains { $0.contains("yet, so you can only open this.") }, "why it can only be opened, whole: \(i)")
      check(card.command.frame.height >= 52 && card.command.overflows && card.buttons?.allow.isHidden == true && card.buttons?.open.isHidden == false, "the command keeps its lines, and only Open: \(i)")
      check(card.subviews.filter { !$0.isHidden && $0 is AgentUsageCanvas && $0.frame.height < 100 }.allSatisfy { $0.frame.minY >= card.command.frame.maxY - 1 && $0.frame.maxY <= card.bounds.height - 40 }, "between the command and the buttons: \(i)")
      try save(card, "card-only-open-\(i)")
    }
    // The first time it shows, before it has its size.
    let early = AgentRequestCard(hub: hub)
    early.show(hub.desk.item(hub).map { .init(request: request(hub), phase: .asks, count: $0.count, covered: false) })
    early.frame = card.frame
    early.layoutSubtreeIfNeeded()
    check(early.noteFits && early.buttons?.allow.isHidden == false, "Allow is there though it was made without a size")
    // One that doesn't fit even so: nothing can be allowed beside words that can't be read. The rule of Always goes first.
    for (n, fits) in [(1, true), (12, false)] {
      var one = request(hub, "rm -r build")
      one.note = "Runs in " + String(repeating: "a-long-folder-name/", count: n * 4) + "site, outside the project."
      live.requests = [one]
      full.tick()
      full.layoutSubtreeIfNeeded()
      card.needsLayout = true
      card.layoutSubtreeIfNeeded()
      let b = card.buttons
      check(card.noteFits == fits && b?.allow.isHidden == !fits && b?.open.isHidden == fits && b?.deny.isHidden == false && (fits || b?.always.isHidden == true), "a note of \(one.note!.count) signs: Allow only when all of it shows")
      try save(card, "card-note-\(n)")
    }
    // A rule of Always is agreed to only when all of it can be read. The longest that fits is found word by word.
    func rule(_ count: Int) -> (words: String, isWhole: Bool, buttons: AgentRequestButtons?) {
      var one = request(hub, "swift build")
      one.always = (1...count).map { "swift-build-\($0)" }.joined(separator: " ")
      live.requests = [one]
      full.tick()
      card.needsLayout = true
      card.layoutSubtreeIfNeeded()
      let text = "Always allows: " + one.always!, line = descendants(card).first { $0.accessibilityLabel() == text && !$0.isHiddenOrHasHiddenAncestor }
      let needs = (text as NSString).boundingRect(with: NSSize(width: card.bounds.width - 32, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin, attributes: [.font: NSFont.study(11, 450)]).height
      let isWhole = line.map { $0.frame.height >= needs && $0.frame.minY >= card.command.frame.maxY && $0.frame.maxY <= card.bounds.height - 45 } ?? false
      return (text, isWhole, card.buttons)
    }
    let first = (1...200).first { rule($0).buttons?.always.isHidden == true } ?? 0
    check(first > 20, "a rule too long for the card has no Always, one of several lines has: \(first)")
    if first > 1 {
      let fits = rule(first - 1)
      check(fits.buttons?.always.isHidden == false && fits.isWhole && fits.buttons?.always.toolTip == fits.words, "the longest rule that fits: Always, and every word of it above the buttons")
      try save(card, "card-rule-fits")
      for count in [first, 200] {
        let long = rule(count)
        check(long.buttons?.always.isHidden == true && !long.isWhole
          && !descendants(card).contains { $0 is AgentUsageCanvas && !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel()?.hasPrefix("Always allows: ") == true }, "a rule of \(count) words: no Always and no part of the rule")
        check(long.buttons?.allow.isHidden == false && long.buttons?.deny.isHidden == false, "Allow and Deny stay beside a rule of \(count) words")
      }
      try save(card, "card-rule-long")
    }
    let tricky = "echo a\u{202E}b\u{200B}c\u{7}"
    live.requests = [request(hub, tricky)]
    full.tick()
    check(card.text.string == "echo a\\u{202E}b\\u{200B}c\\u{7}", "characters that hide or reorder show as numbers: \(card.text.string.count)")

    // The person can put it aside, and a draft is never covered.
    full.tabs.picked?(1)
    check(card.isHidden && full.tabs.tabs[1].asks, "Sessions again: the sessions, with a dot")
    full.tabs.picked?(1)
    check(!card.isHidden && !full.tabs.tabs[1].asks, "and back")
    full.tabs.picked?(2)
    check(card.isHidden && full.tabs.tabs[1].asks, "another tab keeps its page, with a dot on Sessions")
    live.requests = []
    full.tabs.picked?(1)
    full.tick()
    full.sessions.composer?.field.stringValue = "half a reply"
    live.requests = [request(hub)]
    full.tick()
    check(card.isHidden && full.tabs.tabs[1].asks, "a draft is not covered")
  }

  /// Presses whatever state the button is in, as a press that began earlier would.
  /// What stands at the right of a finished command, as it is painted and not as it is spoken.
  static func finished() throws {
    let list = AgentCommandList(), now = Date()
    list.frame = NSRect(x: 0, y: 0, width: 400, height: 50)
    list.show([AgentCommand(id: "1", text: "true", started: now.addingTimeInterval(-60), ended: now.addingTimeInterval(-50)),
               AgentCommand(id: "2", text: "false", started: now.addingTimeInterval(-40), ended: now.addingTimeInterval(-30), failed: true)], at: now, activity: 0)
    list.layoutSubtreeIfNeeded()
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = list.bounds.size
    list.cacheDisplay(in: list.bounds, to: rep)
    // The newest stands first. Each word is told by its own width and colour.
    for (row, words, isRed) in [(0, "failed  10s", true), (1, "ok  10s", false)] {
      var left = 800, reds = 0
      for y in Int(CGFloat(row) * AgentCommandList.line * 2) + 2..<Int(CGFloat(row + 1) * AgentCommandList.line * 2) - 2 {
        for x in 400..<800 {
          guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.2 else { continue }
          left = min(left, x)
          if c.redComponent > c.greenComponent + 0.15 { reds += 1 }
        }
      }
      let wide = Study.width(words, .study(10, 500, tabular: true))
      check(abs(CGFloat(800 - left) / 2 - wide) < 3.5, "\(words) is painted, \(CGFloat(800 - left) / 2) pt of \(wide)")
      check(isRed ? reds > 20 : reds == 0, "\(words) \(isRed ? "in red" : "not in red"): \(reds)")
    }
    try save(list, "commands-finished")
  }

  static func press2(_ button: StudyButton?) { button?.run?() }

  static let notch = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)

  static func banner() throws {
    let live = Live(), hub = world(four(), live: live)
    var clock = base
    hub.desk.now = { clock }
    let rest = AgentDashboardRest(hub: hub, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
    hub.desk.changed = { rest.refresh() }
    rest.configure([notch])
    let banner = rest.banner
    check(rest.current != nil && banner.panels.isEmpty, "badges at rest, no banner")
    live.requests = [bare(request(hub))]
    rest.refresh()
    guard let panel = banner.panels.first, let face = banner.faces.first else { return check(false, "a banner") }
    check(rest.current == nil, "the badges give way")
    check(!panel.canBecomeKey && !panel.canBecomeMain && !panel.isKeyWindow && NSApp.keyWindow == nil && panel.styleMask.contains(.nonactivatingPanel), "it can't take the keyboard")
    check(words(face).contains("Claude needs permission") && words(face).contains { $0.hasSuffix(", Run command · npm run build") }, "who and what")
    check(face.view == nil && face.buttons?.allow.isHidden == false && face.buttons?.deny.isHidden == false, "Deny and Allow")
    face.layoutSubtreeIfNeeded()
    check(words(face).contains { $0.contains(AgentWords(live.requests[0].session, hub: hub)!.title.quoted) } && ink(face, NSRect(x: 72.5, y: 17, width: 200, height: 14)) > 40, "which one, on a line above")
    try save(face, "A3-banner", scale: 2.592)
    press(face.buttons?.allow)
    check(live.answered.isEmpty, "nothing in the first half second")
    clock = clock.addingTimeInterval(1)
    press(face.buttons?.allow)
    check(live.answered.map(\.answer) == [.allow] && words(face).contains("Sent"), "Allow, then Sent")
    try save(face, "banner-sent")
    live.requests = []
    clock = clock.addingTimeInterval(2)
    rest.refresh()
    check(banner.panels.isEmpty && rest.current != nil, "then the badges are back")

    var viewed = 0
    banner.view = { _ in viewed += 1 }
    for (name, body) in [("long", String(repeating: "npm run build && ", count: 9)), ("lines", "npm ci\nrm notes.txt"), ("hidden", "echo a\u{202E}b")] {
      live.requests = [bare(request(hub, body))]
      rest.refresh()
      let face = banner.faces.first
      check(face?.view != nil && face?.buttons?.allow.isHidden == true && face?.buttons?.deny.isHidden == false, "\(name): View in place of Allow")
      check(face.map { words($0).contains { $0.contains("Run command · ") } } == true, "\(name): what it is")
      if name == "lines", let face { face.layoutSubtreeIfNeeded(); try save(face, "banner-view") }
      if let view = face?.view { view.run?() }
    }
    check(viewed == 3, "View opens the page")

    // Whatever the card says beside the command can be read before Allow: whole in the notch, or on the card.
    let long = "Claude says: “Clean up what the old build left behind, then look whether anything else was still in that folder”"
    for (name, place, note, lines) in [
      ("words", nil, "Claude says: “Clean up”", 1), ("place", "Runs in old/site.", "Runs in old/site.", 1),
      ("link", "Really changes secrets/keys.txt.", "Really changes secrets/keys.txt.", 1),
      ("both", "Runs in old/site.", "Runs in old/site. " + long, 2),
      ("a little too long", "Runs in old/site.", "Runs in old/site. " + long + " and one more of its sentences, which needs a third line", 0),
      ("a place that the note leaves out", "Runs in old/site.", "Claude says: “Clean up”", -1), ("a place without a note", "Runs in old/site.", nil, 0),
    ] as [(String, String?, String?, Int)] {
      // It takes the place of one without a note, first another request and then the same one.
      for same in [false, true] {
        let plain = bare(request(hub, "rm -r build"))
        live.requests = [plain]
        rest.refresh()
        check(banner.faces.first?.buttons?.allow.isHidden == false && banner.faces.first?.view == nil && banner.faces.first?.note == nil, "\(name): without a note, Allow")
        var noted = same ? plain : bare(request(hub, "rm -r build"))
        (noted.place, noted.note) = (place, note)
        live.requests = [noted]
        rest.refresh()
        clock = clock.addingTimeInterval(1)
        guard let face = banner.faces.first, let b = face.buttons else { check(false, "\(name): a banner"); continue }
        face.layoutSubtreeIfNeeded()
        let added = CGFloat(max(lines, lines < 0 ? 1 : 0)) * 14
        check(b.allow.isHidden == (lines < 1) && (face.view != nil) == (lines < 1) && !b.deny.isHidden && b.always.superview == nil, lines < 1 ? "\(name): View and Deny, no Allow" : "\(name): Allow and Deny")
        check(face.note == (lines == 0 ? nil : note) && words(face).contains { $0.contains("rm -r build" + (lines == 0 ? "" : ", " + note!)) }, "\(name): the note whole or not at all: \(face.note ?? "none")")
        check(face.frame.height == 88 + added && banner.panels.first?.frame.height == notch.notchRect.height + 88 + added && banner.panels.count == 1, "\(name): room for \(lines) lines: \(face.frame)")
        for line in 0..<max(lines, 0) { check(ink(face, NSRect(x: 72.5, y: 72.5 + CGFloat(line) * 14, width: 420, height: 14)) > 40, "\(name): line \(line + 1) is drawn") }
        try save(face, "banner-note-" + name.replacingOccurrences(of: " ", with: "-"))
        if lines < 1 {
          let seen = viewed, answered = live.answered.count
          face.view?.run?()
          check(viewed == seen + 1 && live.answered.count == answered, "\(name): View answers nothing")
        }
      }
    }
    // Covered, a note shows nowhere, and nothing can be allowed.
    hub.agentPrivacy = true
    var noted = bare(request(hub, "rm -r build"))
    noted.note = "Claude says: “Clean up”"
    live.requests = [noted]
    rest.refresh()
    check(banner.faces.first?.note == nil && banner.faces.first?.view != nil && banner.faces.first?.buttons?.allow.isHidden == true && banner.faces.first?.frame.height == 88, "in Privacy mode View, and no note")
    hub.agentPrivacy = false
    live.requests = [request(hub, ago: 20), request(hub, "ls", ago: 3, agent: "Codex")]
    rest.refresh()
    check(banner.faces.first.map { words($0).contains { $0.contains("1 of 2") } } == true, "two wait: 1 of 2")
    if let face = banner.faces.first { face.layoutSubtreeIfNeeded(); try save(face, "banner-two") }
    rest.blocked = { true }
    rest.refresh()
    check(banner.panels.isEmpty && rest.current == nil, "with the notch open there is no banner")
    rest.blocked = { false }
    live.requests = [request(hub, answers: [])]
    rest.refresh()
    check(banner.faces.first?.buttons?.open.isHidden == false && banner.faces.first?.view == nil, "no answers: Open")
    check(!hub.desk.announces(live.requests[0].id), "a request is announced once")
    rest.configure([])
    check(banner.panels.isEmpty, "no screens, no banner")
  }

  // MARK: Privacy

  static func privacy() throws {
    let live = Live()
    live.updated = Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date())
    let hub = world(four(), live: live)
    OrbitWorkspace.shared = hub
    var clock = base
    hub.desk.now = { clock }
    let full = page(hub)
    hub.desk.changed = { full.tick() }
    if let s = hub.data.sessions.first(where: { hub.agents.details[$0.id]?.rate == 14 }) { press(full.sessions.rows[s.id]) }
    let secrets = ["storefront", "library", "docs", "site", "notes", "parser", "Rewrite", "limit to", "user guide", "npm", "Parser", "cargo", "README", "build", "release"]
    func leaks(_ views: [NSView]) -> [String] { views.flatMap(words).filter { word in secrets.contains { word.contains($0) } } }
    check(!hub.agentPrivacy && leaks([full]).count > 5, "off by default")
    press(full.eye)
    check(hub.agentPrivacy && full.eye?.accessibilityValue() as? String == "On", "the eye turns it on")
    press(full.sessions.folder)
    full.tick()
    let list = SessionsPage(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
    list.show(agents: true)
    list.layoutSubtreeIfNeeded()
    let watch = NotchSessionsPage()
    watch.frame = NSRect(x: 0, y: 0, width: 450, height: 300)
    watch.refresh()
    check(leaks([full, list, watch]).isEmpty, "no title, folder, command or activity anywhere: \(leaks([full, list, watch]).count)")
    let said = words(full)
    check(said.contains { $0.contains("Hidden") } && said.contains { $0.contains("Working...") } && said.contains { $0.contains("152K") || $0.contains("152000") }, "Hidden, Working..., and the numbers stay")
    press(full.sessions.folder)
    full.tick()
    full.layoutSubtreeIfNeeded()
    try save(full, "A5-privacy-sessions", scale: 2.592)
    let rest = AgentDashboardRest(hub: hub, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
    rest.configure([notch])
    let first = request(hub), second = request(hub, "ls -la notes", ago: 1)
    live.requests = [first, second]
    full.tick()
    full.layoutSubtreeIfNeeded()
    rest.refresh()
    check(leaks([full.card] + rest.banner.faces).isEmpty, "nor in the card and the banner")
    let b = full.card.buttons
    check(words(full.card).contains("Requires approval") && b?.show.isHidden == false && b?.always.isHidden == true && b?.allow.isEnabled == false && b?.deny.isEnabled == true && b?.deny.isHidden == false, "Deny works, Allow is off, Always is gone")
    check(rest.banner.faces.first?.view != nil && rest.banner.faces.first?.buttons?.allow.isHidden == true, "the banner offers View")
    if let face = rest.banner.faces.first { face.layoutSubtreeIfNeeded(); try save(face, "banner-privacy") }
    live.requests = [first]
    full.tick()
    full.layoutSubtreeIfNeeded()
    try save(full.card, "A4-privacy-card", scale: 2.592)
    live.requests = [first, second]
    full.tick()
    clock = clock.addingTimeInterval(1)
    press(full.card.buttons?.show)
    check(full.card.text.string == "npm run build" && full.card.buttons?.allow.isEnabled == true && full.card.buttons?.always.isHidden == false, "Show uncovers it")
    clock = clock.addingTimeInterval(1)
    live.requests = [second]
    full.tick()
    check(full.card.text.string.isEmpty && words(full.card).contains("Requires approval"), "and only that one")
    clock = clock.addingTimeInterval(1)
    press(full.card.buttons?.deny)
    check(live.answered.last?.answer == .deny, "Deny is sent while covered")
    rest.configure([])
    list.stop()
  }

  // MARK: Overview, Usage, Limits

  static func pages() throws {
    let live = Live(), hub = world(four(), live: live), full = page(hub)
    for tab in [0, 2, 3] {
      full.tabs.picked?(tab)
      full.layoutSubtreeIfNeeded()
      let said = words(full.pages).joined(separator: " ")
      if tab != 3 { check(said.contains("No tokens yet") && said.contains("Soltro counts from today"), "tab \(tab): from which day Orbit counts") }
      if tab != 2 { check(said.contains("No limits yet"), "tab \(tab): no limits yet") }
      check(!said.contains("0 tokens"), "tab \(tab): no made-up zero")
      try save(full, "page-\(tab)-empty")
    }
    let today = Calendar.current.startOfDay(for: Date()), now = Date()
    let sample = [48, 118, 34, 62, 15, 192, 97, 159, 52, 0, 90, 79]
    live.usage = sample.enumerated().flatMap { i, n -> [AgentUsageDay] in
      let day = Calendar.current.date(byAdding: .day, value: i - 11, to: today)!
      return [AgentUsageDay(day: day, provider: "Claude", tokens: n * 1000), AgentUsageDay(day: day, provider: "Codex", tokens: n * 300)]
    }
    live.limits = [AgentLimit(provider: "Claude", window: "5 hours", used: 64, resets: now.addingTimeInterval(7_500), at: now),
                   AgentLimit(provider: "Claude", window: "7 days", used: 93, resets: now.addingTimeInterval(200_000), at: now),
                   AgentLimit(provider: "Codex", window: "5 hours", used: 77, resets: now.addingTimeInterval(-60), at: now.addingTimeInterval(-9_000))]
    let chart = AgentUsageChart(live.usage, now: now)
    check(chart.first == 18 && chart.total() == sample.reduce(0, +) * 1300 && chart.total(last: 1) == 79 * 1300, "the sums are the source's own")
    var far = Calendar(identifier: .gregorian)
    far.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
    check(AgentUsageChart([AgentUsageDay(day: far.startOfDay(for: now), provider: "Claude", tokens: 5)], now: now).first ?? 0 >= 28, "a day counted in another zone keeps its place")
    // At noon and late in the evening, from the first zone of the day to one of the last.
    for hour in [12, 23] {
      let then = today.addingTimeInterval(Double(hour) * 3600 + 1800)
      for zone in [-10, 0, 9, 14] {
        far.timeZone = TimeZone(secondsFromGMT: zone * 3600)!
        let one = AgentUsageChart([AgentUsageDay(day: far.startOfDay(for: then), provider: "Claude", tokens: 5)], now: then)
        check(one.total(last: 2) == 5, "at \(hour):30, counted in GMT\(zone), perhaps further east, it is on the chart: \(String(describing: one.first))")
      }
    }
    for style in AgentChartStyle.allCases {
      hub.agentChart = style
      for tab in [0, 2] {
        full.tabs.picked?(tab)
        full.tick()
        try save(full, "page-\(tab)-\(style.rawValue)")
      }
    }
    full.tabs.picked?(2)
    check(words(full.pages).contains { $0.contains("Since ") }, "says since which day")
    full.tabs.picked?(3)
    let said = words(full.pages).joined(separator: " ")
    check(said.contains("64 percent") && said.contains("resets in 2h 5m"), "a limit and its time left")
    check(!said.contains("77") && said.contains("Reset since"), "a percentage past its reset is not shown")
    try save(full, "page-3")
  }

  // MARK: Settings and motion

  static func look() throws {
    let live = Live(), hub = world(four(), live: live)
    let full = page(hub)
    var changes = 0
    hub.onChange = { _ in changes += 1; full.tick() }
    for (width, name) in [(728.0, "B1"), (480, "look-narrow")] {
      let card = AgentLookSettings(hub: hub, width: width)
      card.layoutSubtreeIfNeeded()
      check(card.groups.map(\.tiles.count) == [3, 11, 3] && card.groups.allSatisfy { $0.tiles.filter(\.chosen).count == 1 }, "\(name): three choices of three, eleven and three")
      check(card.groups.flatMap(\.tiles).allSatisfy { $0.accessibilityRole() == .radioButton && $0.accessibilityLabel()?.isEmpty == false }, "\(name): each a radio button")
      try saveSettings(card, name)
    }
    let card = AgentLookSettings(hub: hub, width: 728)
    let said = words(card)
    for text in ["The same thirty days, drawn the way you read them best.", "Moves while an agent works, in your background’s colours.",
                 "Beside the status and in the wing of the closed notch."] { check(said.contains(text), text) }
    press(card.groups[0].tiles[2])
    press(card.groups[1].tiles[1])
    check(hub.agentChart == .line && hub.agentEffect == .ascii && hub.agentThinking == .orbit && changes == 2, "a choice is saved and told at once")
    card.layoutSubtreeIfNeeded()
    try saveSettings(card, "B2")
    card.groups[2].tiles[0].keyDown(with: key(124))
    card.groups[2].tiles[1].keyDown(with: key(124))
    check(hub.agentThinking == .system && card.icon.kind == .icon(.system), "the arrows move the choice")
    check(descendants(full).compactMap { $0 as? AgentMotionView }.map(\.kind).contains(.icon(.system)), "the open page follows")
    try saveSettings(card, "B3")
    let rest = AgentDashboardRest(hub: hub, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
    rest.configure([notch])
    check(rest.current?.thinking == .system, "and the closed notch")
    let again = OrbitWorkspace()
    again.connect(defaults: hub.defaults!)
    check(again.agentChart == .line && again.agentEffect == .ascii && again.agentThinking == .system, "and the next launch")

    // Motion: only in a window that can be seen, with an agent at work, and never with Reduce Motion.
    let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 300, height: 60))
    panel.orderFrontRegardless() // under the guard, out of sight: Core Animation drops what plays in a window that isn\'t in
    defer { panel.orderOut(nil) }
    let strip = AgentMotionView(.square(.halftone))
    strip.frame = NSRect(x: 10, y: 10, width: 44, height: 44)
    panel.contentView?.addSubview(strip)
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in true }
    strip.layoutSubtreeIfNeeded()
    check(!strip.isMoving && strip.isHidden, "no agent at work: still")
    strip.running = true
    check(strip.isMoving, "at work and seen: it moves")
    for kind in AgentEffect.allCases.map(AgentMotionView.Kind.square) + AgentThinking.allCases.map(AgentMotionView.Kind.icon) {
      strip.kind = kind
      check(strip.isMoving && wait { moving(strip) > 0 }, "\(kind) moves")
    }
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    check(!strip.isMoving && moving(strip) == 0, "asleep: it stops")
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    check(strip.isMoving, "awake: it goes on")
    panel.contentView?.isHidden = true
    check(!strip.isMoving, "hidden: it stops")
    panel.contentView?.isHidden = false
    AgentMotionView.isSeen = { _ in false }
    NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: panel)
    check(!strip.isMoving, "covered: it stops")
    AgentMotionView.isSeen = { _ in true }
    AgentMotionView.reduceMotion = { true }
    strip.running = false
    strip.running = true
    check(!strip.isMoving && !strip.isHidden && moving(strip) == 0, "Reduce Motion: a still picture")
    AgentMotionView.reduceMotion = { false }
    rest.configure([])
  }

  // MARK: Connect

  final class Connection: AgentConnection {
    let words = ["Orbit adds a small helper to this folder's settings.json."]
    let usualFolder = URL(fileURLWithPath: "/tmp/made-up/.claude", isDirectory: true)
    var connected: [URL] = []
    var fails = false
    private(set) var writes = 0
    func proposal(_ folder: URL, connects: Bool) throws(AgentConnectTrouble) -> AgentConnectProposal {
      if fails { throw AgentConnectTrouble(words: "That isn't a Claude Code folder.") }
      return AgentConnectProposal(folder: folder, connects: connects, text: (1...30).map { (connects ? "+ " : "- ") + "\"line \($0)\"" }.joined(separator: "\n")) { [weak self] () throws(AgentConnectTrouble) in
        guard let self else { return }
        writes += 1
        connected = connects ? connected + [folder] : connected.filter { $0 != folder }
      }
    }
  }

  static func connect() throws {
    check(AgentConnect.connection == nil, "no connection in the app until one is named")
    let source = Connection()
    var rebuilt = 0
    let connect = AgentConnect(source) { rebuilt += 1 }
    func shown() -> [NSView] {
      connect.rows(width: 460, line: { title, control in
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 28)), label = NSTextField(labelWithString: title)
        label.frame = NSRect(x: 0, y: 5, width: 300, height: 18)
        control.frame.origin = NSPoint(x: 460 - control.frame.width, y: 1)
        row.addSubview(label)
        row.addSubview(control)
        return row
      }, text: { NSTextField(labelWithString: $0) })
    }
    func pill(_ name: String) -> OrbitPillButton? {
      shown().flatMap { [$0] + descendants($0) }.compactMap { $0 as? OrbitPillButton }.first { $0.accessibilityName?.hasPrefix(name) == true }
    }
    pill("Connect Claude Code")?.onPress?()
    check(source.writes == 0 && connect.asking?.connects == true && rebuilt == 1, "Connect shows the change first and writes nothing")
    let texts = shown().flatMap { [$0] + descendants($0) }.compactMap { ($0 as? NSTextView)?.string }
    check(texts.contains { $0.contains("line 1") && $0.contains("line 30") }, "the whole change is there")
    check(shown().flatMap(words).contains { $0.contains("small helper") }, "with what the person says yes to")
    pill("Cancel")?.onPress?()
    check(source.writes == 0 && connect.asking == nil, "Cancel changes nothing")
    pill("Connect Claude Code")?.onPress?()
    pill("Connect Claude Code")?.onPress?()
    check(source.writes == 1 && source.connected.count == 1, "then Connect writes it once")
    check(pill("Connect Claude Code") == nil && pill("Disconnect Claude Code") != nil, "a connected folder offers Disconnect")
    pill("Disconnect Claude Code")?.onPress?()
    check(source.writes == 1 && connect.asking?.connects == false, "Disconnect shows its change too")
    pill("Disconnect Claude Code")?.onPress?()
    check(source.writes == 2 && source.connected.isEmpty, "then it is out again")
    source.fails = true
    connect.pickFolder = { URL(fileURLWithPath: "/tmp/elsewhere") }
    pill("Choose")?.onPress?()
    check(connect.trouble == "That isn't a Claude Code folder." && shown().flatMap(words).contains("That isn't a Claude Code folder."), "trouble is said in words")
  }

  static func moving(_ view: NSView) -> Int {
    func count(_ layer: CALayer) -> Int { (layer.animationKeys()?.count ?? 0) + ((layer.sublayers ?? []) + [layer.mask].compactMap { $0 }).reduce(0) { $0 + count($1) } }
    return view.layer.map(count) ?? 0
  }
  static func key(_ code: UInt16) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                     characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
  }
  static func saveSettings(_ card: AgentLookSettings, _ name: String) throws {
    let ground = NotchDrawing { rect in LibraryPalette.settingsCard.setFill(); rect.fill() }
    ground.frame = NSRect(x: 0, y: 0, width: card.frame.width + 32, height: card.frame.height + 32)
    card.setFrameOrigin(NSPoint(x: 16, y: 16))
    ground.addSubview(card)
    try save(ground, name, scale: name.hasPrefix("B") ? 2.83 : 2)
    card.removeFromSuperview()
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
    try logos()
    let only = CommandLine.arguments.dropFirst().first
    for (name, run) in [("sessions", sessions), ("card", card), ("finished", finished), ("banner", banner), ("privacy", privacy), ("pages", pages), ("look", look), ("connect", connect)] as [(String, () throws -> Void)]
      where only == nil || only == name { try run() }
    print("PICTURES " + FileManager.default.currentDirectoryPath + "/pictures")
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS Agents pages with made-up agents")
  }
}
