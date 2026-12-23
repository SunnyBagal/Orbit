import AppKit

extension AgentDetails {
  /// Numbers the session page can draw. A quota or a price alone is not one of them.
  var hasLiveNumbers: Bool {
    input != nil || output != nil || cache != nil || context != nil || contextUsed != nil || rate != nil
  }
}

/// The full Agents page in the notch: every session on the left, the chosen one on the right.
/// A signal may refresh the page. It never changes the choice.
@MainActor
final class AgentDashboard: NSView, NotchPage {
  private let hub: OrbitWorkspace
  var library: (() -> Void)?
  var settings: (() -> Void)?
  var review: ((UUID) -> Void)?
  let heading = Study.label("Agents", 17, 600, .white, kern: -0.45)
  /// The pages. Only an agent that is connected can fill the other three.
  let tabs = AgentTabs(["Overview", "Sessions", "Usage", "Limits"])
  private let updated = Study.label("", 11, 450, .study(0xA0A0A8), tabular: true)
  private(set) var tools: [NSButton] = []
  private(set) var eye: NotchHit?
  private let content = NSView()
  let empty = AgentUsageCanvas()
  let pages: AgentPages
  let card: AgentRequestCard
  let sheet = AgentConnectSheet(), offer = AgentConnectOffer()
  /// The request the person put aside to see their sessions.
  private var aside: UUID?
  let sessions: AgentDashboardSessions
  override var isFlipped: Bool { true }

  /// Few enough to read at a glance, with no report that needs the larger page.
  static func compact(_ hub: OrbitWorkspace) -> Bool {
    let watches = hub.data.sessions.filter { $0.agent != nil }
    guard hub.live == nil, AgentConnectSheet.home.claude == nil else { return false }
    return (1...4).contains(watches.count + hub.agentPresence.count) && watches.allSatisfy { hub.agents.details[$0.id] == nil }
  }

  init(hub: OrbitWorkspace) {
    self.hub = hub
    sessions = AgentDashboardSessions(hub: hub)
    pages = AgentPages(hub: hub)
    card = AgentRequestCard(hub: hub)
    super.init(frame: .zero)
    wantsLayer = true
    sessions.review = { [weak self] in self?.review?($0) }
    addSubview(heading)
    tabs.selected = 1
    tabs.picked = { [weak self] in self?.show($0) }
    updated.alignment = .right
    func tool(_ symbol: String, _ label: String, _ run: @escaping () -> Void) {
      let b = NotchHit(label, paint: { rect, hot in
        UsageInk.box(rect, .white.withAlphaComponent(hot ? 0.27 : 0.17), rect.height / 2)
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
          .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold).applying(.init(paletteColors: [.white.withAlphaComponent(0.88)])))
        icon?.drawCentered(at: NSPoint(x: rect.midX, y: rect.midY))
      }, run: run)
      b.toolTip = label
      tools.append(b)
      addSubview(b)
    }
    let eye = NotchHit("Privacy mode", paint: { [weak hub] rect, hot in
      let on = hub?.agentPrivacy == true
      UsageInk.box(rect, on ? .white.withAlphaComponent(hot ? 0.85 : 0.94) : .white.withAlphaComponent(hot ? 0.27 : 0.17), rect.height / 2)
      let icon = NSImage(systemSymbolName: on ? "eye.slash" : "eye", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 11, weight: .medium).applying(.init(paletteColors: [on ? .black : .white])))
      icon?.drawCentered(at: NSPoint(x: rect.midX, y: rect.midY))
    }) { [weak self] in
      guard let self else { return }
      self.hub.agentPrivacy.toggle()
      tick()
    }
    eye.toolTip = "Privacy mode: hides titles, folders, commands and activity"
    eye.radius = 13
    self.eye = eye
    tools.append(eye)
    addSubview(eye)
    tool("arrow.clockwise", "Refresh agents") { [weak self] in self?.hub.refreshAgents(); self?.tick() }
    tool("gearshape.fill", "Orbit Settings") { [weak self] in self?.settings?() }
    tool("sidebar.left", "Manage agents in Library") { [weak self] in self?.library?() }
    content.wantsLayer = true
    addSubview(content)
    content.addSubview(sessions)
    content.addSubview(empty)
    for view in [card, sheet, offer] as [NSView] { content.addSubview(view) }
    card.open = { [weak self] in self?.review?($0) }
    card.connect = { [weak self] in self?.connect($0) }
    sheet.done = { [weak self] in self?.tick() }
    offer.connect = { [weak self] in self?.connect() }
    offer.close = { [weak self] in AgentConnectSheet.closeSuggestion(); self?.tick() }
  }
  required init?(coder: NSCoder) { nil }

  /// Where the keyboard starts: the chosen row, which moves with the arrow keys.
  var firstRow: NSView? { sessions.selected.flatMap { sessions.rows[$0] } }

  func height(for width: CGFloat) -> CGFloat { 373 }
  func refresh() { tick() }

  private func show(_ tab: Int) {
    if tab == 1, tabs.selected == 1, let id = hub.desk.item(hub)?.request.id {
      // Sessions again: from the request to the sessions, and back.
      aside = card.isHidden ? nil : id
      wanted = card.isHidden
      tick()
      return
    }
    guard tabs.selected != tab else { return }
    tabs.selected = tab
    tick()
    if !OrbitMotion.reduceMotion { (tab == 1 ? sessions : pages).enterNotch() }
  }

  /// The Connect sheet, over the page. Orbit writes nothing before the change was on it.
  func connect(_ provider: String? = nil) {
    if tabs.selected != 1 { show(1) }
    layoutSubtreeIfNeeded()
    sheet.show(provider)
    tick()
    needsLayout = true
  }

  /// The person asked for the card, so a draft no longer holds it back.
  private var wanted = false

  /// The request to show. One with a draft in the reply field under it waits behind the tab's dot.
  private func showCard() {
    let item = hub.desk.item(hub)
    if item?.request.id != card.item?.request.id, item?.request.id != aside { aside = nil }
    let drafting = card.isHidden && !wanted && sessions.composer?.field.stringValue.isEmpty == false
    let shows = tabs.selected == 1 && item != nil && item?.request.id != aside && !drafting
    if item == nil { wanted = false }
    card.show(shows && sheet.isHidden ? item : nil)
    tabs.tabs[1].asks = item?.phase == .asks && !shows
    guard shows, let item, item.phase == .asks, hub.desk.announces(item.request.id) else { return }
    NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
      .announcement: item.hint.map(item.request.spoken) ?? item.request.spoken(covered: item.covered), .priority: NSAccessibilityPriorityLevel.high.rawValue,
    ])
  }

  func tick() {
    sessions.invalidateDraft()
    let live = hub.live
    heading.isHidden = live != nil
    if live != nil, tabs.superview == nil {
      addSubview(tabs)
      addSubview(updated)
      content.addSubview(pages)
      needsLayout = true
    }
    eye?.setAccessibilityValue(hub.agentPrivacy ? "On" : "Off")
    eye?.needsDisplay = true
    updated.stringValue = live?.updated.map { "Updated " + $0.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()) } ?? ""
    if live == nil { tabs.selected = 1 }
    if !sheet.isHidden, tabs.selected != 1 { sheet.hide() }
    showCard()
    let suggests = tabs.selected == 1 && card.isHidden && sheet.isHidden && AgentConnectSheet.suggests
      && hub.detected.values.contains { $0.provider == "Claude" && $0.ended == nil }
    if offer.isHidden == suggests { offer.isHidden = !suggests; needsLayout = true }
    pages.isHidden = tabs.selected == 1
    pages.show(tabs.selected)
    guard pages.isHidden else {
      sessions.isHidden = true
      empty.isHidden = true
      return
    }
    let none = hub.agentPresence.isEmpty && !hub.data.sessions.contains { $0.agent != nil }
    // Under the card nothing can be reached or moves.
    sessions.isHidden = none || !card.isHidden || !sheet.isHidden
    empty.isHidden = !none || !card.isHidden || !sheet.isHidden
    sessions.update()
    guard none else { return }
    let text = AgentEmptyText(hub)
    empty.describe(text.title, text.hint)
    empty.paint = { rect in
      UsageInk.box(rect, UsageInk.card, 18)
      let y = rect.midY + 28
      StudyIcon.agents.draw(in: NSRect(x: rect.midX - 15, y: y - 85, width: 30, height: 30), color: NotchInk.mint)
      for (i, line) in ([text.title] + text.lines).enumerated() {
        NotchInk.text(line, i == 0 ? 17 : 12, i == 0 ? 600 : 400, i == 0 ? .white : NotchInk.quiet,
                      x: 8, mid: y - 32 + CGFloat(i) * 22, width: rect.width - 16, align: .center)
      }
    }
  }

  override func layout() {
    super.layout()
    let pad: CGFloat = bounds.width < 500 ? 12 : bounds.width < 740 ? 26 : 30, mid: CGFloat = 42.5
    let width = max(0, bounds.width - 2 * pad), side: CGFloat = 26, step = side + 9
    let right = pad + width - CGFloat(tools.count) * step + 9
    for (i, b) in tools.enumerated() { b.frame = NSRect(x: right + CGFloat(i) * step, y: mid - side / 2, width: side, height: side) }
    let room = max(0, right - pad - 10)
    Study.place(heading, x: pad - 2, midY: mid, width: room)
    tabs.frame = NSRect(x: pad, y: mid - AgentTabs.height / 2, width: min(room, tabs.naturalWidth), height: AgentTabs.height)
    Study.place(updated, x: tabs.frame.maxX + 8, midY: mid, width: right - 8 - tabs.frame.maxX - 8)
    content.frame = NSRect(x: pad, y: 68, width: width, height: max(0, bounds.height - 95))
    for view in [empty, pages, card, sheet] as [NSView] { view.frame = content.bounds }
    let top: CGFloat = offer.isHidden ? 0 : 40
    offer.frame = NSRect(x: 0, y: 0, width: width, height: 32)
    sessions.frame = NSRect(x: 0, y: top, width: width, height: max(0, content.bounds.height - top))
  }
}
