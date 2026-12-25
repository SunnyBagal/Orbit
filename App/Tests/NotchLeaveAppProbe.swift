import AppKit
import ClipCore
import ClipCoreTestSupport

/// A panel opened on hover closes once the pointer has left it, whatever the page does meanwhile, and a
/// closed one leaves no window that could take a click. Made-up sessions, an injected pointer place, and
/// boundary reports in this process only: no posted event and no drag.
@main @MainActor
enum NotchLeaveAppProbe {
  private static var faults: [String] = []
  private static var checks = 0

  private static func check(_ ok: Bool, _ what: String) {
    checks += 1
    if !ok { faults.append(what) }
  }
  private static func pause(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }

  static func main() async throws {
    try requireOrbitGuard()
    alarm(90)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    // A real held button needs a real event, so this checks only what a waiting panel listens for.
    check(HoverInteraction.movement.isSuperset(of: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]),
          "a waiting panel misses movement while a button is down")
    await verifyCorridor()
    try await verifyPanels()
    guard faults.isEmpty else {
      FileHandle.standardError.write(Data(faults.map { "FAIL " + $0 + "\n" }.joined().utf8))
      exit(1)
    }
    print("PASS Notch leave: \(checks) checks")
  }

  private static let geometry = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900),
                                              menuBarHeight: 32, notchWidth: 200)
  /// Well beside every page, level with the notch: where a browser has its tabs.
  private static let tabs = NSPoint(x: geometry.screenFrame.minX + 40, y: geometry.notchRect.minY - 20)
  private static func below(_ distance: CGFloat) -> NSPoint {
    NSPoint(x: geometry.notchRect.midX, y: geometry.notchRect.minY - distance)
  }

  /// A shorter page moved the rail up. The way to it stays open, a rest on the way does not.
  private static func verifyCorridor() async {
    let short = NotchGeometry(screenFrame: geometry.screenFrame, menuBarHeight: 32, notchWidth: 200,
                              panelSize: NSSize(width: 225, height: 149))
    let rail = NSRect(x: geometry.notchRect.midX - 160, y: short.panelsRect.minY - 51, width: 320, height: 41)
    var pointer = below(280), closed = 0
    let hover = HoverInteraction(leaveDelay: 0.08, pointerLocation: { pointer }) { closed += 1 }
    func start() {
      pointer = below(280)
      hover.beginHover(in: short)
      hover.railRegion = rail
      hover.waitForPointerMovement()
      pointer = below(240)
      hover.pointerCrossedBoundary(at: pointer)
    }
    start()
    await pause(130)
    check(closed == 0, "a pause on the way to the rail closed the panel")
    pointer = NSPoint(x: rail.midX, y: rail.midY)
    hover.pointerCrossedBoundary(at: pointer)
    await pause(700)
    check(closed == 0, "the panel closed under a pointer on the rail")
    start()
    await pause(900)
    check(closed == 1, "a pointer resting short of the rail keeps the panel open")
    hover.stop()
  }

  private static func session(_ agent: String?, _ state: WatchSession.State = .running) -> WatchSession {
    let now = Date()
    var session = WatchSession(app: "Example", bundle: "com.example.fixture", agent: agent, started: now, resumed: now)
    session.state = state
    return session
  }

  private static func verifyPanels() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("notch-leave"))
    let app = OrbitApp { _, _, _, _ in preconditionFailure("Unexpected paste") }
    var point = below(-16)
    app.pointerLocation = { point }
    app.configureHistoryPanels(store: store, geometry: geometry)
    let trigger = app.makeHoverWindow(in: geometry)
    trigger.orderFrontRegardless()
    defer { trigger.orderOut(nil) }
    let hub = OrbitWorkspace.shared, notch = app.workspaceNotch
    let suite = "OrbitNotchLeave." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    hub.connect(defaults: defaults)

    var isOpen: Bool { notch.surface != nil || notch.rail != nil }
    func sessions(_ count: Int) { hub.update(activity: true) { $0.sessions = (0..<count).map { _ in session("Codex") } } }
    /// Rests on the closed notch until the page opens, then goes to `place` inside it.
    func opens(_ page: WorkspaceNotch.Destination, at place: NSPoint = below(40)) async {
      hub.openedSection(page)
      point = below(-16)
      if let event = NSEvent.enterExitEvent(with: .mouseEntered, location: trigger.convertPoint(fromScreen: point), modifierFlags: [],
           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: trigger.windowNumber, context: nil, eventNumber: 1,
           trackingNumber: 0, userData: nil) { trigger.contentView?.mouseEntered(with: event) }
      await pause(500)
      check(notch.surface != nil && notch.destination == page, "setup: \(page.name) did not open")
      point = place
      notch.onBoundary?(point)
    }
    func leaves() { point = tabs; notch.onBoundary?(point) }
    /// Closed, and nothing left that takes a click. The trigger over the notch always stays.
    func closed(_ what: String) async {
      check(!isOpen, what + ": the panel stays open")
      await pause(400)
      let left = NSApp.windows.filter { $0 !== trigger && $0.isVisible && !orbitWindowRequest($0).ignoresMouse }
      check(isOpen || left.isEmpty, what + ": \(left.count) windows still take clicks")
      if isOpen { notch.close?(); await pause(400) }
    }

    let watch = WorkspaceNotch.Destination.tool(.activity), agents = WorkspaceNotch.Destination.tool(.agents)
    sessions(1)
    await opens(watch)
    leaves()
    await pause(500)
    await closed("nothing changes")

    for (what, change) in [("a session arrives", { sessions(3) }), ("a session ends", { sessions(1) }),
                           ("a request arrives", { hub.update(activity: true) { $0.sessions.insert(session("Claude", .attention), at: 0) } })] {
      await opens(watch)
      let before = notch.geometry?.panelsRect
      leaves()
      await pause(120)
      change()
      check(notch.geometry?.panelsRect != before, "setup: \(what), and the page keeps its size")
      await pause(500)
      await closed(what)
    }

    sessions(1)
    await opens(watch)
    leaves()
    for i in 0..<6 { sessions(i % 2 == 0 ? 3 : 1); await pause(100) }
    await closed("sessions come and go")

    // The agents page keeps its size, whatever arrives.
    sessions(1)
    await opens(agents)
    let size = notch.geometry?.panelsRect
    leaves()
    await pause(120)
    sessions(3)
    check(notch.geometry?.panelsRect == size, "the agents page changed its size")
    await pause(500)
    await closed("a session arrives on the agents page")

    // A page that shrinks under a resting pointer has not been left.
    sessions(3)
    await opens(watch, at: below(280))
    sessions(1)
    await pause(900)
    check(isOpen, "the page closed under a pointer that never moved")
    // It waits for the next movement, so it must be out of the way: only the shape's own window may
    // still reach the pointer, and that one is clear there.
    check(notch.surface?.frame == notch.geometry?.panelsRect, "the page's window kept its old size")
    check(notch.rail?.frame == notch.railTarget, "the rail's window is not at the new edge")
    let reaching = NSApp.windows.filter {
      $0 !== trigger && $0 !== notch.shell.shellWindow && $0.isVisible && !orbitWindowRequest($0).ignoresMouse && $0.frame.contains(point)
    }
    check(reaching.isEmpty, "\(reaching.count) windows take clicks outside the new shape")
    check(notch.shell.presented?.contains(point) == false, "the shape still covers the pointer")
    leaves()
    await pause(500)
    await closed("the pointer leaves a page that shrank")

    // The person went from a tall page to a short one and rests where the rail was.
    let center = NSWorkspace.shared.notificationCenter
    for (what, name) in [("the Mac wakes", NSWorkspace.didWakeNotification),
                         ("another app comes to the front", NSWorkspace.didActivateApplicationNotification)] {
      await opens(agents, at: below(280))
      if let now = notch.geometry { notch.navigate?(watch, now) }
      await pause(700)
      check(isOpen, "\(what): a chosen page closed under a resting pointer")
      center.post(name: name, object: NSWorkspace.shared)
      await pause(500)
      await closed(what)
    }

    // A drag that ends beside an open, empty shelf.
    let drop = DropToNotchController(store: store, dragChangeCount: { 0 }, dragAdvertisedTypes: { [] },
                                     screenForPoint: { _ in nil }, isMouseButtonDown: { false }, frontmostAppBundleID: { nil })
    app.configureShelfDrops(drop)
    await opens(.tool(.shelves))
    drop.onDragActiveChange?(true)
    leaves()
    await pause(500)
    check(isOpen, "the shelf closed during a drag")
    drop.onDragActiveChange?(false)
    await pause(500)
    await closed("a drag ends")

    // The same shelf chosen on the rail, so it waits for movement. A file's drag is movement too: it
    // starts the leave timer, and the drop's own rule must still win.
    await opens(agents, at: below(410))
    if let now = notch.geometry { notch.navigate?(.tool(.shelves), now) }
    check(notch.geometry?.containsHoverPoint(point) == false, "setup: the pointer is still inside the shelf")
    leaves()
    await pause(120)
    drop.onDragActiveChange?(true)
    await pause(500)
    check(isOpen, "a file's drag closed the shelf it was meant for")
    drop.onDragActiveChange?(false)
    await pause(500)
    await closed("a drag to a chosen shelf ends")

    // Opened by the shortcut: the pointer has no say.
    app.open(.keyboard, in: geometry)
    point = tabs
    notch.onBoundary?(point)
    center.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
    await pause(700)
    check(isOpen, "the shortcut's panel closed because of the pointer")
    notch.close?()
    await pause(400)
    await closed("the shortcut's panel is closed")

    sessions(1)
    await opens(watch)
    app.applicationDidChangeScreenParameters(Notification(name: NSApplication.didChangeScreenParametersNotification))
    check(!isOpen, "a screen change leaves the panel open")
  }
}
