import AppKit

/// Only explicit navigation replaces the body. A signal may refresh a page, never select it.
@MainActor
final class AgentDashboard: NSView, NotchPage {
  private let hub: OrbitWorkspace
  var library: (() -> Void)?
  var settings: (() -> Void)?
  var review: ((UUID) -> Void)?
  private let track = NSView(), selection = NSView()
  private(set) var tabs: [AgentProviderRow] = []
  private let stamp = Study.label("", 11, 500, NotchInk.quiet)
  private var tools: [NSButton] = []
  private let empty = AgentUsageCanvas()
  let connect = StudyButton("Open Agents in Library", glyph: .pop, look: .notch, palette: .night)
  private let pages: [NSView]
  private var index: Int
  var body: NSView { pages[index] }
  override var isFlipped: Bool { true }

  static func compact(_ hub: OrbitWorkspace) -> Bool {
    let watches = hub.data.sessions.filter { $0.agent != nil }
    return !watches.isEmpty && watches.allSatisfy { hub.agents.details[$0.id] == nil }
  }

  init(hub: OrbitWorkspace) {
    self.hub = hub
    let sessions = NotchSessionsPage(agents: true)
    pages = [AgentOverviewPage(palette: .historyNight, hub: hub), sessions,
             AgentUsagePage(palette: .historyNight, hub: hub), AgentLimitsPage(palette: .historyNight, hub: hub)]
    index = hub.data.sessions.contains { $0.agent != nil && $0.finished == nil } ? 1 : 0
    super.init(frame: .zero)
    wantsLayer = true
    sessions.onOpenLibrary = { [weak self] in self?.library?() }
    sessions.onReview = { [weak self] in self?.review?($0) }
    track.wantsLayer = true
    track.layer?.backgroundColor = NSColor.study(0x202022).cgColor
    track.layer?.cornerRadius = 16
    selection.wantsLayer = true
    selection.layer?.cornerRadius = 13
    selection.layer?.backgroundColor = NSColor.study(0x414145).cgColor
    addSubview(track)
    track.addSubview(selection)
    for (i, title) in ["Overview", "Sessions", "Usage", "Limits"].enumerated() {
      let tab = AgentProviderRow(title)
      tab.pick = { [weak self] in self?.select(i) }
      tab.move = { [weak self] in self?.select(i + $0) }
      tab.paint = { [weak tab] rect, hot in
        NotchInk.text(title, 12, 550, hot || tab?.chosen == true ? .white : NotchInk.quiet,
                      x: 0, mid: rect.midY, width: rect.width, align: .center)
      }
      track.addSubview(tab)
      tabs.append(tab)
    }
    addSubview(stamp)
    func tool(_ symbol: String, _ label: String, _ run: @escaping () -> Void) {
      let b = NotchHit(label, paint: { rect, hot in
        UsageInk.box(rect, .white.withAlphaComponent(hot ? 0.23 : 0.12), rect.height / 2)
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon?.draw(in: rect.insetBy(dx: 6, dy: 6), from: .zero, operation: .sourceOver, fraction: 0.88, respectFlipped: true, hints: nil)
      }, run: run)
      b.toolTip = label
      tools.append(b)
      addSubview(b)
    }
    tool("arrow.clockwise", "Refresh agent status") { [weak self] in self?.hub.refreshAgents(); self?.tick() }
    tool("gearshape.fill", "Orbit Settings") { [weak self] in self?.settings?() }
    tool("sidebar.left", "Manage agents in Library") { [weak self] in self?.library?() }
    connect.run = { [weak self] in self?.library?() }
    empty.addSubview(connect)
    addSubview(empty)
    select(index)
  }
  required init?(coder: NSCoder) { nil }

  private func select(_ i: Int) {
    guard pages.indices.contains(i), body.superview == nil || i != index else { return }
    let changing = body.superview != nil
    body.removeFromSuperview()
    index = i
    for (j, tab) in tabs.enumerated() {
      tab.chosen = j == i
      tab.summary = j == i ? "Selected" : ""
    }
    let target = tabs[i].frame
    if changing && !OrbitMotion.reduceMotion {
      NSAnimationContext.runAnimationGroup { context in
        context.duration = 0.23
        context.timingFunction = NotchMotion.timing
        selection.animator().setFrameOrigin(target.origin)
      }
    } else { selection.frame = target }
    body.wantsLayer = true
    addSubview(body)
    needsLayout = true
    layoutSubtreeIfNeeded()
    refresh()
    if changing && !OrbitMotion.reduceMotion { (body.isHidden ? empty : body).enterNotch() }
  }

  func height(for width: CGFloat) -> CGFloat { width < 452 ? 358 : 324 }
  func refresh() {
    tick()
    (body as? NotchPage)?.refresh()
  }

  func tick() {
    let watches = hub.data.sessions.filter { $0.agent != nil }
    let latest = watches.compactMap { hub.agents.updated[$0.id] }.max()
    stamp.stringValue = latest.map { "Updated " + $0.formatted(date: .omitted, time: .shortened) } ?? "No reports yet"
    let guide = watches.isEmpty || (index != 1 && Self.compact(hub))
    body.isHidden = guide
    empty.isHidden = !guide
    connect.isHidden = !guide
    if guide {
      let headline = ["Follow your agents", "Connect a session", "Track token usage", "See remaining limits"][index]
      let line = "In Agents, choose New session, then a provider and app."
      let action = "Choose Watch Status File or Connect Interactive Session."
      empty.describe(headline, line + " " + action)
      empty.paint = { rect in
        UsageInk.box(rect, .study(0x1C1C1E), 16)
        let y = rect.midY
        StudyIcon.agents.draw(in: NSRect(x: rect.midX - 15, y: y - 85, width: 30, height: 30), color: NotchInk.mint)
        for (i, text) in [headline, line, action].enumerated() {
          NotchInk.text(text, i == 0 ? 17 : 12, i == 0 ? 600 : 400, i == 0 ? .white : NotchInk.quiet,
                        x: 8, mid: y - 32 + CGFloat(i) * 22, width: rect.width - 16, align: .center)
        }
      }
    } else if let page = body as? AgentUsageBody { page.update(now: Date()) }
    else { (body as? NotchPage)?.tick() }
  }

  override func layout() {
    super.layout()
    let pad: CGFloat = bounds.width < 500 ? 12 : 26
    let width = max(0, bounds.width - 2 * pad), stacked = bounds.width < 452
    let tabWidth = min(72, floor(max(0, width - 6) / 4))
    track.frame = NSRect(x: pad, y: 12, width: tabWidth * 4 + 6, height: 32)
    for (i, tab) in tabs.enumerated() {
      tab.frame = NSRect(x: 3 + CGFloat(i) * tabWidth, y: 3, width: tabWidth, height: 26)
    }
    if selection.frame.size != tabs[index].frame.size { selection.frame = tabs[index].frame }
    let y: CGFloat = stacked ? 48 : 15
    let right = pad + width - 94
    for (i, b) in tools.enumerated() { b.frame = NSRect(x: right + CGFloat(i) * 34, y: y, width: 26, height: 26) }
    let left = stacked ? pad : track.frame.maxX + 8
    stamp.frame = NSRect(x: left, y: y + 5, width: max(0, right - left - 10), height: 16)
    stamp.alignment = .right
    stamp.isHidden = stamp.frame.width < 100
    let top = y + 39
    let rect = NSRect(x: pad, y: top, width: width, height: max(0, bounds.height - top - 16))
    body.frame = rect
    empty.frame = rect
    connect.frame = NSRect(x: width / 2 - 93, y: rect.height / 2 + 38, width: 186, height: 32)
  }
}
