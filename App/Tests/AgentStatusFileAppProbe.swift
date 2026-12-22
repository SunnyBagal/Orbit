import AppKit
import ClipCore
import ClipCoreTestSupport

/// Bad labels never cost a request, and a file that can't be read never hides one.
/// Synthetic status files and a private suite only.
@main @MainActor
enum AgentStatusFileAppProbe {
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
    print("PASS Agent status files with bad labels or no readable content")
  }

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
    let folder = try makeTemporaryStoreDirectory("agent-status-file")
    let file = folder.appendingPathComponent("status.json")
    func write(_ json: String) throws { try Data(json.utf8).write(to: file, options: .atomic) }
    func read(_ json: String) throws -> WatchSignal? { try write(json); return WatchSignal.read(file) }

    // One bad field, beside a good title that must not be shown alone.
    let long = String(repeating: "a", count: 161)
    let bad = [("an empty label", #""action":"""#), ("a long label", #""action":"\#(long)""#), ("a line break", #""action":"a\nb""#),
               ("a number as a label", #""action":5"#), ("text as a count", #""input":"many""#), ("a negative count", #""input":-1"#),
               ("a fraction as a count", #""input":1.5"#), ("a plan of numbers", #""plan":[1,2]"#),
               ("a plan step out of range", #""plan":["One"],"completed":2"#), ("a malformed ID", #""session":"none""#)]
    for (name, field) in bad {
      let signal = try read(#"{"state":"Needs attention","progress":40,"details":{"title":"Good",\#(field)}}"#)
      check(signal?.state == .attention && signal?.progress == 40, "\(name) keeps the state and progress")
      check(signal != nil && signal?.details == nil, "\(name) drops all details")
    }
    for (name, value) in [("text", #""none""#), ("a list", "[]"), ("a number", "7")] {
      let signal = try read(#"{"state":"Watching","details":\#(value)}"#)
      check(signal?.state == .running && signal?.details == nil, "\(name) in place of details keeps the state")
    }
    let good = try read(#"{"state":"Watching","progress":25,"details":{"title":"Good","input":1}}"#)
    check(good?.details == AgentDetails(title: "Good", input: 1) && good?.progress == 25, "good details still arrive")
    check(try read(#"{"state":"Watching"}"#) == WatchSignal(state: .running, progress: nil, details: nil), "details stay optional")

    // Anything else that is wrong still refuses the file.
    let refused = [("cut off", #"{"state":"Needs attention","details":{"title":"#), ("without a state", #"{"details":{"title":"Good"}}"#),
                   ("with an unknown state", #"{"state":"Waiting"}"#), ("with a state only Orbit sets", #"{"state":"Paused"}"#),
                   ("with progress past 100", #"{"state":"Watching","progress":101}"#),
                   ("with text as progress", #"{"state":"Watching","progress":"half"}"#),
                   ("over 4 KiB", #"{"state":"Watching","details":{"title":"\#(String(repeating: "a", count: 4096))"}}"#)]
    for (name, json) in refused { check(try read(json) == nil, "a file \(name) is refused") }

    // The same through a watch, to the badge and the notch's Agents page.
    let suite = "orbit-agent-status-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    // Any running app can stand in for the host. It is only named, never touched.
    guard let host = NSWorkspace.shared.runningApplications.first(where: {
      $0 != .current && !$0.isTerminated && $0.localizedName != nil && $0.bundleIdentifier != nil
    }) else { throw CocoaError(.fileNoSuchFile) }
    try write(#"{"state":"Watching","details":{"title":"Before"}}"#)
    hub.start(host, agent: "Claude", status: file)
    let id = hub.data.sessions[0].id
    func session() -> WatchSession { hub.data.sessions.first { $0.id == id }! }
    func waiting() -> Int { AgentDashboardRest.Chips.waiting(hub.data) }
    check(try await wait { hub.agents.details[id]?.title == "Before" }, "the watch reads its labels")
    try write(#"{"state":"Needs attention","details":{"title":"After","action":""}}"#)
    check(try await wait { session().state == .attention }, "a request with a bad label arrives")
    check(session().signalUnavailable == false && waiting() == 1, "the closed notch counts it")
    check(hub.agents.details[id] == nil, "neither the old labels nor half of the new ones stay")

    let page = AgentDashboard(hub: hub)
    page.frame = NSRect(x: 0, y: 0, width: 696, height: page.height(for: 696))
    func says() -> String {
      page.tick()
      page.layoutSubtreeIfNeeded()
      return page.sessions.rows[id]?.summary ?? ""
    }
    check(says().contains("Waiting for you"), "the notch's Agents page shows the request")
    try write("{")
    check(try await wait { session().signalUnavailable == true }, "a file that can't be read is noticed")
    check(session().dashboardStatus(nil) == "Waiting for you", "the request comes before the trouble with its file")
    check(says().contains("Waiting for you") && !says().contains("Unavailable") && waiting() == 1,
          "the notch's Agents page still shows the request")
    try write(#"{"state":"Watching"}"#)
    check(try await wait { session().state == .running }, "the answered request resumes")
    try write("{")
    check(try await wait { session().signalUnavailable == true }, "trouble while running is noticed")
    check(says().contains("Unavailable"), "and shown, with no request in the way")
    hub.stopAll()
  }
}
