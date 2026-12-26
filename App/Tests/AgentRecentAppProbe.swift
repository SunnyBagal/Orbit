import AppKit
import ClipCore

/// "Recent activity" on the Library's Agents page after a visit elsewhere. A session keeps its last 24
/// events, so a full log has as many lines after two more as before. Every session is made up.
@main @MainActor
enum AgentRecentAppProbe {
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
  static func lines(_ page: NSView) -> [NSView] { all(page).filter { String(describing: type(of: $0)) == "RecentLine" } }
  static func words(_ page: NSView) -> [String] { lines(page).compactMap { $0.accessibilityLabel() } }

  static func run() {
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil)
    let suite = "orbit-agent-recent-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    hub.connect(defaults: defaults)
    OrbitWorkspace.shared = hub

    // Pauses and goes on, an hour apart, so that no two lines say the same.
    let start = Date(timeIntervalSinceNow: -40 * 3_600)
    var session = WatchSession(app: "Synthetic", bundle: "com.example.synthetic", agent: "Claude", started: start, resumed: start)
    var hours = 0
    func turn(_ session: inout WatchSession) {
      for state in [WatchSession.State.paused, .running] {
        hours += 1
        session.change(to: state, at: start.addingTimeInterval(Double(hours) * 3_600))
      }
    }
    for _ in 0..<12 { turn(&session) }
    hub.update(activity: true) { $0.sessions = [session] }
    check(hub.data.sessions.first?.log?.count == 24, "control: the log is full")

    var windows: [NSWindow] = []
    func page() -> SessionsPage {
      let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
      let window = NSWindow(contentRect: page.frame, styleMask: .borderless, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = page
      windows.append(window)
      page.show(agents: true)
      page.layoutSubtreeIfNeeded()
      return page
    }
    let kept = page(), first = lines(kept), old = words(kept)
    check(first.count == 6, "control: six lines", "\(first.count)")

    kept.stop()
    kept.show(agents: true)
    check(zip(first, lines(kept)).allSatisfy { $0 === $1 } && lines(kept).count == 6, "nothing changed: the lines are the ones that were built")

    kept.stop()
    hub.update(activity: true) { turn(&$0.sessions[0]) }
    check(hub.data.sessions[0].log?.count == 24 && hub.data.sessions[0].state == .running, "control: two more events, as many lines, the same state")
    kept.show(agents: true)
    let fresh = words(page())
    check(fresh != old, "control: a page built now says something else")
    check(words(kept) == fresh, "back on the page: it says what a page built now says", "\(words(kept).first ?? "none") / \(fresh.first ?? "none")")

    // The page is open.
    hub.update(activity: true) { turn(&$0.sessions[0]) }
    kept.refresh()
    check(words(kept) == words(page()), "the open page has two more events too")
    let now = lines(kept)
    kept.refresh()
    check(zip(now, lines(kept)).allSatisfy { $0 === $1 }, "a tick without an event builds nothing")
  }

  static func main() {
    setvbuf(stdout, nil, _IOLBF, 0)
    do { try requireOrbitGuard() } catch { print("STOPPED \(error)"); exit(2) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    AgentMotionView.isSeen = { _ in false }
    AgentConnectSheet.home = .init()
    run()
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
