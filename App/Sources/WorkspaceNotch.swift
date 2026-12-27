import AppKit
import ClipCore

/// One owner for the notch's destinations and its rail. Dwell resolves the destination once;
/// progress ticks refresh the page in place and never decide where to go.
///
/// There is one shape, one content window and one rail. Going somewhere else changes their size and
/// content, so the notch visibly becomes the next page instead of closing and opening again.
@MainActor
final class WorkspaceNotch {
  let shell = NotchShell()
  private(set) var surface: OrbitPanel?
  private(set) var rail: OrbitPanel?
  private(set) var page: (any NotchPage)?
  private lazy var clock = PageClock { [weak self] in
    guard let page = self?.page else { return }
    if page is AgentDashboard || OrbitWorkspace.shared.data.sessions.contains(where: { $0.resumed != nil }) { page.tick() }
  }
  let rest = AgentDashboardRest(hub: .shared)
  private var store: ClipStore?
  private(set) var active: WorkspaceTool?
  private(set) var geometry: NotchGeometry?
  weak var drops: DropToNotchController?
  var onBoundary: ((NSPoint) -> Void)?
  var railChanged: ((NSRect?) -> Void)?
  /// The shape changed size under the pointer: the new hover area.
  var resized: ((NotchGeometry) -> Void)?
  var navigate: ((Destination, NotchGeometry) -> Void)?
  var close: (() -> Void)?
  var settings: (() -> Void)?
  var paste: ((ItemID) -> Void)?
  var deliver: ((ItemID, NSEvent.ModifierFlags) -> Void)?
  var railFrame: NSRect? { railTarget }

  enum Destination: Equatable {
    case home, clipboard, tool(WorkspaceTool), system

    /// The pages that are always in the notch. Optional pages (like `.system`) are decoded by name too.
    static let all: [Destination] = [.home, .clipboard] + WorkspaceTool.allCases.map(Destination.tool)

    /// The name kept between launches. Never rename or reuse one.
    var saved: String {
      switch self {
      case .home: "workspace"
      case .clipboard: "clipboard"
      case .tool(.shelves): "shelf"
      case .tool(.queue): "queue"
      case .tool(.activity): "watch"
      case .tool(.agents): "agents"
      case .tool(.calendar): "calendar"
      case .system: "system"
      }
    }

    init?(saved: String?) {
      if saved == Destination.system.saved { self = .system; return }
      guard let section = Self.all.first(where: { $0.saved == saved }) else { return nil }
      self = section
    }

    var name: String {
      switch self {
      case .home: "Workspace"
      case .clipboard: "Clipboard"
      case .tool(.shelves): "Shelf"
      case .tool(.activity): "Watch"
      case .tool(.queue): "Queue"
      case .tool(let tool): tool.title
      case .system: "System"
      }
    }
    var glyph: StudyIcon {
      switch self {
      case .home: .home
      case .clipboard: .clips
      case .tool(.shelves): .shelf
      case .tool(.activity): .watch
      case .tool(.queue): .stack
      case .tool(let tool): tool.glyph
      case .system: .chip
      }
    }
    var width: CGFloat {
      switch self {
      case .home: 1080
      case .clipboard: 880
      case .tool(.calendar): 668
      case .tool(.shelves), .tool(.queue): 696
      case .tool(.agents): 760
      case .tool(.activity): 450
      case .system: 460
      }
    }
  }

  private(set) var destination: Destination = .clipboard
  var isShowingTool: Bool { surface != nil }
  private(set) var editing = false
  private var day = CalendarDay()
  var selectedDate: Date {
    get { day.date }
    set { day.date = newValue }
  }

  // MARK: At rest

  /// Beside the notch while something runs or asks: a count on the left, progress on the right.
  static let chipWing: CGFloat = 42

  static func chipProgress(_ session: WatchSession, waiting: Int, at now: Date = Date()) -> String {
    if let percent = session.percent { return "\(percent)%" }
    guard waiting == 0 else { return "" }
    let seconds = Int(session.elapsed(at: now)), hours = seconds / 3600
    if hours == 0 { return String(format: "%02d:%02d", seconds / 60, seconds % 60) }
    if hours < 100 { return String(format: "%dh%02d", hours, seconds / 60 % 60) }
    return hours < 10000 ? "\(hours)h" : "\(hours / 24)d"
  }

  func indicators(_ screens: [NSScreen]) {
    rest.configure(rail == nil && surface == nil ? screens.map { NotchGeometry(screen: $0) } : [])
  }

  // MARK: Rail

  private func panel(_ rect: NSRect) -> OrbitPanel {
    let panel = OrbitPanel.shellWindow(frame: rect)
    panel.level = OrbitPanel.contentLevel
    panel.appearance = NSAppearance(named: .darkAqua)
    let view = NSView(frame: NSRect(origin: .zero, size: rect.size))
    view.wantsLayer = true
    panel.contentView = view
    let tracker = HoverTrackingView(frame: view.bounds)
    tracker.autoresizingMask = [.width, .height]
    tracker.onBoundary = { [weak self] point, _ in self?.onBoundary?(point) }
    view.addSubview(tracker)
    return panel
  }

  private weak var attentionDot: StudyDot?

  private func refreshAttention() {
    guard let dot = attentionDot, let button = dot.superview as? StudyButton else { return }
    let hub = OrbitWorkspace.shared
    let waiting = hub.data.sessions.contains { $0.agent != nil && $0.state == .attention } || hub.desk.waits(hub.live)
    guard dot.isHidden == waiting else { return }
    dot.isHidden = !waiting
    var value = button.isOn ? "Selected" : ""
    if waiting { value += button.isOn ? ", needs attention" : "needs attention" }
    button.setAccessibilityValue(value)
  }

  private static let basePages: [Destination] = [.home, .clipboard, .tool(.calendar), .tool(.shelves), .tool(.queue), .tool(.agents), .tool(.activity)]
  private var railGeometry: NotchGeometry?
  private var railHadSystem = false

  func showRail(_ geometry: NotchGeometry) {
    rest.configure([])
    if surface == nil { clock.stop() }
    let showsSystem = OrbitWorkspace.shared.showsSystemPage
    let pages = showsSystem ? Self.basePages + [.system] : Self.basePages
    railGeometry = geometry
    railHadSystem = showsSystem
    var controls: [StudyButton] = []
    var x: CGFloat = 5
    // The queue's button shares the width the others had without it.
    let icons = CGFloat(pages.count { $0 != destination } + (destination == .home ? 2 : 1))
    var iconStep = 42 * (icons - 1) / icons
    if showsSystem, !editing {
      // On narrow screens keep the bar inside the display with every page switched on.
      let probe = StudyButton(destination.name, glyph: destination.glyph, look: .rail, palette: .night) {}
      probe.glyphSide = 17
      probe.gap = 7
      probe.padding = 11
      probe.fontSize = 13
      probe.fontWeight = 550
      let selectedStep = max(41, probe.naturalWidth) + 1
      let maxWidth = max(240, geometry.screenFrame.width - 24)
      let availableForIcons = maxWidth - 9 - selectedStep
      if icons > 0, icons * iconStep > availableForIcons {
        iconStep = max(28, floor(availableForIcons / icons))
      }
    }
    func add(_ name: String, _ glyph: StudyIcon, side: CGFloat = 17, on: Bool = false, look: StudyButton.Look = .rail, _ run: @escaping () -> Void) -> StudyButton {
      let b = StudyButton(on || look == .notchHot ? name : "", glyph: glyph, look: look, palette: .night, run: run)
      b.identifier = NSUserInterfaceItemIdentifier(name)
      b.glyphSide = side
      b.gap = 7
      b.padding = look == .notchHot ? 14 : 11
      b.fontSize = 13
      b.fontWeight = look == .notchHot ? 600 : 550
      b.isOn = on
      b.setAccessibilityLabel(name)
      b.setAccessibilityValue(on ? "Selected" : "")
      b.toolTip = name
      let step = b.title.isEmpty ? iconStep : max(41, b.naturalWidth) + 1
      b.frame = NSRect(x: x.rounded(), y: 5, width: (x + step).rounded() - x.rounded() - 1, height: 31)
      x += step
      controls.append(b)
      return b
    }
    if editing {
      _ = add("Done", .check, side: 16, look: .notchHot) { [weak self] in self?.setEditing(false) }
    } else {
      for page in pages {
        let b = add(page.name, page.glyph, on: destination == page) { [weak self] in
          guard let self, page != self.destination, let geometry = self.geometry ?? Optional(geometry) else { return }
          self.navigate?(page, geometry)
        }
        if page == .tool(.agents) {
          let dot = StudyDot(frame: NSRect(x: b.title.isEmpty ? (b.frame.width / 2 + 7.5).rounded() : b.frame.width - 13, y: 5, width: 6, height: 6))
          dot.fill = NotchInk.orange
          dot.isHidden = true
          b.addSubview(dot)
          attentionDot = dot
          refreshAttention()
        }
        if page != .system { b.menu = libraryMenu(page) }
      }
      if destination == .home { _ = add("Edit workspace", .edit, side: 16) { [weak self] in self?.setEditing(true) } }
      _ = add("Collapse", .down, side: 16) { [weak self] in self?.close?() }
    }
    let width = x.rounded() - 1 + 5
    let rect = NSRect(x: floor(geometry.screenFrame.midX - width / 2), y: geometry.panelsRect.minY - 51, width: width, height: 41)
    let bar = rail ?? panel(rect)
    let heading = rail == nil ? nil : railTarget
    rail = bar
    railTarget = rect
    let view = bar.contentView!
    view.subviews.filter { $0 is StudyButton }.forEach { $0.removeFromSuperview() }
    view.layer?.backgroundColor = NSColor.black.cgColor
    view.layer?.cornerRadius = 20.5
    view.layer?.borderWidth = 1
    view.layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
    for b in controls { view.addSubview(b) }
    bar.hasShadow = true
    if let heading, bar.isVisible, !OrbitMotion.reduceMotion {
      // The rail rides on the shape's lower edge, so it travels with it. It may still be on its way to
      // an earlier size: the last target wins, whichever move ends last.
      if heading != rect {
        railMove += 1
        let move = railMove
        NSAnimationContext.runAnimationGroup({ context in
          context.duration = NotchMotion.duration
          context.timingFunction = NotchMotion.timing
          bar.animator().setFrame(rect, display: true)
        }, completionHandler: { [weak self, weak bar] in
          MainActor.assumeIsolated {
            if let bar, let self, self.rail === bar, move == self.railMove, bar.frame != rect { bar.setFrame(rect, display: true) }
          }
        })
      }
    } else { bar.setFrame(rect, display: true) }
    bar.orderFrontRegardless()
  }
  /// Where the rail is going, which is what hover must count while it moves.
  private(set) var railTarget: NSRect?
  private var railMove = 0

  private func libraryMenu(_ page: Destination) -> NSMenu {
    let menu = NSMenu()
    menu.addItem(BlockItem("Open in Library") { [weak self] in
      self?.close?()
      if page == .tool(.calendar), let self { OrbitWorkspace.shared.openCalendar?(selectedDate) }
      else if case .tool(let tool) = page { OrbitWorkspace.shared.open?(tool) } else { OrbitWorkspace.shared.openLibrary?() }
    })
    return menu
  }

  func setEditing(_ on: Bool) {
    guard destination == .home, let home = page as? NotchHomePage, let geometry else { return }
    editing = on
    home.editing = on
    home.refresh()
    fit(geometry, animated: true)
    if let now = self.geometry { showRail(now) }
    railChanged?(railTarget)
  }

  // MARK: Pages

  func show(_ page: WorkspaceTool, in source: NotchGeometry, store: ClipStore) -> NotchGeometry {
    showDestination(.tool(page), in: source, store: store)
  }

  private func makePage(_ destination: Destination, store: ClipStore) -> any NotchPage {
    let hub = OrbitWorkspace.shared
    switch destination {
    case .home, .clipboard:
      let home = NotchHomePage(store: store)
      home.go = { [weak self] target in if let self, let geometry { navigate?(target, geometry) } }
      home.pickDay = { [weak self] day in
        guard let self, let geometry else { return }
        selectedDate = day
        navigate?(.tool(.calendar), geometry)
      }
      home.paste = { [weak self] in self?.paste?($0) }
      return home
    case .tool(.calendar):
      let page = NotchCalendarPage()
      page.calendar.selectedDate = selectedDate
      page.calendar.onSelect = { [weak self] day in
        guard let self else { return }
        selectedDate = day
        // A month with a sixth week needs one more row.
        if let geometry { fit(geometry, animated: true); railChanged?(railTarget) }
      }
      page.calendar.onConnectInLibrary = { [weak self] in
        guard let self else { return }
        close?()
        hub.openCalendar?(selectedDate)
      }
      return page
    case .tool(.shelves), .tool(.queue):
      let page = NotchShelfPage(store: store, queue: destination == .tool(.queue))
      page.paste = { [weak self] in self?.paste?($0) }
      page.deliver = { [weak self] in self?.deliver?($0, $1) }
      page.drops = drops
      page.leave = { [weak self] in self?.close?() }
      page.releaseKeyboard = { [weak self] in self?.releaseKeyboard() }
      return page
    case .tool(.agents):
      let page = AgentDashboard(hub: hub)
      page.library = { [weak self] in self?.close?(); hub.open?(.agents) }
      page.settings = { [weak self] in self?.settings?() }
      page.review = { [weak self] id in self?.close?(); hub.returnToSource(id) }
      return page
    case .system:
      let page = NotchSystemPage()
      page.onResize = { [weak self] in
        guard let self, let geometry else { return }
        fit(geometry, animated: !OrbitMotion.reduceMotion)
        railChanged?(railTarget)
      }
      page.onDisabled = { [weak self] in self?.systemSettingChanged() }
      return page
    case .tool(let tool):
      let page = NotchSessionsPage()
      page.onDashboard = { [weak self] in
        guard let self, let geometry, let store = self.store else { return }
        let next = showDestination(.tool(.agents), in: geometry, store: store)
        resized?(next)
      }
      page.preferred = hub.data.featured?.id
      page.onOpenLibrary = { [weak self] in self?.close?(); hub.open?(tool) }
      page.onReview = { [weak self] id in self?.close?(); hub.returnToSource(id) }
      return page
    }
  }

  private func fitted(_ page: any NotchPage, in source: NotchGeometry) -> NotchGeometry {
    let narrow = source.screenFrame.width <= 1020
    let preferred: CGFloat = destination == .home && narrow ? 606 : destination.width
    let width = min(source.screenFrame.width - 38, preferred)
    let half = floor(width / 2), limit = source.screenFrame.height - source.notchRect.height - 163
    return NotchGeometry(screenFrame: source.screenFrame, menuBarHeight: source.notchRect.height, notchWidth: source.notchRect.width,
                         panelSize: NSSize(width: half, height: max(80, min(limit, page.height(for: half * 2)))))
  }

  private func hasNotch(_ geometry: NotchGeometry) -> Bool {
    (NSScreen.screens.first { $0.frame == geometry.screenFrame }?.safeAreaInsets.top ?? 0) > 0
  }

  func showDestination(_ page: Destination, in source: NotchGeometry, store: ClipStore) -> NotchGeometry {
    let page: Destination = (page == .system && !OrbitWorkspace.shared.showsSystemPage) ? .home : page
    editing = false
    // A click on a shelf or clip took the keyboard for that page only.
    let shelf = Destination.tool(.shelves)
    endKeyboardMode()
    if destination == shelf || page == shelf { releaseKeyboard() }
    destination = page
    if case .tool(let tool) = page { active = tool } else { active = nil }
    self.store = store
    let next = makePage(page, store: store), g = fitted(next, in: source)
    let before = shell.presented, animated = !OrbitMotion.reduceMotion, notch = hasNotch(g)
    let surface = self.surface ?? panel(g.panelsRect)
    self.surface = surface
    self.page?.removeFromSuperview()
    self.page = next
    surface.setFrame(g.panelsRect, display: false)
    let base = surface.contentView!
    base.layer?.backgroundColor = NSColor.black.cgColor
    next.frame = base.bounds
    base.addSubview(next, positioned: .below, relativeTo: base.subviews.first { $0 is HoverTrackingView })
    next.refresh()
    next.layoutSubtreeIfNeeded()
    geometry = g
    shell.onBoundary = { [weak self] in self?.onBoundary?($0) }
    shell.open(in: g, hasNotch: notch, animated: animated)
    surface.reveal(in: g, hasNotch: notch, animated: animated, from: before)
    let dashboard = next as? AgentDashboard
    // In the queue and on a shelf only a click on a clip or shelf takes the keyboard, so ⌘V still reaches the app after its buttons.
    surface.becomesKeyOnlyIfNeeded = dashboard == nil
    if dashboard != nil || page == .tool(.queue) || page == shelf {
      surface.acceptsKeyboard = true
      surface.initialFirstResponder = dashboard?.firstRow
      surface.keyInterceptor = { [weak self] event in
        if let self, destination == shelf { return (self.page as? NotchShelfPage)?.handleShelfKey(event) ?? false }
        guard event.keyCode == 53, event.modifierFlags.isDisjoint(with: [.command, .option, .control]) else { return false }
        self?.close?()
        return true
      }
    } else {
      surface.keyInterceptor = nil
      surface.initialFirstResponder = nil
      if surface.isKeyWindow { surface.resignKey() }
      surface.acceptsKeyboard = false
    }
    surface.orderFrontRegardless()
    showRail(g)
    clock.start(in: surface)
    return g
  }

  /// Grows or shrinks around the page that is already there. Its controls stay where they are.
  private func fit(_ source: NotchGeometry, animated: Bool) {
    guard let page, let surface else { return }
    let g = fitted(page, in: source)
    guard g.panelsRect != source.panelsRect else { return }
    let before = shell.presented, notch = hasNotch(g), moves = animated && !OrbitMotion.reduceMotion
    geometry = g
    surface.setFrame(g.panelsRect, display: true)
    page.frame = surface.contentView!.bounds
    shell.open(in: g, hasNotch: notch, animated: moves)
    let mask = surface.contentView?.layer?.mask as? CAShapeLayer
    let open = NotchOutline.open(g).offsetBy(dx: -surface.frame.minX, dy: -surface.frame.minY).path
    if let mask, moves, let before {
      var shift = CGAffineTransform(translationX: -surface.frame.minX, y: -surface.frame.minY)
      NotchMotion.move(mask, to: open, from: before.copy(using: &shift))
    } else { mask?.removeAllAnimations(); mask?.path = open }
    showRail(g)
    resized?(g)
  }

  /// The shortcut was pressed with a shelf open. False when that page has the keyboard this way
  /// already, or another page is open. The page then stays until Escape, a paste or a click elsewhere.
  func takeKeyboard() -> Bool {
    guard !hasKeyboardMode, destination == .tool(.shelves), let surface, let page = page as? NotchShelfPage else { return false }
    hasKeyboardMode = true
    surface.makeKeyAndOrderFront(nil)
    page.takeKeyboard()
    surface.onResignKey = { [weak self] in
      // The collection's menu is open: not a click elsewhere.
      if RunLoop.current.currentMode != .eventTracking { self?.close?() }
    }
    return true
  }
  private(set) var hasKeyboardMode = false
  private func endKeyboardMode() {
    hasKeyboardMode = false
    surface?.onResignKey = nil
  }

  /// Gives the keyboard back to the app in front. The page stays open.
  private func releaseKeyboard() {
    guard let surface, surface.isKeyWindow else { return }
    surface.orderOut(nil)
    surface.orderFrontRegardless()
  }

  /// A session changed. The page updates in place; the shape follows only if a row came or went.
  func refreshSessions() {
    refreshAttention()
    guard let page, let geometry else { return }
    page.tick()
    if destination == .tool(.agents) || destination == .tool(.activity) { fit(geometry, animated: true) }
  }

  func refresh() {
    guard let page, let geometry else { return }
    page.refresh()
    fit(geometry, animated: true)
  }

  /// Updates an open notch when "System page in the notch" changes. No-op while closed.
  func systemSettingChanged() {
    let on = OrbitWorkspace.shared.showsSystemPage
    if !on, destination == .system {
      if let geometry, let store {
        let next = showDestination(.home, in: geometry, store: store)
        resized?(next)
      } else {
        hide()
      }
      return
    }
    if rail != nil, railHadSystem != on, let g = geometry ?? railGeometry {
      showRail(g)
      railChanged?(railTarget)
    }
  }

  /// `keepingRail`: another destination is about to take over, so the shape stays up to become it.
  func hide(keepingRail: Bool = false) {
    editing = false
    endKeyboardMode()
    destination = .clipboard
    clock.stop()
    page?.removeFromSuperview()
    page = nil
    surface?.orderOut(nil)
    if surface != nil, !keepingRail { shell.close(animated: !OrbitMotion.reduceMotion) }
    surface = nil
    geometry = nil
    store = nil
    active = nil
    if !keepingRail { rail?.orderOut(nil); rail = nil; railTarget = nil; railGeometry = nil; railHadSystem = false }
  }
}
