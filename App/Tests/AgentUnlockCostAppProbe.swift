import AppKit
import os

/// What a lock and the return from it cost: processor time, instructions and wakes, behind the lock, just after it and at rest again.
/// Four made-up sources that call as a request does, four times a second. The numbers are for comparing two builds of Orbit.
@main @MainActor
enum AgentUnlockCostAppProbe {
  struct Cost {
    var cpu = 0.0, instructions = 0.0, wakes = 0.0
    static var now: Cost {
      var info = rusage_info_v4()
      withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
      }
      var base = mach_timebase_info_data_t()
      mach_timebase_info(&base)
      return Cost(cpu: Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e6,
                  instructions: Double(info.ri_instructions) / 1e6, wakes: Double(info.ri_pkg_idle_wkups + info.ri_interrupt_wkups))
    }
    static func - (a: Cost, b: Cost) -> Cost { Cost(cpu: a.cpu - b.cpu, instructions: a.instructions - b.instructions, wakes: a.wakes - b.wakes) }
  }

  actor Source: AgentNewsAdapter {
    nonisolated let source: AgentSource, provider: String
    nonisolated let calls = OSAllocatedUnfairLock(initialState: 0)
    private let key: NativeKey
    private var isNew = true
    init(_ source: AgentSource, _ provider: String) { (self.source, self.provider, key) = (source, provider, NativeKey(provider: provider, digest: provider)) }
    func snapshot() async -> [AgentReport]? { nil }
    func changes() async -> [AgentReport] {
      calls.withLock { $0 += 1 }
      defer { isNew = false }
      return isNew ? [AgentReport(provider: provider, key: key, state: Fact(value: .working, source: source, at: Date()), started: Fact(value: Date(), source: source, at: Date()))] : []
    }
    func news() async -> AgentNews? { nil }
    nonisolated func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
    func close() async {}
  }

  static func pass(_ seconds: TimeInterval) async { try? await Task.sleep(for: .seconds(seconds)) }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let all = [Source(.claude, "Claude"), Source(.codex, "Codex"), Source(.herdr, "Gemini"), Source(.t3code, "Cursor")]
    let locked = OSAllocatedUnfairLock(initialState: false)
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { nil } }), adapters: { _ in all }, usage: nil)
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-unlock-cost-" + UUID().uuidString)!)
    hub.startDiscovery(pageOpen: { false }, paused: { locked.withLock { $0 } })
    for _ in 0..<4 { hub.pollDiscovery(idle: false); await pass(0.2) }

    func measure(_ name: String, _ body: () async -> Void) async {
      let before = Cost.now, calls = all.reduce(0) { $0 + $1.calls.withLock { $0 } }
      await body()
      let cost = Cost.now - before
      print(String(format: "COST %@: %.2f ms, %.2f M instructions, %.0f wakes, %d calls", name, cost.cpu, cost.instructions, cost.wakes,
                   all.reduce(0) { $0 + $1.calls.withLock { $0 } } - calls))
    }
    for round in 1...3 {
      locked.withLock { $0 = true }
      await measure("\(round) locked 5 s, 80 calls dropped") {
        for _ in 0..<20 {
          for one in all { Task.detached { await hub.ask(only: one.source) } }
          await pass(0.25)
        }
      }
      locked.withLock { $0 = false }
      await measure("\(round) the return and 1 s") { hub.resumeDiscovery(); await pass(1) }
      await measure("\(round) at rest after it, 5 s of checks") { for _ in 0..<10 { hub.pollDiscovery(idle: false); await pass(0.5) } }
    }
    await measure("200 returns, 10 ms apart") {
      for _ in 0..<200 {
        locked.withLock { $0 = true }
        locked.withLock { $0 = false }
        hub.resumeDiscovery()
        await pass(0.01)
      }
    }
    hub.stopDiscovery()
    print("PASS measured")
  }
}
