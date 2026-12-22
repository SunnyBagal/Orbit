import AppKit
import Darwin

/// What 14 made-up busy Claude Code sessions cost with every page closed: CPU and wakeups over real seconds.
/// It prints figures and fails only when their notes add wakeups. Without the `// Claude` lines it measures a build that can't read them.
@main
@MainActor
enum ClaudeCostAppProbe {
  private static let seconds = 30.0
  private static let birth = UInt64(floor(Date().timeIntervalSince1970) - 1000) * 1_000_000

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    // Socket paths are short, so they are relative to this run's own folder.
    guard let own = ProcessInfo.processInfo.environment["TMPDIR"], chdir(own) == 0 else { throw CocoaError(.fileNoSuchFile) }
    setvbuf(stdout, nil, _IOLBF, 0)
    let found = AgentSnapshot(sessions: (0..<14).map { i in
      AgentSnapshot.Session(id: AgentProcess.ID(pid: pid_t(900_000 + i), birth: birth), agent: "Claude", host: nil, project: "alpha")
    })
    func discovery() -> AgentDiscovery { AgentDiscovery(prepare: { _ in { found } }) }
    let alone = measure("14 agents, scan only", OrbitWorkspace(discovery: discovery(), adapters: { _ in [] })) {}
    let folder = "cost" // Claude
    let make: @MainActor (@escaping @Sendable () -> Bool) -> [any AgentAdapter] = { projects in // Claude
      [ClaudeAdapter(projects: projects, wake: { fatalError("a note woke Orbit") }, folder: folder, isHelper: { _ in true }, version: { _ in nil }, alive: { _ in true })] // Claude
    } // Claude
    let quiet = measure("14 in Claude Code, quiet", OrbitWorkspace(discovery: discovery(), adapters: make, usage: nil)) {} // Claude
    var turn = 0 // Claude
    // Each session starts and ends a tool and draws its status line every second: 42 notes.  // Claude
    let busy = measure("14 in Claude Code, all busy", OrbitWorkspace(discovery: discovery(), adapters: make, usage: nil)) { // Claude
      turn += 1 // Claude
      for i in 0..<14 { for event in [ClaudeEvent.tool, .toolDone, .status] { leave(event, i, turn, folder) } } // Claude
    } // Claude
    let start = usage().cpu // Claude
    let sink = "sink" // Claude
    mkdir(sink, 0o700) // Claude
    let door = ClaudeDoor(sink, ClaudeChannel.notes(in: sink), SOCK_DGRAM, room: 1 << 20)! // Claude
    for turn in 0..<30 { for i in 0..<14 { for event in [ClaudeEvent.tool, .toolDone, .status] { leave(event, i, turn, sink) } } } // Claude
    door.close() // Claude
    print(String(format: "COST of leaving those notes, which the helpers do in real life: %.2f ms", usage().cpu - start)) // Claude
    precondition(max(quiet, busy) <= alone + 0.05, "Claude Code's notes add wakeups") // Claude
    print("PASS Cost of 14 sessions, figures above")
    _ = alone
  }

  private static func leave(_ event: ClaudeEvent, _ i: Int, _ turn: Int, _ folder: String) { // Claude
    var message = ClaudeMessage(event: event, session: "s\(i)", at: UInt64(Date().timeIntervalSince1970 * 1_000_000), pid: Int32(900_000 + i), birth: birth) // Claude
    (message.project, message.title, message.context, message.contextUsed) = ("alpha", "Checkout page \(i)", 200_000, UInt64(1000 + turn * 10)) // Claude
    if event != .status { (message.use, message.action) = ("t\(turn)", "Run npm run check \(turn)") } // Claude
    guard let fd = ChatChannel.open(ClaudeChannel.notes(in: folder), type: SOCK_DGRAM, with: { connect($0, $1, $2) }) else { return } // Claude
    let bytes = message.bytes // Claude
    send(fd, bytes, bytes.count, 0) // Claude
    close(fd) // Claude
  } // Claude

  /// Polls twice a second, as the clipboard check does while someone is at the Mac. Returns interrupt wakeups a second.
  private static func measure(_ name: String, _ hub: OrbitWorkspace, each second: @escaping () -> Void) -> Double {
    hub.connect(defaults: UserDefaults(suiteName: "orbit-claude-cost-" + UUID().uuidString)!)
    hub.startDiscovery(pageOpen: { false }, paused: { false })
    var ticks = 0
    func poll(for seconds: Double) {
      let end = Date(timeIntervalSinceNow: seconds)
      while Date() < end {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        ticks += 1
        if ticks % 2 == 0 { second() }
        hub.pollDiscovery(idle: false)
      }
    }
    poll(for: 2)
    let start = usage()
    poll(for: seconds)
    let end = usage(), wakes = Double(end.interrupts - start.interrupts) / seconds
    print(String(format: "COST %@: %d rows, CPU %.2f ms in %.0f s (%.4f %%), interrupt wakeups %.2f/s, idle wakeups %.2f/s", name, hub.data.sessions.count,
                 end.cpu - start.cpu, seconds, (end.cpu - start.cpu) / seconds / 10, wakes, Double(end.idle - start.idle) / seconds))
    hub.stopDiscovery()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
    return wakes
  }

  private static func usage() -> (cpu: Double, interrupts: UInt64, idle: UInt64) {
    var info = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    var scale = mach_timebase_info_data_t()
    mach_timebase_info(&scale)
    return (Double(info.ri_user_time + info.ri_system_time) * Double(scale.numer) / Double(scale.denom) / 1_000_000, info.ri_interrupt_wkups, info.ri_pkg_idle_wkups)
  }
}
