import AppKit
import UniformTypeIdentifiers

extension WatchSession {
  /// What the Library calls a state. An unreadable status file is said plainly.
  @MainActor var shown: String {
    if let word = OrbitWorkspace.shared.word(self) { return word }
    if signalUnavailable == true, state == .running { return "Unavailable" }
    if agent != nil && state == .ended { return "Ended" }
    if agent != nil && state == .running && !usesStatusFile { return "Running" }
    return switch state {
    case .running: "Monitoring"
    case .paused: "Paused"
    case .attention: "Needs review"
    case .stopped: "Stopped"
    case .ended: "App closed"
    case .success: "Completed"
    case .failure: "Failed"
    }
  }
  func tint(light: Bool) -> NSColor {
    if signalUnavailable == true, state == .running { return .study(light ? 0x665690 : 0xB5AFC4) }
    return switch state {
    case .running: .study(light ? 0x05815E : 0x6CE2BC)
    case .paused, .attention: .study(light ? 0xAA5A05 : 0xFFD17B)
    case .success: .study(light ? 0x1960C1 : 0x82BFFF)
    case .failure: .study(light ? 0xC93735 : 0xFF887F)
    case .stopped, .ended: .study(light ? 0x5F6576 : 0xBBBCD2)
    }
  }
  var glyph: StudyIcon {
    let id = bundle.lowercased()
    if ["xcode", "vscode", "cursor", "zed", "jetbrains", "nova"].contains(where: id.contains) { return .code }
    if ["terminal", "iterm", "ghostty", "warp", "kitty", "alacritty", "wezterm"].contains(where: id.contains) { return .agents }
    if id.contains("finder") { return .shelf }
    if ["safari", "chrome", "firefox", "arc", "browser", "edge"].contains(where: id.contains) { return .link }
    return .tiles
  }
  var usesStatusFile: Bool { lastSignal != nil || percent != nil || signalUnavailable == true }
  @MainActor var discovered: AgentSession? { OrbitWorkspace.shared.detected[id] }
  @MainActor var method: String {
    if let found = discovered { return found.reporter == .herdr ? "Reported by Herdr" : found.reporter == .t3code ? "Reported by T3 Code" : "Automatic" }
    return usesStatusFile ? "Status file" : "Timed session"
  }
  @MainActor func eventTitle(_ mark: Mark) -> String {
    guard discovered != nil else { return mark.title }
    return mark.state == .ended ? "Ended" : "Started"
  }
  /// Its history. A detected agent's starts with the session only if the agent said when that was.
  @MainActor var marks: [Mark] {
    let start = discovered.map(\.began) ?? started
    return (start.map { [Mark(state: nil, date: $0)] } ?? []) + (log ?? [])
  }
  /// The time of an entry in its history, with "~" when nobody saw the end.
  @MainActor func eventTime(_ mark: Mark) -> String {
    (mark.state == .ended ? OrbitWorkspace.shared.about(self) : "") + mark.date.formatted(date: .omitted, time: .shortened)
  }
  var paused: TimeInterval { max(0, (finished ?? Date()).timeIntervalSince(started) - elapsed(at: Date())) }
  static func clock(_ seconds: TimeInterval) -> String {
    let n = Int(max(0, seconds))
    return String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
  }
  /// Quieter than a state that runs or asks: the turn is over and the agent waits for the next one.
  @MainActor var isYourTurn: Bool { shown == "Your turn" }
  /// Trouble with the status file, said beside the last good state and never instead of a request.
  var trouble: String? { signalUnavailable == true && finished == nil ? "Status file can’t be read" : nil }
  /// The agent's own logo, if it has one here. A watched app without an agent keeps its symbol.
  var logo: CompanyLogo? { agent.flatMap(CompanyLogo.named) }
}

/// An agent's own logo. Without one, a drawn badge: warm rays, a blue prompt, a violet spark, or a neutral tile.
final class AgentMark: NSView {
  let name: String
  init(_ name: String) { self.name = name; super.init(frame: .zero); wantsLayer = true; setAccessibilityElement(false) }
  required init?(coder: NSCoder) { nil }
  override var isFlipped: Bool { true }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }
  override func draw(_ dirtyRect: NSRect) { Self.draw(name, in: bounds) }

  static func draw(_ name: String, in rect: NSRect, light: Bool = false) {
    if CompanyLogo.named(name)?.draw(in: rect, light: light) == true { return }
    let r = rect.width * 11 / 39, shape = NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r)
    let kind = name.lowercased()
    let (colors, stops, glyph, filled): ([NSColor], [CGFloat], StudyIcon, Bool) =
      kind.contains("claude") ? ([.study(0xFFAE7E), .study(0xC64D30)], [0, 1], .burst, false)
      : kind.contains("codex") ? ([.study(0x66CAFF), .study(0x2A5FE0)], [0, 1], .terminal, false)
      : kind.contains("gemini") ? ([.study(0x69BDFF), .study(0x6952E8), .study(0xD391FB)], [0, 0.6, 1], .sparkle, true)
      : ([.study(0x9AA3B5), .study(0x596275)], [0, 1], .agents, false)
    NSGradient(colors: colors, atLocations: stops, colorSpace: .sRGB)?.draw(in: shape, angle: 50)
    NSColor.white.withAlphaComponent(0.4).setFill()
    NSRect(x: rect.minX + r, y: rect.minY, width: rect.width - r * 2, height: 1).fill()
    let side = rect.width * 0.6
    glyph.draw(in: CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side), color: .white, filled: filled)
  }
}

/// Live Activity and Agents: compact rows on the left, the chosen session held on the right.
@MainActor
final class SessionsPage: NSView {
  var palette = StudyPalette.light { didSet { rebuild() } }
  var query = "" { didSet { if query != oldValue { rebuild() } } }
  var onActivity: (() -> Void)?
  var onFilter: (() -> Void)?
  private let hub = OrbitWorkspace.shared
  private(set) var agents = false
  private(set) var filter = 0
  private(set) var selected: UUID?
  private lazy var clock = PageClock { [weak self] in self?.tick() }
  /// What was built for Live Activity or for Agents. It stays while the Library is open, so a second
  /// visit only brings its times up to date.
  @MainActor private final class Built {
    let list = StudyBox(), detail = SessionDetail()
    var rows: [SessionRow] = [], backgroundRows: [SessionRow] = [], buttons: [StudyButton] = []
    /// The headings of the groups, each with the row it stands over.
    var heads: [(label: NSTextField, row: Int)] = []
    var shape: [String] = [], kinds: [String] = []
  }
  private let built = [false: Built(), true: Built()]
  private var side: Built { built[agents]! }
  private var list: StudyBox { side.list }
  private var detail: SessionDetail { side.detail }
  private var shape: [String] { get { side.shape } set { side.shape = newValue } }
  private var rows: [SessionRow] { get { side.rows } set { side.rows = newValue } }
  private var heads: [(label: NSTextField, row: Int)] { get { side.heads } set { side.heads = newValue } }
  private var backgroundRows: [SessionRow] { get { side.backgroundRows } set { side.backgroundRows = newValue } }
  private var paneButtons: [StudyButton] { get { side.buttons } set { side.buttons = newValue } }
  var showsApps: Bool { !agents && filter == 3 }

  private let heading = NSTextField(labelWithString: "")
  private let summary = NSTextField(labelWithString: "")
  private lazy var segments = StudySegments(["All", "Active", "History", "By app"], palette: palette, padding: 13)
  /// The same pages as in the notch. Sessions is the list and the pane of this page.
  private(set) lazy var tabs = StudySegments(["Overview", "Sessions", "Usage", "Limits"], palette: palette, padding: 13)
  private(set) lazy var board = AgentPages(hub: hub)
  /// Asking the board itself would build it.
  private(set) var hasBoard = false
  /// Black in every appearance, like the notch: the charts are made of light.
  private let stage = StudyBox()
  private var showsBoard: Bool { agents && hub.live != nil && tabs.selected != 1 }
  private let scroll = NSScrollView.study(nil)
  private let footer = StudyBox()
  private let footerLine = StudyGhostBox()
  private let footNote = NSTextField(labelWithString: "Monitoring time excludes pauses.")
  private lazy var liveButton = StudyButton("Live Activity", glyph: .pulse, palette: palette) { [weak self] in self?.onActivity?() }
  private lazy var clearButton = StudyButton("Clear ended", palette: palette) { [weak self] in self?.clearEnded() }
  private let pane = StudyBox()
  private let paneEdge = StudyGhostBox()
  private let paneScroll = NSScrollView.study(nil)
  private let paneLine = StudyGhostBox()
  private let paneNote = NSTextField(labelWithString: "")
  private var hosts = AgentDashboardHosts()
  private let empty = NSTextField(labelWithString: "")
  private let emptyHint = NSTextField(wrappingLabelWithString: "")

  override var isFlipped: Bool { true }
  override init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    configureIcons()
    scroll.documentView = list
    paneScroll.documentView = detail
    for v in [heading, summary, segments, scroll, empty, emptyHint, footer, pane, tabs, stage] as [NSView] { addSubview(v) }
    tabs.selected = 1
    tabs.setAccessibilityLabel("Agents pages")
    tabs.onPick = { [weak self] i in
      guard let self else { return }
      tabs.selected = i
      rebuild()
    }
    stage.fill = .black
    stage.radius = 14
    stage.clips = true
    stage.isHidden = true
    for v in [footerLine, footNote, liveButton, clearButton] as [NSView] { footer.addSubview(v) }
    for v in [paneEdge, paneScroll, paneLine, paneNote] as [NSView] { pane.addSubview(v) }
    liveButton.glyphSide = 16
    segments.setAccessibilityLabel("Filter sessions")
    segments.onPick = { [weak self] i in
      guard let self else { return }
      filter = i
      onFilter?()
      rebuild()
    }
    empty.alignment = .center
    emptyHint.alignment = .center
  }
  required init?(coder: NSCoder) { nil }

  private func configureIcons() {
    hosts.changed = { [weak self] in
      self?.built.values.forEach { ($0.rows + $0.backgroundRows).forEach { $0.needsDisplay = true } }
    }
  }

  /// Live Activity and Agents each keep their filter, the chosen session and the place of the list.
  private struct Place { let filter: Int, selected: UUID?, top: CGFloat }
  private var places: [Bool: Place] = [:]
  private func keepPlace() {
    guard !isHidden else { return }
    places[agents] = Place(filter: filter, selected: selected, top: scroll.contentView.bounds.minY)
  }

  func show(agents: Bool) {
    keepPlace()
    let place = places[agents]
    if agents != self.agents { query = "" }
    self.agents = agents
    if scroll.documentView !== list {
      scroll.documentView = list
      paneScroll.documentView = detail
    }
    filter = place?.filter ?? 0
    segments.selected = filter
    selected = place?.selected
    isHidden = false
    if !shape.isEmpty, shape == fingerprint(), side.kinds == kinds() {
      dress()
      self.place()
      tick()
      startClock()
    } else {
      rebuild()
    }
    let clip = scroll.contentView
    clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: place?.top ?? 0), size: clip.bounds.size)).origin)
    scroll.reflectScrolledClipView(clip)
  }
  func stop() {
    guard !isHidden else { return }
    keepPlace()
    clock.stop()
    isHidden = true
    // The lists stay for the next visit. The charts don't: hidden, they let their pictures go, which take megabytes.
    if hasBoard { board.isHidden = true }
  }
  /// The Library closes.
  func close() {
    stop()
    for side in built.values {
      side.rows = []
      side.heads = []
      side.backgroundRows = []
      side.list.subviews.forEach { $0.removeFromSuperview() }
      side.buttons.forEach { $0.removeFromSuperview() }
      side.buttons = []
      side.detail.clear()
      side.shape = []
    }
    hosts = AgentDashboardHosts()
    configureIcons()
  }

  private var sessions: [WatchSession] {
    let q = query.trimmingCharacters(in: .whitespaces)
    let all = hub.data.sessions.filter { session in
      (!agents || session.agent != nil) && (agents || filter == 0 || filter == 3 || (filter == 1) == (session.finished == nil))
        && (q.isEmpty || [session.app, session.agent ?? "", session.shown, session.method, session.folder ?? ""].contains { $0.localizedCaseInsensitiveContains(q) })
    }
    // Requests first, then what is running, then the newest.
    // Each group is worked out once: with many agents it isn't cheap, and this runs every second.
    return all.enumerated().map { i, s in (rank: agents ? hub.group(s).rawValue : s.state == .attention ? 0 : s.finished == nil ? 1 : 2, place: i, session: s) }
      .sorted { ($0.rank, $0.place) < ($1.rank, $1.place) }.map(\.session)
  }
  private var current: WatchSession? { chosen(in: sessions) }
  private func chosen(in list: [WatchSession]) -> WatchSession? { list.first { $0.id == selected } ?? list.first }

  /// Progress and clock changes update labels in place, so a press is never lost under the pointer.
  func refresh() {
    guard !isHidden else { return }
    let next = fingerprint()
    guard next == shape else { rebuild(); return }
    tick()
  }
  private func fingerprint() -> [String] {
    if showsApps { return apps.map { "\($0.name)/\($0.sessions.count)/\($0.running)" } }
    var result = sessions.map { s in
      // A full log keeps its length when an event comes, so its last event counts too.
      "\(s.id)/\(s.shown)/\(s.percent == nil)/\(s.log?.count ?? 0)/\(s.log?.last?.date.timeIntervalSinceReferenceDate ?? 0)/\(s.app)/\(s.bundle)/\(s.folder ?? "")/\(s.method)/\(hub.openTitle(s.id) ?? "")/\(hub.sourceTrouble(s.id) ?? "")"
    }
    result.append(current?.id.uuidString ?? "")
    if agents {
      result.append("\(hub.showsRunningAgents)/\(showsBoard)")
      result += hub.agentPresence.map { "\(String(describing: $0.host?.id))/\($0.label)" }
    }
    return result
  }

  /// The heading each row stands under and the logo it has: the same again on a second visit, or the list is
  /// built anew. Its words don't count, every tick brings them up to date in the row that is there.
  private func kinds() -> [String] { sessions.map { "\(agents ? hub.group($0).rawValue : 0)/\($0.agent ?? "")" } }

  private struct AppTotal { let name: String; let sessions: [WatchSession]; var running: Int { sessions.filter { $0.resumed != nil }.count } }
  private var apps: [AppTotal] {
    var order: [String] = [], groups: [String: [WatchSession]] = [:]
    for s in sessions {
      if groups[s.bundle] == nil { order.append(s.bundle) }
      groups[s.bundle, default: []].append(s)
    }
    return order.compactMap { groups[$0].map { AppTotal(name: $0[0].app, sessions: $0) } }
  }

  private func tick() {
    if showsBoard { board.show(tabs.selected); return }
    let now = Date()
    if showsApps {
      for (row, app) in zip(rows, apps) { row.setTime(WatchSession.clock(app.sessions.reduce(0) { $0 + $1.elapsed(at: now) })) }
      return
    }
    let all = sessions
    for (row, session) in zip(rows, all) {
      row.setTime(hub.time(session, at: now))
      row.setWords(says(session))
    }
    if let current = chosen(in: all) {
      detail.update(current)
      Study.set(paneNote, current.trouble ?? hub.sourceTrouble(current.id) ?? current.method, 12, 400, palette.muted)
    }
  }

  /// The words of a row. They change with what the agent does and with Privacy mode, so each tick brings them up to
  /// date in the row that is there: a list built again would lose a press.
  private func says(_ session: WatchSession) -> (title: String, note: String) {
    let words = session.discovered == nil ? nil : AgentWords(session.id, hub: hub)
    let project = words.map { $0.title == session.agent ? nil : $0.title } ?? session.folder
    let provider = session.agent ?? "Agent"
    return agents
      ? (project ?? provider, words?.news ?? (project == nil ? session.app : provider + " · " + session.app))
      : (session.app, words?.news ?? project ?? session.agent ?? session.method)
  }

  private func rebuild() {
    guard !isHidden, bounds.width > 0 else { return }
    shape = fingerprint()
    side.kinds = kinds()
    rows.forEach { $0.removeFromSuperview() }
    rows = []
    heads = []
    backgroundRows = []
    list.subviews.forEach { $0.removeFromSuperview() }
    let all = sessions
    if showsApps {
      for app in apps {
        let row = SessionRow(glyph: app.sessions[0].glyph, tint: palette.accent, title: app.name,
          note: "\(app.sessions.count) \(app.sessions.count == 1 ? "session" : "sessions") · Last started " + (app.sessions.map(\.started).max() ?? Date()).formatted(date: .abbreviated, time: .standard),
          status: app.running > 0 ? "\(app.running) running" : "Not running now", palette: palette, style: .app)
        row.run = { [weak self] in
          guard let self else { return }
          filter = 0
          segments.selected = 0
          selected = app.sessions.first?.id
          onFilter?()
          query = app.name
          onSearch?(app.name)
        }
        list.addSubview(row)
        rows.append(row)
      }
    } else if !showsBoard { // under the charts no list stands, so none can keep words that are hidden or gone by now
      let id = current?.id, groups = agents ? all.map(hub.group) : []
      for (i, session) in all.enumerated() {
        if agents, i == 0 || groups[i] != groups[i - 1] {
          let label = Study.label(groups[i].name + "  \(groups.count { $0 == groups[i] })", 12, 600, groups[i] == .needsYou ? session.tint(light: palette.isLight) : palette.muted)
          list.addSubview(label)
          heads.append((label, i))
        }
        let words = says(session)
        let row = agents
          ? SessionRow(agent: session.agent ?? "Agent", tint: session.isYourTurn ? palette.dim : session.state == .running ? palette.accent : session.state == .success ? palette.green : session.tint(light: palette.isLight),
                       title: words.title, note: words.note, status: session.shown, palette: palette)
          : SessionRow(glyph: session.glyph, logo: session.logo, tint: session.tint(light: palette.isLight), title: words.title,
                       note: words.note, status: session.shown, palette: palette, style: .session)
        if agents, let app = session.discovered?.app { row.showApp(app.bundle, icons: hosts) }
        row.isChosen = session.id == id
        row.run = { [weak self, id = session.id] in self?.selected = id; self?.rebuild() }
        list.addSubview(row)
        rows.append(row)
      }
      if agents {
        for presence in hub.agentPresence {
          let row = SessionRow(agent: presence.agent, tint: palette.accent, title: presence.label,
                               note: presence.host == nil ? "" : "Open app", status: "", palette: palette, style: .presence)
          if let host = presence.host {
            row.showApp(host.bundle, icons: hosts)
            row.run = { [weak self] in self?.hub.openHost(host) }
          } else {
            row.isEnabled = false
            row.setAccessibilityRole(.staticText)
          }
          list.addSubview(row)
          backgroundRows.append(row)
        }
        addRecent(all)
      }
    }
    buildPane()
    dress()
    place()
    tick()
    startClock()
  }

  /// The parts that Live Activity and Agents share.
  private func dress() {
    let n = sessions.count, chosen = current != nil
    segments.palette = palette
    segments.isHidden = agents
    tabs.palette = palette
    tabs.isHidden = !agents || hub.live == nil
    stage.isHidden = !showsBoard
    if showsBoard, !hasBoard {
      stage.addSubview(board)
      hasBoard = true
    }
    if hasBoard { board.isHidden = !showsBoard }
    scroll.isHidden = showsBoard
    footer.isHidden = showsApps || showsBoard
    pane.isHidden = showsApps || showsBoard
    LibraryFrame.heading(heading, agents ? "Agents" : "Live Activity", palette.ink)
    Study.set(summary, showsApps ? "Active watch time by application. Simultaneous watches count separately. Choose an app to inspect its sessions."
      : "\(n) \(n == 1 ? "session" : "sessions")", 12, 400, palette.muted)
    Study.set(empty, !query.isEmpty ? "No matching activity" : agents ? AgentEmptyText(hub).title : filter == 1 ? "Nothing is running" : "No sessions yet", 14, 600, palette.dim)
    let hint = agents
      ? AgentEmptyText(hub).hint
      : "Choose Start a timer to time an app or follow a build’s status file."
    Study.set(emptyHint, query.isEmpty && filter == 0 ? hint : "", 12, 400, palette.muted)
    emptyHint.alignment = .center
    empty.isHidden = n > 0 || !backgroundRows.isEmpty || showsBoard
    emptyHint.isHidden = empty.isHidden
    footerLine.fill = palette.sep
    liveButton.palette = palette
    clearButton.palette = palette
    liveButton.isHidden = !agents
    footNote.isHidden = agents
    Study.set(footNote, "Monitoring time excludes pauses.", 12, 400, palette.muted)
    clearButton.isHidden = !hub.data.sessions.contains { $0.finished != nil && (!agents || $0.agent != nil) }
    pane.fill = palette.panel
    paneEdge.fill = palette.sep
    paneLine.fill = palette.sep
    paneLine.isHidden = !agents || !chosen
    paneNote.isHidden = !agents || !chosen
    // Agents' buttons stand in the pane itself, Live Activity's in its details.
    built[true]!.buttons.forEach { $0.isHidden = !agents }
  }
  private func startClock() {
    // The limits on the board run out by themselves, also with no agent left.
    if !isHidden, showsBoard || sessions.contains(where: { $0.resumed != nil }) { clock.start(in: window) } else { clock.stop() }
  }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); startClock() }
  var onSearch: ((String) -> Void)?

  /// Real state changes of the listed sessions, newest first.
  private func addRecent(_ all: [WatchSession]) {
    let events = all.flatMap { s in s.marks.map { (s, $0) } }
      .sorted { $0.1.date > $1.1.date }.prefix(6)
    guard !events.isEmpty else { return }
    let rule = StudyGhostBox(fill: palette.sep)
    rule.identifier = .init("rule")
    list.addSubview(rule)
    let title = Study.label("Recent activity", 13, 600, palette.dim)
    title.identifier = .init("title")
    list.addSubview(title)
    for (session, mark) in events {
      let line = RecentLine(agent: session.agent ?? "Agent", text: session.eventTitle(mark), time: session.eventTime(mark), palette: palette)
      line.run = { [weak self] in self?.selected = session.id; self?.rebuild() }
      list.addSubview(line)
    }
  }

  private func buildPane() {
    paneButtons.forEach { $0.removeFromSuperview() }
    paneButtons = []
    guard !showsBoard, let session = current else { detail.clear(); return }
    detail.show(session, agent: agents, palette: palette)
    let id = session.id, hub = self.hub
    func add(_ title: String, _ look: StudyButton.Look = .pill, _ run: @escaping () -> Void) {
      let b = StudyButton(title, look: look, palette: palette, run: run)
      paneButtons.append(b)
      (agents ? pane : detail).addSubview(b)
    }
    if session.discovered != nil, session.finished == nil {
      if let title = hub.openTitle(id) { add(title, .primary) { hub.returnToSource(id) } }
    } else if session.finished == nil {
      if !agents || session.state != .attention {
        add(session.state == .paused ? "Resume" : "Pause") { hub.change(id, to: session.state == .paused ? .running : .paused) }
        add(agents ? "Stop" : "Stop watch") { hub.change(id, to: .stopped) }
      }
      // Orbit reads a status. The decision belongs to the app that asked.
      if session.state == .attention { add("Review in \(session.app)", .primary) { hub.returnToSource(id) } }
      else { add(hub.openTitle(id) ?? "Open \(session.app)", agents ? .primary : .pill) { hub.returnToSource(id) } }
      paneButtons.last?.block(hub.sourceTrouble(id))
    } else {
      add("Remove entry") { hub.update(activity: true) { $0.sessions.removeAll { $0.id == id } } }
    }
  }

  private func clearEnded() {
    let agents = self.agents
    hub.update(activity: true) { $0.sessions.removeAll { $0.finished != nil && (!agents || $0.agent != nil) } }
  }

  override func layout() {
    super.layout()
    if rows.isEmpty, shape.isEmpty { rebuild() } else { place() }
  }

  private func place() {
    let w = bounds.width, h = bounds.height, wide = w > 780
    guard w > 0 else { return }
    let footH = LibraryFrame.footer(in: h), left = LibraryFrame.columnX(in: w), side = w - left, headW = (showsApps || showsBoard ? w : left) - 38
    Study.place(heading, x: LibraryFrame.headingX, midY: LibraryFrame.headingY, width: headW)
    Study.place(summary, x: LibraryFrame.headingX, midY: LibraryFrame.noteY, width: headW)
    segments.place(at: NSPoint(x: w <= 870 ? 11 : 19, y: LibraryFrame.filterY), padding: wide ? 13 : 8)
    tabs.place(at: NSPoint(x: w <= 870 ? 11 : 19, y: LibraryFrame.filterY), padding: wide ? 13 : 8)
    if showsBoard {
      stage.frame = NSRect(x: LibraryFrame.margin, y: LibraryFrame.listTop, width: w - LibraryFrame.margin * 2,
                           height: max(0, h - LibraryFrame.listTop - LibraryFrame.margin))
      // As high as the charts look best; the silk has the rest.
      let edge: CGFloat = wide ? 26 : 14, tall = min(max(0, stage.frame.height - edge * 2), 460)
      let top = max(edge, ((stage.frame.height - tall) * 0.42).rounded())
      board.frame = NSRect(x: edge, y: top, width: max(0, stage.frame.width - edge * 2), height: tall)
      board.bleed = NSEdgeInsets(top: top, left: edge, bottom: stage.frame.height - top - tall, right: edge)
      board.show(tabs.selected)
      return
    }
    if showsApps {
      let pad = LibraryFrame.margin, top = LibraryFrame.listTop
      scroll.frame = NSRect(x: pad, y: top, width: w - pad * 2, height: max(0, h - top))
      for (i, row) in rows.enumerated() { row.frame = NSRect(x: 0, y: CGFloat(i) * 64, width: w - pad * 2, height: 64) }
      list.frame = NSRect(x: 0, y: 0, width: w - pad * 2, height: max(scroll.frame.height, CGFloat(rows.count) * 64 + 20))
      Study.place(empty, x: pad, midY: 220, width: w - pad * 2)
      return
    }
    let top = agents && hub.live == nil ? LibraryFrame.filterY : LibraryFrame.listTop, pad: CGFloat = wide ? 14 : 8
    scroll.frame = NSRect(x: 0, y: top, width: left, height: max(0, h - footH - top))
    var y: CGFloat = 3
    for (i, row) in (rows + backgroundRows).enumerated() {
      if let head = heads.first(where: { $0.row == i }) {
        if i > 0 { y += 10 }
        Study.place(head.label, x: pad + 9, midY: y + 12, width: left - pad * 2 - 18)
        y += 28
      } else if i == rows.count, i > 0, agents { y += 10 }
      let rowH: CGFloat = agents ? 56 : 64
      row.frame = NSRect(x: pad, y: y, width: left - pad * 2, height: rowH)
      y += rowH + (agents ? 2 : 0)
    }
    if let rule = list.subviews.first(where: { $0.identifier?.rawValue == "rule" }) {
      y += 19
      rule.frame = NSRect(x: pad + 11, y: y, width: left - pad * 2 - 22, height: 1)
      if let title = list.subviews.first(where: { $0.identifier?.rawValue == "title" }) as? NSTextField {
        Study.place(title, x: pad + 9, midY: y + 27, width: 200)
      }
      y += 43
      for case let line as RecentLine in list.subviews {
        line.frame = NSRect(x: pad + 11, y: y, width: left - pad * 2 - 22, height: 37)
        y += 39
      }
    }
    list.frame = NSRect(x: 0, y: 0, width: left, height: max(scroll.frame.height, y + 14))
    Study.place(empty, x: 12, midY: h / 2 - 12, width: left - 24)
    emptyHint.frame = NSRect(x: 30, y: h / 2 + 4, width: left - 60, height: 64)
    footer.frame = NSRect(x: 0, y: h - footH, width: left, height: footH)
    footerLine.frame = NSRect(x: 0, y: 0, width: left, height: 1)
    let foot: CGFloat = wide ? 19 : 13
    Study.place(footNote, x: foot, midY: footH / 2, width: left - 130)
    liveButton.frame = NSRect(x: foot, y: ((footH - 28) / 2).rounded(), width: liveButton.naturalWidth, height: 28)
    clearButton.frame = NSRect(x: left - foot - clearButton.naturalWidth, y: ((footH - 28) / 2).rounded(), width: clearButton.naturalWidth, height: 28)

    pane.frame = NSRect(x: left, y: 0, width: side, height: h)
    paneEdge.frame = NSRect(x: 0, y: 0, width: 1, height: h)
    paneScroll.frame = NSRect(x: 0, y: 0, width: side, height: agents ? h - footH : h)
    detail.width = side
    let bottom = detail.place(pad: wide ? 21 : 14)
    var x: CGFloat = wide ? 21 : 14
    if agents {
      paneLine.frame = NSRect(x: 0, y: h - footH, width: side, height: 1)
      var right = side - 20
      for b in paneButtons.reversed() {
        b.frame = NSRect(x: right - b.naturalWidth, y: h - footH + ((footH - 28) / 2).rounded(), width: b.naturalWidth, height: 28)
        right = b.frame.minX - 8
      }
      // The note goes when the buttons leave no room for all of it.
      let room = right - 24
      Study.place(paneNote, x: 19, midY: h - footH / 2, width: ceil(paneNote.attributedStringValue.size().width) + 4 <= room ? room : 0)
    } else {
      for b in paneButtons {
        b.frame = NSRect(x: x, y: bottom + 14, width: b.naturalWidth, height: 28)
        x += b.naturalWidth + 7
      }
    }
    detail.frame = NSRect(x: 0, y: 0, width: side, height: max(paneScroll.frame.height, bottom + (agents ? 16 : 60)))
  }

  // MARK: Starting a watch

  /// Apps that can be timed or followed. Nothing is read from them.
  func startMenu() -> NSMenu {
    let menu = NSMenu(), agentNames = agents ? ["Claude", "Codex", "Gemini", "Antigravity", "Copilot", "Cursor", "Other"] : [""]
    let running = LibraryWindow.benchOffscreen ? [] : NSWorkspace.shared.runningApplications.filter {
      $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0 != .current
    }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    func hosts(_ agent: String?) -> NSMenu {
      let menu = NSMenu()
      menu.addItem(.sectionHeader(title: agent == nil ? "Watch an app" : "Running in"))
      for app in running {
        let item = NSMenuItem(title: app.localizedName ?? "App", action: nil, keyEquivalent: ""), sub = NSMenu()
        if let icon = app.icon?.copy() as? NSImage { icon.size = NSSize(width: 16, height: 16); item.image = icon }
        sub.addItem(BlockItem("Start Timer") { OrbitWorkspace.shared.start(app, agent: agent) })
        sub.addItem(BlockItem("Watch Status File…") {
          let panel = NSOpenPanel()
          panel.allowedContentTypes = [.json]
          panel.message = #"Select a status file, e.g. {"state":"Watching","progress":30}"#
          guard panel.runModal() == .OK, let url = panel.url else { return }
          OrbitWorkspace.shared.start(app, agent: agent, status: url)
        })
        item.submenu = sub
        menu.addItem(item)
      }
      if running.isEmpty { menu.addItem(NSMenuItem(title: "No open apps", action: nil, keyEquivalent: "")) }
      return menu
    }
    guard agents else { return hosts(nil) }
    for name in agentNames {
      let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
      item.submenu = hosts(name)
      menu.addItem(item)
    }
    return menu
  }
}

/// A menu item that keeps and runs its own closure.
final class BlockItem: NSMenuItem {
  private let block: () -> Void
  init(_ title: String, _ block: @escaping () -> Void) {
    self.block = block
    super.init(title: title, action: #selector(run), keyEquivalent: "")
    target = self
  }
  required init(coder: NSCoder) { fatalError("Built in code only") }
  @objc private func run() { block() }
}

final class SessionRow: NSButton {
  enum Style { case session, app, agent, presence }
  private var hostIcons: AgentDashboardHosts?
  private var bundle = ""

  func showApp(_ bundle: String, icons: AgentDashboardHosts) {
    self.bundle = bundle
    hostIcons = icons
    if !LibraryWindow.benchOffscreen { icons.request(bundle) }
  }

  var run: (() -> Void)?
  var isChosen = false { didSet { needsDisplay = true } }
  private let palette: StudyPalette, style: Style, glyph: StudyIcon?, logo: CompanyLogo?, agent: String?, tint: NSColor, status: String
  private var name: String, note: String, time = ""
  private var hovering = false

  init(glyph: StudyIcon? = nil, logo: CompanyLogo? = nil, agent: String? = nil, tint: NSColor, title: String, note: String, status: String, palette: StudyPalette, style: Style = .agent) {
    self.logo = logo
    (self.glyph, self.agent, self.tint, name, self.note, self.status, self.palette, self.style) = (glyph, agent, tint, title, note, status, palette, style)
    super.init(frame: .zero)
    self.title = title
    isBordered = false
    setButtonType(.momentaryChange)
    target = self
    action = #selector(press)
    wantsLayer = true
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil))
  }
  required init?(coder: NSCoder) { nil }
  @objc private func press() { run?() }
  override var isFlipped: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
  override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
  // The page goes while the pointer rests here: no exit comes.
  override func viewDidHide() { super.viewDidHide(); hovering = false; needsDisplay = true }
  override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); hovering = false }
  override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill() }
  override var focusRingMaskBounds: NSRect { bounds }
  override func isAccessibilitySelected() -> Bool { isChosen }
  override func accessibilityLabel() -> String? { [name, note, status, time.spokenTime].filter { !$0.isEmpty }.joined(separator: ", ") }

  func setTime(_ value: String) { if value != time { time = value; needsDisplay = true } }
  func setWords(_ words: (title: String, note: String)) {
    guard words != (name, note) else { return }
    (name, note, title) = (words.title, words.note, words.title)
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    if isChosen || (isEnabled && hovering) {
      (isChosen ? palette.selected : palette.hover).setFill()
      let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
      shape.fill()
      if isChosen { palette.accent.withAlphaComponent(0.09).setStroke(); shape.stroke() }
    }
    let mid = bounds.midY, w = bounds.width
    func text(_ value: String, _ size: CGFloat, _ weight: CGFloat, _ color: NSColor, x: CGFloat, mid: CGFloat, width: CGFloat, right: Bool = false, mono: Bool = false) -> CGFloat {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      style.alignment = right ? .right : .natural
      let string = NSAttributedString(string: value, attributes: [.font: NSFont.study(size, weight, tabular: mono), .foregroundColor: color, .kern: -0.16, .paragraphStyle: style])
      let s = string.size()
      string.draw(in: NSRect(x: x, y: (mid - s.height / 2).rounded(), width: max(0, width), height: ceil(s.height)))
      return ceil(s.width)
    }
    var x: CGFloat = 12
    if let agent { AgentMark.draw(agent, in: NSRect(x: 11, y: mid - 15, width: 30, height: 30), light: palette.isLight); x = 53 }
    else if logo?.draw(in: NSRect(x: 13.5, y: mid - 19.5, width: 39, height: 39), light: palette.isLight) == true { x = 64 }
    else if let glyph {
      tint.withAlphaComponent(0.11).setFill()
      NSBezierPath(roundedRect: NSRect(x: 13, y: mid - 19, width: 40, height: 38), xRadius: 11, yRadius: 11).fill()
      glyph.draw(in: CGRect(x: 22.5, y: mid - 10.5, width: 21, height: 21), color: tint)
      x = 64
    }
    let rightW: CGFloat = style == .app ? 150 : style == .presence ? 0 : hostIcons == nil ? 110 : 86
    let textW = w - x - rightW - 14, title = isChosen ? palette.accent : palette.ink
    _ = text(name, 14, 560, title, x: x, mid: note.isEmpty ? mid : mid - 9.5, width: textW)
    let inset: CGFloat = hostIcons == nil ? 0 : 18
    hostIcons?.draw(bundle, light: palette.isLight, fallback: .tiles, in: NSRect(x: x, y: mid + 3, width: 14, height: 14))
    _ = text(note, 12, 400, style == .presence ? palette.accent : palette.muted,
             x: x + inset, mid: mid + 10, width: textW - inset)
    func status(at y: CGFloat) {
      let used = text(self.status, 12, 540, tint, x: w - 13 - rightW, mid: y, width: rightW, right: true)
      tint.setFill()
      NSBezierPath(ovalIn: NSRect(x: w - 13 - used - 11.5, y: y - 3, width: 6, height: 6)).fill()
    }
    switch style {
    case .presence: break
    case .agent, .session:
      status(at: mid - 10)
      _ = text(time, 12, 400, palette.muted, x: w - 13 - rightW, mid: mid + 10, width: rightW, right: true, mono: true)
    case .app:
      _ = text(time, 14, 600, palette.ink, x: w - 38 - 121, mid: mid - 9.5, width: 121, mono: true)
      _ = text(self.status, 12, 400, palette.muted, x: w - 38 - 121, mid: mid + 10, width: 121)
      StudyIcon.right.draw(in: CGRect(x: w - 27, y: mid - 7, width: 14, height: 14), color: palette.ink)
    }
  }
}

private final class RecentLine: NSButton {
  var run: (() -> Void)?
  private let agent: String, text: String, time: String, palette: StudyPalette
  init(agent: String, text: String, time: String, palette: StudyPalette) {
    (self.agent, self.text, self.time, self.palette) = (agent, text, time, palette)
    super.init(frame: .zero)
    title = ""
    isBordered = false
    setButtonType(.momentaryChange)
    target = self
    action = #selector(press)
    setAccessibilityLabel("\(agent), \(text), \(time.spokenTime)")
  }
  required init?(coder: NSCoder) { nil }
  @objc private func press() { run?() }
  override var isFlipped: Bool { true }
  override func draw(_ dirtyRect: NSRect) {
    let mid = bounds.midY
    AgentMark.draw(agent, in: NSRect(x: 4, y: mid - 11.5, width: 23, height: 23), light: palette.isLight)
    let label = NSAttributedString(string: text, attributes: [.font: NSFont.study(13), .foregroundColor: palette.ink, .kern: -0.16])
    label.draw(at: NSPoint(x: 37, y: (mid - label.size().height / 2).rounded()))
    let when = NSAttributedString(string: time, attributes: [.font: NSFont.study(11, tabular: true), .foregroundColor: palette.muted])
    when.draw(at: NSPoint(x: bounds.width - 4 - when.size().width, y: (mid - when.size().height / 2).rounded()))
  }
}

/// The right pane's content: the elapsed banner and facts, or an agent's identity and history.
private final class SessionDetail: NSView {
  var width: CGFloat = 0
  private var session: WatchSession?
  private var agent = false
  private var palette = StudyPalette.light
  private var pad: CGFloat = 21
  override var isFlipped: Bool { true }
  override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; setAccessibilityElement(true); setAccessibilityRole(.group) }
  required init?(coder: NSCoder) { nil }

  func show(_ session: WatchSession, agent: Bool, palette: StudyPalette) {
    subviews.forEach { $0.removeFromSuperview() }
    (self.session, self.agent, self.palette) = (session, agent, palette)
    needsDisplay = true
  }
  func clear() { session = nil; setAccessibilityLabel(nil); subviews.forEach { $0.removeFromSuperview() }; needsDisplay = true }
  func update(_ session: WatchSession) { self.session = session; describe(); needsDisplay = true }
  private var words: AgentWords? { session.flatMap { $0.discovered == nil ? nil : AgentWords($0.id, hub: .shared) } }
  private func describe() {
    guard let session else { return }
    let words = self.words
    setAccessibilityLabel([session.agent ?? session.app, session.shown, words?.spokenTime(at: Date()) ?? (session.discovered == nil ? OrbitWorkspace.shared.clock(session).spokenTime : ""), session.percent.map { "\($0) percent" } ?? "", session.trouble ?? ""]
      .filter { !$0.isEmpty }.joined(separator: ", "))
  }

  private var evidence: String {
    guard let s = session else { return "" }
    if s.discovered != nil { return s.finished == nil ? "Running on this Mac." : "The agent process ended." }
    if s.signalUnavailable == true { return "The status file can’t be read right now." }
    if let signal = s.lastSignal { return "Last status update " + signal.formatted(date: .omitted, time: .standard) }
    return s.finished == nil ? "Counts until you stop it or \(s.app) quits." : "Ended " + (s.finished ?? Date()).formatted(date: .abbreviated, time: .shortened)
  }

  func place(pad: CGFloat) -> CGFloat {
    self.pad = pad
    guard let session else { return 0 }
    let meter: CGFloat = session.percent == nil ? 0 : 30
    if !agent { return 356 + meter + 34 }
    return (session.state == .attention ? 290 : 250) + meter + CGFloat(session.marks.count) * 39
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let s = session else { return }
    let words = self.words
    let w = width, light = palette.isLight, tint = s.isYourTurn ? palette.dim : agent && s.state == .running ? palette.accent : agent && s.state == .success ? palette.green : s.tint(light: light), right = w - pad
    @discardableResult
    func text(_ value: String, _ font: NSFont, _ color: NSColor, x: CGFloat, mid: CGFloat, width: CGFloat? = nil, right: Bool = false, kern: CGFloat = -0.16) -> CGFloat {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      let string = NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color, .kern: kern, .paragraphStyle: style])
      let size = string.size(), room = width ?? (w - pad - x)
      string.draw(in: NSRect(x: right ? x - min(size.width, room) : x, y: (mid - size.height / 2).rounded(), width: ceil(min(size.width + 1, room)), height: ceil(size.height)))
      return ceil(size.width)
    }
    func status(_ y: CGFloat) {
      let used = text(s.shown, .study(12, 540), tint, x: right, mid: y, width: 160, right: true)
      tint.setFill()
      NSBezierPath(ovalIn: NSRect(x: right - used - 13, y: y - 3.5, width: 7, height: 7)).fill()
    }
    func rule(_ y: CGFloat) { palette.sep.setFill(); NSRect(x: pad, y: y, width: w - pad * 2, height: 1).fill() }
    func meter(_ y: CGFloat) {
      guard let percent = s.percent else { return }
      let track = NSRect(x: pad, y: y, width: w - pad * 2 - 46, height: 6)
      palette.sep.setFill()
      NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
      palette.accent.setFill()
      NSBezierPath(roundedRect: NSRect(x: track.minX, y: y, width: track.width * CGFloat(percent) / 100, height: 6), xRadius: 3, yRadius: 3).fill()
      text("\(percent)%", .study(12, tabular: true), palette.muted, x: right, mid: y + 3, width: 44, right: true)
    }
    if agent {
      text("Session details", .study(14, 600), palette.ink, x: pad, mid: 28)
      status(28)
      AgentMark.draw(s.agent ?? "", in: NSRect(x: pad, y: 59, width: 48, height: 48), light: palette.isLight)
      text(words?.title ?? s.folder ?? s.agent ?? "Agent", .study(19, 600), palette.ink, x: pad + 60, mid: 73, kern: -0.55)
      let subtitle = s.folder == nil ? s.app : [s.agent, s.app].compactMap { $0 }.joined(separator: " · ")
      text(subtitle, .study(12), palette.muted, x: pad + 60, mid: 97)
      let card = NSBezierPath(roundedRect: NSRect(x: pad, y: 129, width: w - pad * 2, height: 76), xRadius: 12, yRadius: 12)
      NSGradient(starting: .study(0x25334F), ending: .study(0x151C2B))?.draw(in: card, angle: 25)
      StudyIcon.terminal.draw(in: CGRect(x: pad + 15, y: 144, width: 14, height: 14), color: .study(0xBDCCE8))
      let asking = s.state == .attention
      text(s.discovered != nil ? s.shown : asking ? "Waiting for your decision" : s.finished != nil ? "Session ended" : s.usesStatusFile ? "Following a status file" : "Timing this session",
           .study(12), .study(0xBDCCE8), x: pad + 36, mid: 151, width: w - pad * 2 - 50)
      let line = words.map { $0.news ?? $0.spokenTime(at: Date()) ?? "" }
        ?? (asking ? "Review in \(s.app)" : OrbitWorkspace.shared.clock(s) + " active")
      text(line, .code(13, .semibold), .study(0xF8FAFE), x: pad + 15, mid: 181, width: w - pad * 2 - 30, kern: 0)
      var y: CGFloat = 205
      if asking {
        text("Soltro can’t answer for you. Decide in \(s.app).", .study(13), palette.dim, x: pad, mid: 228)
        y += 40
      }
      if s.percent != nil { meter(y + 18); y += 30 }
      if !s.marks.isEmpty { text("Session history", .study(14, 600), palette.ink, x: pad, mid: y + 27, kern: -0.36) }
      y += 45
      for mark in s.marks {
        rule(y)
        (s.discovered != nil ? StudyIcon.terminal : mark.state == .attention ? .shield : mark.state == .paused ? .pause : mark.state == .failure ? .close : .check)
          .draw(in: CGRect(x: pad, y: y + 12.5, width: 14, height: 14), color: palette.dim)
        text(s.eventTitle(mark), .study(13), palette.ink, x: pad + 22, mid: y + 19.5, width: w - pad * 2 - 110)
        text(s.eventTime(mark), .study(12, tabular: true), palette.muted, x: right, mid: y + 19.5, width: 90, right: true)
        y += 39
      }
      return
    }
    text(s.app, .study(14, 600), palette.ink, x: pad, mid: 33.5, width: w - pad * 2 - 130)
    status(33.5)
    text(s.agent ?? s.method, .study(13), palette.dim, x: pad, mid: 56)
    let dial = NSBezierPath(roundedRect: NSRect(x: pad, y: 84.5, width: w - pad * 2, height: 76), xRadius: 12, yRadius: 12)
    NSGradient(starting: tint.withAlphaComponent(0.06), ending: tint.withAlphaComponent(0.13))?.draw(in: dial, angle: 15)
    text(words.map { $0.time(at: Date()) ?? $0.state } ?? OrbitWorkspace.shared.clock(s), .study(27, 615, tabular: true), palette.ink, x: pad + 16, mid: 113, kern: -0.8)
    text(words?.line ?? (s.state == .attention ? "Waiting for review" : "Actively monitored"), .study(12), palette.muted, x: pad + 16, mid: 141)
    let badge = CGRect(x: right - 56, y: 104.5, width: 36, height: 36)
    if s.logo?.draw(in: badge, light: palette.isLight) != true { StudyIcon.pulse.draw(in: badge, color: tint) }
    let about = OrbitWorkspace.shared.about(s)
    let began = words.map(\.began) ?? s.started
    let facts = [("Started", began?.formatted(date: .abbreviated, time: .standard)),
                 ("Ended", s.finished.map { about + $0.formatted(date: .abbreviated, time: .standard) } ?? "Still open"),
                 ("Elapsed", began.map { about + WatchSession.clock((s.finished ?? Date()).timeIntervalSince($0)) }),
                 ("Paused", words == nil ? WatchSession.clock(s.paused) : nil), ("Source", s.method),
                 ("Watching for", s.discovered != nil ? "Agent exit" : s.usesStatusFile ? "Final status" : "\(s.app) to quit")].compactMap { fact in fact.1.map { (fact.0, $0) } }
    for (i, fact) in facts.enumerated() {
      let y = 188 + CGFloat(i) * 28
      text(fact.0, .study(13), palette.dim, x: pad, mid: y)
      text(fact.1, .study(13, tabular: true), palette.ink, x: right, mid: y, width: w - pad * 2 - 110, right: true)
    }
    var y: CGFloat = 356
    if s.percent != nil { meter(y - 4); y += 30 }
    rule(y)
    text(evidence, .study(12), palette.dim, x: pad, mid: y + 21)
  }
}
