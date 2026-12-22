import AppKit
import Darwin

/// What 14 made-up agents cost with every page closed: CPU and wakeups over real seconds, and CPU for each sweep.
/// It prints figures and fails only when Herdr adds wakeups. Without the `// Herdr` lines it measures a build that has no adapters.
@main
@MainActor
enum AgentHerdrCostAppProbe {
  private static let seconds = 30.0
  private static let base = floor(Date().timeIntervalSince1970) - 1000
  private static let agents: [AgentProcess] = (0..<14).map { (i: Int) -> AgentProcess in
    let birth = UInt64((base + 10) * 1_000_000)
    let id = AgentProcess.ID(pid: pid_t(900_000 + i), birth: birth)
    return AgentProcess(id: id, parent: 1, terminal: dev_t(i + 1), name: i % 7 == 6 ? "codex" : "claude")
  }
  private static let snapshot = AgentSnapshot(sessions: agents.map { (one: AgentProcess) -> AgentSnapshot.Session in
    AgentSnapshot.Session(id: one.id, agent: one.agent!, host: nil, project: "alpha")
  })

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    setvbuf(stdout, nil, _IOLBF, 0)
    guard let folder = ProcessInfo.processInfo.environment["TMPDIR"], chdir(folder) == 0 else { throw CocoaError(.fileNoSuchFile) }
    func discovery() -> AgentDiscovery {
      let found = snapshot
      return AgentDiscovery(prepare: { _ in { found } })
    }
    let alone = measure("14 agents, scan only", OrbitWorkspace(discovery: discovery(), adapters: { _ in [] })) {} // Herdr
    let core = Core("cost.sock") // Herdr
    let table = Dictionary(uniqueKeysWithValues: agents.map { ($0.id.pid, $0) }) // Herdr
    let make: @Sendable (@escaping @Sendable () -> Bool) -> [any AgentAdapter] = { projects in // Herdr
      [HerdrAdapter(projects: projects, socket: "cost.sock", window: "none.sock", // Herdr
                    processes: HerdrProcesses(find: { table[$0] }, group: { _ in [] }), raise: {})] // Herdr
    } // Herdr
    let quiet = measure("14 agents in Herdr, quiet", OrbitWorkspace(discovery: discovery(), adapters: make)) {} // Herdr
    var seq = 100 // Herdr
    let busy = measure("14 agents in Herdr, a word each second", OrbitWorkspace(discovery: discovery(), adapters: make)) { // Herdr
      seq += 1 // Herdr
      core.send(event(seq, seq % 14, seq % 3 == 0 ? "done" : "working")) // Herdr
    } // Herdr
    sweeps()
    print("PASS Cost of 14 agents, figures above")
    precondition(max(quiet, busy) <= alone + 0.05, "Herdr adds wakeups") // Herdr
  }

  /// Polls twice a second, as the clipboard check does while someone is at the Mac. Returns interrupt wakeups a second.
  private static func measure(_ name: String, _ hub: OrbitWorkspace, each second: @escaping () -> Void) -> Double {
    let defaults = UserDefaults(suiteName: "orbit-agent-cost-" + UUID().uuidString)!
    hub.connect(defaults: defaults)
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
    poll(for: 2) // the first sweep and the first connection
    let start = usage()
    poll(for: seconds)
    let end = usage()
    let rows = hub.data.sessions.count
    hub.stopDiscovery()
    let wakes = Double(end.interrupts - start.interrupts) / seconds
    print(String(format: "COST %@: %d rows, CPU %.2f ms in %.0f s (%.4f %%), interrupt wakeups %.2f/s, idle wakeups %.2f/s", name, rows,
                 end.cpu - start.cpu, seconds, (end.cpu - start.cpu) / seconds / 10, wakes, Double(end.idle - start.idle) / seconds))
    return wakes
  }

  /// The same sweep again, which is nearly every one, and one that changes a row.
  private static func sweeps() {
    let hub = OrbitWorkspace()
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-cost-" + UUID().uuidString)!)
    hub.applyDiscovery(snapshot, at: Date())
    var start = usage().cpu
    for _ in 0..<2000 { hub.applyDiscovery(snapshot, at: Date()) }
    let same = (usage().cpu - start) / 2000
    var other = snapshot
    other.sessions[0].project = "beta"
    start = usage().cpu
    for i in 0..<2000 { hub.applyDiscovery(i % 2 == 0 ? other : snapshot, at: Date()) }
    print(String(format: "COST sweep of 14 agents, Debug build: unchanged %.1f us, one folder changed %.1f us", same * 1000, (usage().cpu - start) / 2))
  }

  private static func usage() -> (cpu: Double, interrupts: UInt64, idle: UInt64) {
    var info = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    var scale = mach_timebase_info_data_t()
    mach_timebase_info(&scale)
    let ms = Double(info.ri_user_time + info.ri_system_time) * Double(scale.numer) / Double(scale.denom) / 1_000_000
    return (ms, info.ri_interrupt_wkups, info.ri_pkg_idle_wkups)
  }

  private static func ms(_ seconds: Double) -> Int { Int((base + seconds) * 1000) }
  private static func status(_ word: String, _ i: Int) -> String {
    #"{"app":"\#(agents[i].name == "codex" ? "codex" : "claude-code")","state":"\#(word)"}"#
  }
  private static func event(_ seq: Int, _ i: Int, _ word: String) -> String {
    #"{"jsonrpc":"2.0","method":"event","params":{"seq":\#(seq),"type":"status","terminal":"t\#(i)","data":{"status":\#(status(word, i)),"status_ms":\#(ms(Double(seq)))}}}"# + "\n"
  }

  /// A made-up core that greets each reader with the 14 agents.
  private final class Core: @unchecked Sendable {
    private let listener: Int32
    private let lock = NSLock()
    private var peer: Int32 = -1
    private let greeting: String

    @MainActor init(_ path: String) {
      let terminals: [String] = agents.indices.map { (i: Int) -> String in
        #"{"address":"t\#(i)","state":"live","pid":\#(agents[i].id.pid),"foreground":{"pid":\#(agents[i].id.pid),"cwd":"/work/alpha"},"status":\#(status("working", i)),"status_ms":\#(ms(50)),"finished_ms":null}"#
      }
      greeting = #"{"jsonrpc":"2.0","id":2,"result":{"seq":10,"terminals":[\#(terminals.joined(separator: ","))]}}"# + "\n"
      unlink(path)
      listener = socket(AF_UNIX, SOCK_STREAM, 0)
      var addr = sockaddr_un()
      addr.sun_family = sa_family_t(AF_UNIX)
      withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.utf8) }
      let bound = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
      }
      precondition(bound == 0 && listen(listener, 8) == 0, "stand-in socket: errno \(errno)")
      Thread.detachNewThread { [self] in
        while true {
          let fd = accept(listener, nil, nil)
          guard fd >= 0 else { return }
          var on: Int32 = 1
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
          lock.withLock { peer = fd }
          send(greeting)
        }
      }
    }

    func send(_ text: String) {
      let bytes = Array(text.utf8), fd = lock.withLock { peer }
      _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }
  }
}
