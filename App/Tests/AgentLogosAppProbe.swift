import AppKit
import ClipCore

/// The logos on the Sessions page: every agent's file is there and draws, a command shows the agent it starts and no
/// other program, Privacy mode shows none, and pictures of the page with all logos loaded. Every agent is made up.
@main
@MainActor
enum AgentLogosAppProbe {
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String, _ seen: @autoclosure () -> Any = "") {
    if ok { passed += 1 } else { missed += 1; print("MISS \(what) \(seen())") }
  }

  // MARK: Files

  static var art: [NSImage] = []
  /// The host has no asset catalog. Its manifest names the checkout it was built from.
  static func load(_ folder: String) throws -> Set<String> {
    let manifest = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
    guard let match = manifest.firstMatch(of: /name:"ClipCore",path:"([^"]+)\/Packages\/ClipCore"/) else { check(false, "the checkout"); return [] }
    struct Contents: Decodable { struct Image: Decodable { let filename: String }; let images: [Image] }
    let files = FileManager.default, catalog = URL(fileURLWithPath: String(match.1) + "/App/Resources/Assets.xcassets/" + folder)
    var names: Set<String> = []
    for set in try files.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil) where set.pathExtension == "imageset" {
      let name = set.deletingPathExtension().lastPathComponent
      let listed = try JSONDecoder().decode(Contents.self, from: Data(contentsOf: set.appendingPathComponent("Contents.json"))).images.map(\.filename)
      check(listed == (try files.contentsOfDirectory(atPath: set.path).filter { $0 != "Contents.json" }), "\(name): its file and Contents.json agree")
      guard let file = listed.first, let image = NSImage(contentsOf: set.appendingPathComponent(file)), image.setName(name) else { check(false, "\(name): readable"); continue }
      art.append(image)
      names.insert(name)
    }
    return names
  }

  /// Pixels that stand out from the page's ground.
  static func visible(_ side: Int, _ draw: (NSRect) -> Bool) -> (drawn: Bool, share: Double) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let rect = NSRect(x: 0, y: 0, width: side, height: side)
    NSColor(deviceRed: 0.06, green: 0.05, blue: 0.09, alpha: 1).setFill()
    rect.fill()
    let drawn = draw(rect)
    NSGraphicsContext.restoreGraphicsState()
    let data = rep.bitmapData!, count = (0..<side * side).count { i in (0..<3).contains { abs(Int(data[i * 4 + $0]) - 16) > 60 } }
    return (drawn, Double(count) / Double(side * side))
  }

  static let companies: [CompanyLogo] = [.claude, .codex, .gemini, .cursor, .copilot, .opencode, .aider, .goose, .amp, .grok, .herdr]
  static func logos() throws {
    for logo in companies { check(!visible(24, AgentProgram.company(logo).draw).drawn, "\(logo) claims to draw without its file") }
    _ = try load("CompanyLogos")
    for logo in companies {
      for side in [21, 24, 48] {
        let (drawn, share) = visible(side, AgentProgram.company(logo).draw)
        check(drawn && share > 0.08, "\(logo) stands out at \(side) pixels", share)
      }
    }
  }

  static func contrast(_ a: NSColor, _ b: NSColor) -> Double {
    func light(_ c: NSColor) -> Double {
      let c = c.usingColorSpace(.sRGB)!, parts = [c.redComponent, c.greenComponent, c.blueComponent].map { Double($0) }.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
      return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
    }
    let (x, y) = (light(a), light(b))
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
  }

  // MARK: Commands

  static func commands() {
    let known: [(String, AgentProgram)] = [
      ("gemini scripts/build.py", .company(.gemini)), ("/usr/bin/gemini -B x.py", .company(.gemini)),
      ("cd ~/Projects/site && codex run build", .company(.codex)), ("cd Packages/ClipCore && cursor-agent test 2>&1 | tail -4", .company(.cursor)), ("claude status --short", .company(.claude)),
      ("W=/tmp/work; echo \"gemini\"; claude -C \"$W\" log", .company(.claude)), ("A=\"b c\" NODE_ENV=test goose index.js", .company(.goose)), ("sudo -n amp ps", .company(.amp)),
      ("timeout 60 grok test", .company(.grok)), ("for i in 1 2; do aider test ./...; done", .company(.aider)), ("(cd web && copilot run dev) &", .company(.copilot)), ("opencode pr view 12", .company(.opencode)),
      ("echo one\nhc test.db .schema", .company(.herdr)), ("hc send t2 \"hello\"", .company(.herdr)), ("claude -p \"look\"", .company(.claude)), ("codex exec x", .company(.codex)),
      ("cat <<EOF > notes.txt\nhello\nEOF\nclaude add notes.txt", .company(.claude)), ("cat <<EOF | claude apply\nx\nEOF", .company(.claude)), ("gemini - <<'P'\nclaude = 1\nP", .company(.gemini)),
      ("cat <<-'A B' <<C\none\n\tA B\ntwo\nC\ncodex test", .company(.codex)), ("cat <<< word\nclaude log", .company(.claude)), ("echo $((1 << 2))\nclaude log", .company(.claude)),
    ]
    for (text, program) in known { check(AgentProgram(text) == program, text, AgentProgram(text) as Any) }
    for text in ["", "   ", "ls -la", "echo gemini", "echo 'x; gemini y'", "echo \"a && claude b\"", "cat claude", "grep -r cursor-agent .", "Run the last probes", "Go through the logs", "\"gemini\"", "codexx", "amps", "claudette",
                 "cd gemini", "Edit goose.ts", "X=gemini", "\\",
                 "cat <<EOF\nclaude is a tool\nEOF", "cat <<'EOF' > a.txt\nclaude log\nEOF\nls", "tee a <<-EOF\n\tclaude log\n\tEOF", "cat << \"EOF\"\nx; claude log", "cat <<A <<B\nclaude a\nA\nclaude b\nB\n", "cat <<EOF\r\nclaude a\r\nEOF\r\nls"] {
      check(AgentProgram(text) == nil, "\"\(text)\" shows no program", AgentProgram(text) as Any)
    }
    // Other programs have no logo here, and stand for nothing else.
    for text in ["git status --short", "gh pr view 12", "npm run build", "npx x", "pnpm i", "yarn", "bun run dev", "deno run x.ts", "node index.js", "tsc", "python3 x.py", "python3.12 -m pytest", "pip3 install x",
                 "ruby x.rb", "cargo test", "go test ./...", "swift build", "docker ps", "kubectl get pods", "psql x", "sqlite3 x.db", "prisma generate", "vercel deploy"] {
      check(AgentProgram(text) == nil, "\"\(text)\" has no logo", AgentProgram(text) as Any)
    }
    let long = String(repeating: "echo hello; ", count: 60_000), began = Date()
    for _ in 0..<100 { _ = AgentProgram(long) }
    check(Date().timeIntervalSince(began) < 1, "a long command costs no more", Date().timeIntervalSince(began))
  }

  /// The command list with one finished command: is anything in the room of the logo, and where do the words begin.
  static func signs() {
    func columns(_ text: String) -> [Bool] {
      let list = AgentCommandList(), size = NSSize(width: 300, height: 25), scale = 2
      list.frame = NSRect(origin: .zero, size: size)
      list.show([AgentCommand(id: "1", text: text, started: now.addingTimeInterval(-9), ended: now.addingTimeInterval(-8))], at: now, activity: 0)
      list.layoutSubtreeIfNeeded()
      let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
      rep.size = size
      list.cacheDisplay(in: list.bounds, to: rep)
      return (0..<80).map { x in (0..<rep.pixelsHigh).contains { (rep.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.1 } }
    }
    let plain = columns("git log"), known = columns("claude log"), room = Int(AgentCommandList.lead) * 2
    check(plain.prefix(room).contains(true), "a command without a logo has the terminal's sign, not a hole")
    check(known.prefix(room).contains(true), "a command of an agent has its logo")
    // "g" and "c" begin within a point of each other.
    let begins = [plain, known].map { $0.dropFirst(room - 4).firstIndex(of: true) ?? 0 }
    check(begins.allSatisfy { $0 >= room - 4 && $0 <= room + 5 } && abs(begins[0] - begins[1]) <= 3, "the words begin at the same place", begins)
  }

  // MARK: The page

  private actor Source: AgentAdapter {
    nonisolated let source = AgentSource.herdr
    private var waiting: [AgentReport]
    init(_ waiting: [AgentReport]) { self.waiting = waiting }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] { defer { waiting = [] }; return waiting }
    func close() async {}
  }
  private final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], limits: [AgentLimit] = []
    var updated: Date? = Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date())
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }
  typealias Pane = (provider: String, name: String, state: AgentSession.State, ago: Double, ask: AgentSaid.Ask?, jobs: Int, runs: String?)
  static let now = Date()
  static let panes: [Pane] = [
    ("Claude", "Release notes", .waiting, 540, .permission, 0, nil), ("Claude", "Rewrite checkout page", .working, 116, nil, 0, "npm run typecheck"),
    ("Codex", "Add a limit to the queue", .working, 250, nil, 0, "cargo test queue"), ("Gemini", "Search index", .working, 2_760, nil, 0, "python3 tools/index.py --all"),
    ("Cursor", "Settings page", .working, 60, nil, 0, nil), ("Claude", "Nightly build", .yourTurn, 1_440, nil, 2, "swift build -c release"),
    ("OpenCode", "Image cache", .yourTurn, 580, nil, 1, "claude -p \"check the cache\""), ("Codex", "User guide", .yourTurn, 10_900, nil, 0, nil),
    ("Copilot", "Fix the login test", .yourTurn, 700, nil, 0, nil), ("Grok", "Read the brief", .yourTurn, 90_000, nil, 0, nil),
    ("Goose", "Clean up the logs", .ended, 4_000, nil, 0, nil), ("Aider", "Rename the module", .ended, 9_000, nil, 0, nil),
  ]

  static func world(_ panes: [Pane]) -> OrbitWorkspace {
    let reports = panes.enumerated().map { i, p in
      AgentReport(provider: p.provider, key: NativeKey(provider: p.provider, digest: "\(i)"), state: Fact(value: p.state == .ended ? .working : p.state, source: .herdr, at: now.addingTimeInterval(-p.ago)),
        started: Fact(value: now.addingTimeInterval(-90_000 - Double(i)), source: .herdr, at: now),
        ended: p.state == .ended ? Fact(value: now.addingTimeInterval(-p.ago), source: .herdr, at: now) : nil, project: Fact(value: "storefront", source: .herdr, at: now),
        said: AgentSaid(place: "t\(i + 2)", name: nil, title: p.name, words: nil, ask: p.ask, progress: nil, jobs: p.jobs, job: p.jobs > 0 ? p.runs : nil, since: now.addingTimeInterval(-p.ago)))
    }
    let source = Source(reports), hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [source] }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-logos-" + UUID().uuidString)!)
    hub.live = Live()
    OrbitWorkspace.shared = hub
    hub.startDiscovery(pageOpen: { true }, paused: { false })
    let end = Date(timeIntervalSinceNow: 10)
    while hub.data.sessions.count < panes.count, Date() < end { hub.pollDiscovery(idle: false); RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    check(hub.data.sessions.count == panes.count, "every agent has a row", hub.data.sessions.count)
    for p in panes where p.state == .working {
      guard let s = hub.data.sessions.first(where: { AgentWords($0.id, hub: hub)?.title == p.name }) else { check(false, p.name); continue }
      hub.agents.record(s, AgentDetails(project: "storefront", model: p.provider == "Claude" ? "Opus 5.6" : nil, action: p.runs.map { "Run " + $0 } ?? "Edit SettingsPage.swift", input: 610_000, output: 63_400,
        cache: 12_700_000, context: 1_000_000, contextUsed: 290_000, rate: 64, turnStarted: Int(now.timeIntervalSince1970 - p.ago)), at: Date())
      if let runs = p.runs {
        _ = hub.agents.record(s.id, [AgentCommand(id: "1", text: "git status --short", started: now.addingTimeInterval(-50), ended: now.addingTimeInterval(-49)),
          AgentCommand(id: "2", text: "ls -la", started: now.addingTimeInterval(-40), ended: now.addingTimeInterval(-40)), AgentCommand(id: "3", text: runs, started: now.addingTimeInterval(-14))])
      }
    }
    return hub
  }

  static func save(_ view: NSView, _ name: String) throws {
    let folder = FileManager.default.currentDirectoryPath + "/pictures", size = view.bounds.size, scale: CGFloat = 2.592
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.black.setFill()
    NSRect(origin: .zero, size: size).fill()
    NSGraphicsContext.restoreGraphicsState()
    view.cacheDisplay(in: view.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder + "/\(name).png"))
  }

  static func page() throws {
    let hub = world(panes), full = AgentDashboard(hub: hub)
    full.frame = NSRect(x: 0, y: 0, width: 760, height: full.height(for: 760))
    func row(_ name: String) -> AgentProviderRow? { hub.data.sessions.first { AgentWords($0.id, hub: hub)?.title == name }.flatMap { full.sessions.rows[$0.id] } }
    func again() { full.refresh(); full.layoutSubtreeIfNeeded() }
    hub.agentEffect = .moon
    again()
    for p in panes {
      check(row(p.name)?.name == p.provider, "\(p.name) shows \(p.provider)")
      check(row(p.name)?.program == p.runs.flatMap(AgentProgram.init), "\(p.name): the program it runs", row(p.name)?.program as Any)
    }
    try save(full, "sessions-asks")
    for (name, effect) in [("Rewrite checkout page", AgentEffect.moon), ("Add a limit to the queue", .ripple), ("Search index", .drape), ("Settings page", .halftone), ("Nightly build", .orbits), ("User guide", .moon)] {
      hub.agentEffect = effect
      row(name)?.pick?()
      again()
      check(full.sessions.square.isHidden == (name == "User guide"), "\(name): the loading square shows while it works", full.sessions.square.frame)
      try save(full, "sessions-" + name.lowercased().replacingOccurrences(of: " ", with: "-"))
    }
    // The square has the colours of the Panel Background, at once and for every one of them.
    row("Rewrite checkout page")?.pick?()
    var seen = Set<[NSColor]>()
    for style in PanelBackgroundStyle.allCases.map(\.rawValue) + StudyBackground.allCases.map(\.rawValue) {
      hub.defaults?.set(style, forKey: PanelBackgroundStyle.defaultsKey)
      again()
      let inks = full.sessions.square.inks
      seen.insert(inks)
      check(inks == AgentSquareInk.colours(style) && inks.allSatisfy { contrast($0, AgentHeat.ground) >= 4.5 }, "\(style): its own colours, clear on the card")
      if style != "slate" { continue }
      try save(full, "sessions-notch-black")
    }
    check(seen.count == 9 && AgentSquareInk.colours(nil) == AgentSquareInk.colours("Classic Dusk") && AgentSquareInk.colours("gone") == AgentSquareInk.colours("slate"), "nine backgrounds, nine looks", seen.count)
    // Waiting is a ring, and brighter: it doesn't take colour to tell it from Working. VoiceOver says which it is.
    check(contrast(AgentSessionLook.ink(.working), AgentSessionLook.ink(.waiting)) > 1.9, "Waiting is clearly brighter than Working")
    func corner(_ group: AgentSessionGroup) -> (middle: NSColor, edge: NSColor, side: NSColor)? {
      let scale = 4, rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200 * scale, pixelsHigh: 32 * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
      rep.size = NSSize(width: 200, height: 32)
      let context = NSGraphicsContext(bitmapImageRep: rep)!
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
      context.cgContext.translateBy(x: 0, y: 32)
      context.cgContext.scaleBy(x: 1, y: -1)
      AgentSessionLook.draw(.init(agent: "Claude", title: "", line: "", time: "", group: group, program: nil, chosen: false), in: NSRect(x: 0, y: 0, width: 200, height: 32), hot: true)
      NSGraphicsContext.restoreGraphicsState()
      // The dot is 7 wide at (22, 4).
      guard let middle = rep.colorAt(x: Int(25.5 * 4), y: Int(7.5 * 4)), let edge = rep.colorAt(x: Int(23 * 4), y: Int(7.5 * 4)), let side = rep.colorAt(x: 117, y: Int(7.5 * 4)) else { return nil }
      return (middle, edge, side) // the last one is just beside a dot, and in the tip of a diamond
    }
    if let dot = corner(.working), let ring = corner(.waiting), let diamond = corner(.yourTurn) {
      check(contrast(dot.middle, dot.side) > 4 && contrast(diamond.middle, diamond.edge) < 1.1 && contrast(diamond.middle, diamond.side) < 1.1, "Your turn is a diamond", (contrast(dot.middle, dot.side), contrast(diamond.middle, diamond.edge), contrast(diamond.middle, diamond.side)))
      check(contrast(dot.middle, dot.edge) < 1.1 && contrast(ring.middle, ring.edge) > 4, "Working is a dot and Waiting is a ring", (contrast(dot.middle, dot.edge), contrast(ring.middle, ring.edge)))
    } else { check(false, "the dots are drawn") }
    let waits = hub.data.sessions.filter { AgentSessionGroup(AgentWords($0.id, hub: hub), asks: false) == .waiting }, works = hub.data.sessions.filter { AgentSessionGroup(AgentWords($0.id, hub: hub), asks: false) == .working }
    check(!waits.isEmpty && waits.allSatisfy { full.sessions.rows[$0.id]?.summary.contains("Waiting for jobs") == true }, "VoiceOver says that it waits for jobs", waits.count)
    check(!works.isEmpty && works.allSatisfy { full.sessions.rows[$0.id]?.summary.contains("Waiting") == false }, "and not of one that works", works.count)
    let turns = hub.data.sessions.filter { AgentSessionGroup(AgentWords($0.id, hub: hub), asks: false) == .yourTurn }
    check(!turns.isEmpty && turns.allSatisfy { full.sessions.rows[$0.id]?.summary.lowercased().contains("your turn") == true }, "VoiceOver says when it is your turn", turns.count)
    // Overview counts the same groups as the piles. It is only there with a live source, and the hub holds that weakly.
    let live = Live(), without = hub.live
    hub.live = live
    full.refresh()
    full.tabs.picked?(0)
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    func tile(_ name: String) -> String? { all(full.pages).first { $0 is AgentUsageCanvas && $0.accessibilityLabel() == name }?.accessibilityValue() as? String }
    let grouped = Dictionary(grouping: hub.data.sessions.map(hub.group)) { $0 }.mapValues(\.count)
    check(waits.count == grouped[.waiting] && tile("Working") == "\((grouped[.working] ?? 0) + (grouped[.running] ?? 0)), and \(waits.count) waiting for jobs", "Overview counts who works and who waits", (tile("Working") as Any, grouped))
    check(tile("Waiting for you") == "\(grouped[.needsYou] ?? 0)" && grouped[.needsYou] == 1, "and who needs an answer", tile("Waiting for you") as Any)
    try withExtendedLifetime(live) { try save(full, "overview-groups") }
    full.tabs.picked?(1)
    hub.live = without
    again()
    // Increase Contrast, switched while the page is open.
    let window = NSWindow(contentRect: full.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = full
    full.layoutSubtreeIfNeeded()
    for strong in [true, false] {
      func draw(_ layer: CALayer) { layer.displayIfNeeded(); layer.sublayers?.forEach(draw) }
      let rows = full.sessions.rows.filter { !$0.value.isHidden }
      full.layer.map(draw)
      var drawn = Set<UUID>()
      for (id, row) in rows { let paint = row.paint; row.paint = { drawn.insert(id); paint?($0, $1) } }
      full.layer.map(draw)
      check(drawn.isEmpty, "the rows stand drawn", drawn.count)
      AgentHeat.strong = { strong }
      NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared)
      full.layer.map(draw)
      check(rows.count > 5 && drawn.count == rows.count, "Increase Contrast \(strong ? "on" : "off"): every row is drawn again", (drawn.count, rows.count))
      if strong { try save(full, "sessions-contrast") }
    }
    window.contentView = nil
    hub.agentPrivacy = true
    again()
    check(full.sessions.rows.values.allSatisfy { $0.program == nil && $0.command == nil }, "Privacy mode shows no program")
    hub.agentPrivacy = false
    hub.stopDiscovery()
    let few = world([panes[1], panes[2]]), small = AgentDashboard(hub: few)
    small.frame = full.frame
    small.refresh()
    small.layoutSubtreeIfNeeded()
    try save(small, "sessions-two")
    few.stopDiscovery()
    let many = world((0..<40).map { i in
      let p = panes[i % 10]
      return (p.provider, "\(p.name) \(i)", p.state, p.ago + Double(i), p.ask, p.jobs, p.runs)
    }), long = AgentDashboard(hub: many)
    long.frame = full.frame
    long.refresh()
    long.layoutSubtreeIfNeeded()
    try save(long, "sessions-forty")
    many.stopDiscovery()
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
    AgentMotionView.isSeen = { _ in false }
    AgentConnectSheet.home = .init()
    commands()
    try logos()
    signs()
    try page()
    print("RESULT passed \(passed), missed \(missed)")
    if missed > 0 { print("FAIL"); exit(1) }
    print("PASS")
  }
}
