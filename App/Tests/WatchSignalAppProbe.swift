import AppKit
import ClipCore
import ClipCoreTestSupport

/// A file watch outlives its host app, and a failed read says nothing about the task.
/// Synthetic status files, a private suite and in-process notifications only.
@main @MainActor
enum WatchSignalAppProbe {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if !ok { failures += 1 }
    print((ok ? "ok " : "FAIL ") + what)
  }

  static func main() {
    var finished = false
    Task { @MainActor in
      do {
        try await verify()
      } catch {
        print("FAIL setup")
        exit(1)
      }
      finished = true
    }
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
    if failures > 0 { exit(1) }
    print("Watch host quit and unreadable status file checks passed")
  }

  /// Waits up to three seconds for the file notification and the read that follows it.
  static func wait(_ done: () -> Bool) async throws -> Bool {
    for _ in 0..<60 {
      if done() { return true }
      try await Task.sleep(for: .milliseconds(50))
    }
    return done()
  }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let folder = try makeTemporaryStoreDirectory("watch-signal")
    let suite = "orbit-watch-signal-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    // Any running app can stand in for the host. It is only named, never touched.
    guard let host = NSWorkspace.shared.runningApplications.first(where: {
      $0 != .current && !$0.isTerminated && $0.localizedName != nil && $0.bundleIdentifier != nil
    }) else { throw CocoaError(.fileNoSuchFile) }
    func session(_ id: UUID) -> WatchSession { hub.data.sessions.first { $0.id == id }! }
    func write(_ json: String, _ file: URL) throws { try Data(json.utf8).write(to: file, options: .atomic) }
    func watch(_ file: URL?, agent: String? = nil) -> UUID {
      hub.start(host, agent: agent, status: file)
      return hub.data.sessions[0].id
    }
    func quitHost() {
      NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didTerminateApplicationNotification, object: NSWorkspace.shared,
                                                 userInfo: [NSWorkspace.applicationUserInfoKey: host])
    }

    // W1
    let build = folder.appendingPathComponent("build.json"), held = folder.appendingPathComponent("held.json")
    try write(#"{"state":"Watching","progress":20}"#, build)
    try write(#"{"state":"Watching"}"#, held)
    let timer = watch(nil), file = watch(build), paused = watch(held)
    check(try await wait { session(file).percent == 20 && session(paused).lastSignal != nil }, "W1 both files were read")
    hub.change(paused, to: .paused)
    quitHost()
    check(session(timer).state == .ended && session(timer).finished != nil, "W1 a timer ends with its app")
    check(session(file).state == .running && session(file).finished == nil, "W1 a file watch survives its host")
    check(session(paused).state == .paused, "W1 a paused file watch survives its host")
    try write(#"{"state":"Watching","progress":70}"#, build)
    check(try await wait { session(file).percent == 70 }, "W1 progress still arrives after the host quit")
    try write(#"{"state":"Succeeded"}"#, build)
    check(try await wait { session(file).state == .success }, "W1 the final state still arrives after the host quit")
    try write(#"{"state":"Failed"}"#, held)
    hub.change(paused, to: .running)
    check(try await wait { session(paused).state == .failure }, "W1 a paused file watch resumes and finishes")

    // W2
    let status = folder.appendingPathComponent("agent.json")
    try write(#"{"state":"Needs attention","progress":40}"#, status)
    let asks = watch(status, agent: "Agent")
    check(try await wait { session(asks).state == .attention }, "W2 the request arrived")
    let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
    page.show(agents: true)
    page.layoutSubtreeIfNeeded()
    func says(_ text: String) -> Bool {
      func labels(_ view: NSView) -> [String] {
        view.isHidden ? [] : [(view as? NSTextField)?.stringValue ?? ""] + view.subviews.flatMap(labels)
      }
      page.refresh()
      return labels(page).contains { $0.contains(text) }
    }
    check(!says("can’t be read"), "W2 no trouble is shown while the file is fine")
    func stillAsks(_ when: String) {
      let s = session(asks)
      check(s.state == .attention && s.shown == "Needs review" && hub.data.featured?.id == asks, "W2 the request stays \(when)")
      check(s.percent == 40, "W2 progress stays \(when)")
      check((s.log ?? []).map(\.state) == [.attention], "W2 no Resumed mark \(when)")
    }
    try FileManager.default.removeItem(at: status)
    check(try await wait { session(asks).signalUnavailable == true }, "W2 a missing file is noticed")
    stillAsks("while the file is missing")
    check(says("can’t be read"), "W2 Agents shows the trouble apart from the request")
    try write("{", status)
    try await Task.sleep(for: .milliseconds(400))
    check(session(asks).signalUnavailable == true, "W2 a malformed file is trouble too")
    stillAsks("while the file is malformed")
    try write(#"{"state":"Needs attention","progress":40}"#, status)
    check(try await wait { session(asks).signalUnavailable == false }, "W2 a good file clears the trouble")
    stillAsks("once the file is back")
    check(!says("can’t be read"), "W2 the trouble leaves Agents again")
    try write(#"{"state":"Watching","progress":65}"#, status)
    check(try await wait { session(asks).state == .running }, "W2 the answered request resumes")
    check((session(asks).log ?? []).map(\.state) == [.attention, .running], "W2 a real resume is marked once")
    try FileManager.default.removeItem(at: status)
    check(try await wait { session(asks).signalUnavailable == true }, "W2 a missing file is noticed while running")
    check(session(asks).state == .running && session(asks).percent == 65 && session(asks).shown == "Unavailable",
          "W2 running keeps its progress and says the file is unavailable")
    let never = watch(folder.appendingPathComponent("never.json"))
    check(try await wait { session(never).signalUnavailable == true }, "W2 a file that never existed is noticed")
    check(session(never).state == .running && session(never).log == nil, "W2 and leaves no mark")
    page.stop()
    hub.stopAll()
  }
}
