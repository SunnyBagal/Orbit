import AppKit
import ClipCore
import ClipCoreTestSupport

/// A file watch outlives its app. Its buttons open the app again, or say why they can't.
/// The quit is an in-process notification. No app is looked up, opened or activated.
@main @MainActor
enum WatchAppQuitAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() async {
    do {
      try requireOrbitGuard()
      _ = NSApplication.shared
      NSApp.setActivationPolicy(.prohibited)
      LibraryWindow.benchOffscreen = true
      try await verify()
    } catch {
      print("FAIL setup: \(error)")
      exit(1)
    }
    if failures > 0 { exit(1) }
    print("After a watch's app quits, its buttons reopen it or say why not")
  }

  /// Waits up to five seconds. Only a failure uses all of it.
  static func wait(_ done: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !done() {
      guard ContinuousClock.now < deadline else { return false }
      try await Task.sleep(for: .milliseconds(10))
    }
    return true
  }

  static func descendants(_ view: NSView) -> [NSView] {
    view.isHidden ? [] : [view] + view.subviews.flatMap { descendants($0) }
  }
  static func button(_ title: String, in view: NSView) -> NSButton? {
    descendants(view).compactMap { $0 as? NSButton }.first { $0.title == title }
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("watch-app-quit")
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "orbit-watch-app-quit-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    guard let host = NSWorkspace.shared.runningApplications.first(where: {
      $0 != .current && !$0.isTerminated && $0.localizedName != nil && $0.bundleIdentifier != nil
    }), let name = host.localizedName, let bundle = host.bundleIdentifier else { throw CocoaError(.fileNoSuchFile) }
    let place = URL(fileURLWithPath: "/Synthetic/Host.app")
    var found: URL? = place, asked: Set<String> = [], opened: [URL] = []
    hub.findApp = { asked.insert($0); return found }
    hub.openApp = { opened.append($0) }

    let file = folder.appendingPathComponent("status.json")
    func write(_ state: String) throws { try Data(#"{"state":"\#(state)"}"#.utf8).write(to: file, options: .atomic) }
    try write("Watching")
    hub.start(host, agent: "Agent", status: file)
    let id = hub.data.sessions[0].id
    func session() -> WatchSession { hub.data.sessions.first { $0.id == id }! }
    check(try await wait { session().lastSignal != nil }, "the file was read")

    let agents = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    agents.show(agents: true)
    agents.layoutSubtreeIfNeeded()
    let watch = SessionsPage(frame: agents.frame)
    watch.show(agents: false)
    watch.layoutSubtreeIfNeeded()
    func notchPage(agents: Bool) -> NotchSessionsPage {
      let page = NotchSessionsPage(agents: agents)
      page.frame = NSRect(x: 0, y: 0, width: 510, height: 240)
      page.onReview = { hub.returnToSource($0) }
      page.refresh()
      return page
    }
    func composer() -> AgentDashboardComposer {
      let view = AgentDashboardComposer(session(), destination: .init(session(), hub: hub), hub: hub)
      view.review = { hub.returnToSource($0) }
      return view
    }
    let open = "Open \(name)", review = "Review in \(name)", reason = "Can’t find \(name) on this Mac"
    check(button(open, in: agents)?.isEnabled == true, "while the app runs, Open is available")
    check(asked.isEmpty, "and nothing is looked up")

    // The pages follow the quit by themselves, as in the Library.
    hub.onLibraryChange = { _ in agents.refresh(); watch.refresh() }
    found = nil
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didTerminateApplicationNotification, object: NSWorkspace.shared,
                                               userInfo: [NSWorkspace.applicationUserInfoKey: host])
    check(session().finished == nil, "the watch goes on")
    for (page, title) in [(agents, "Agents"), (watch, "Watch")] {
      let b = button(open, in: page)
      check(b?.isEnabled == false && b?.toolTip == reason && b?.accessibilityHelp() == reason, "\(title): Open is unavailable, with the reason")
    }
    check(descendants(agents).contains { ($0 as? NSTextField)?.stringValue == reason }, "Agents: the reason is on the page")
    check(!composer().open.isEnabled && composer().open.toolTip == reason, "notch dashboard: Open app is unavailable, with the reason")
    check(asked == [bundle], "only the watch's own app is looked up")

    found = place
    agents.refresh()
    watch.refresh()
    for page in [agents, watch] {
      opened = []
      button(open, in: page)?.performClick(nil)
      check(opened == [place], "Open opens the app again")
    }

    try write("Needs attention")
    check(try await wait { session().state == .attention }, "the request arrived after the quit")
    for page in [agents, watch] {
      opened = []
      button(review, in: page)?.performClick(nil)
      check(opened == [place], "Review opens the app again")
    }
    opened = []
    button("Review", in: notchPage(agents: false))?.performClick(nil)
    check(opened == [place], "notch: Review opens the app again")
    check(composer().open.isEnabled, "notch dashboard: Open app is available")

    found = nil
    opened = []
    agents.refresh()
    check(button(review, in: agents)?.isEnabled == false, "Review is unavailable without the app")
    let small = button("Review", in: notchPage(agents: false))
    check(small?.isEnabled == false && small?.toolTip == reason, "notch: Review is unavailable, with the reason")
    let list = notchPage(agents: true)
    var library = 0
    list.onOpenLibrary = { library += 1 }
    descendants(list).compactMap { $0 as? NotchHit }.first { $0.accessibilityLabel()?.contains("Needs review") == true }?.performClick(nil)
    check(library == 1, "notch: the request's row leads to the Library instead")
    check(opened.isEmpty, "nothing was opened")
    agents.stop()
    watch.stop()
    hub.onLibraryChange = nil
    hub.stopAll()
  }
}
