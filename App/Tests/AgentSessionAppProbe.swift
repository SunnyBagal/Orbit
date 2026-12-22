import AppKit
import Darwin

/// Joining rules for the agent record. Synthetic IDs, names and dates only.
@main
@MainActor
enum AgentSessionAppProbe {
  private static var passed = 0
  private static var failed: [String] = []

  /// Every case runs even after a miss, so a bug put back shows each check that catches it.
  private static func check(_ name: String, _ ok: Bool) {
    if ok { passed += 1 } else { failed.append(name); print("MISS " + name) }
  }

  static func main() throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    verifyScan()
    verifyJoining()
    verifyEnds()
    verifySources()
    verifyLimits()
    verifySize()
    print("CHECKS \(passed) passed, \(failed.count) missed")
    guard failed.isEmpty else { exit(1) }
    print("PASS Agent session joining, ends, sources, limits and size")
  }

  // MARK: Fixtures

  private static func time(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

  /// A process born at `birth` seconds.
  private static func process(_ pid: Int32, _ birth: UInt64 = 10) -> AgentProcess.ID {
    .init(pid: pid, birth: birth * 1_000_000)
  }

  private static func scan(_ ids: [AgentProcess.ID], agent: String = "Claude", project: String? = nil,
                           ended: [AgentProcess.ID: Date] = [:]) -> AgentSnapshot {
    var snapshot = AgentSnapshot(sessions: ids.map { .init(id: $0, agent: agent, host: nil, project: project) })
    snapshot.ended = ended
    return snapshot
  }

  private static func key(_ digest: String) -> NativeKey { NativeKey(provider: "Claude", digest: digest) }

  private static func report(_ digest: String?, _ process: AgentProcess.ID? = nil, _ state: AgentSession.State = .working,
                             at seconds: Double, from source: AgentSource = .herdr, provider: String = "Claude",
                             shared: Bool = false) -> AgentReport {
    AgentReport(provider: provider, key: digest.map { NativeKey(provider: provider, digest: $0) }, process: process,
                sharedProcess: shared, state: Fact(value: state, source: source, at: time(seconds)))
  }

  private static func live(_ store: AgentStore) -> [AgentSession] { store.sessions.filter { $0.ended == nil } }
  private static func over(_ store: AgentStore) -> [AgentSession] { store.sessions.filter { $0.ended != nil } }

  // MARK: Cases

  private static func verifyScan() {
    var store = AgentStore()
    check("scan starts rows", store.apply(scan([process(1), process(2, 12)]), projects: true, at: time(20)) == .rows)
    let ids = store.sessions.map(\.id)
    check("scan facts", store.sessions.first.map {
      $0.state == Fact(value: .running, source: .scan, at: time(20)) && $0.started.value == time(10) &&
        !$0.started.estimated && $0.key == nil && $0.model == nil && $0.children == nil
    } == true)
    check("same scan twice is none", ids.count == 2 && store.apply(scan([process(1), process(2, 12)]), projects: true, at: time(20)) == .none &&
      store.apply(scan([process(1), process(2, 12)]), projects: true, at: time(25)) == .none)
    check("order in the scan moves no row", store.apply(scan([process(3), process(2, 12), process(1)]), projects: true, at: time(30)) == .rows &&
      Array(store.sessions.map(\.id).prefix(2)) == ids && store.sessions.count == 3)
    // One exit was seen, the other wasn't.
    check("exits", store.apply(scan([process(3)], ended: [process(1): time(33)]), projects: true, at: time(40)) == .rows)
    let ended = over(store)
    check("seen exit is exact", ended.first { $0.process == process(1) }?.ended == Fact(value: time(33), source: .scan, at: time(33)))
    check("missed exit is estimated", ended.first { $0.process == process(2, 12) }?.ended ==
      Fact(value: time(40), source: .scan, at: time(40), estimated: true))
    check("live first, then newest end", store.sessions.map(\.process) == [process(3), process(2, 12), process(1)])
    check("a stale scan can't undo a seen exit", store.apply(scan([process(1), process(3)]), projects: true, at: time(41)) == .none &&
      store.sessions.count == 3)

    // Same number, new start time. Then the same process as another agent.
    store = AgentStore()
    _ = store.apply(scan([process(1)]), projects: true, at: time(20))
    let first = store.sessions.first?.id
    _ = store.apply(scan([process(1, 25)]), projects: true, at: time(30))
    check("reused process ID is a new row", store.sessions.count == 2 && live(store).first?.process == process(1, 25) &&
      over(store).first?.id == first && live(store).first?.id != first)
    _ = store.apply(scan([process(1, 25)], agent: "Codex"), projects: true, at: time(40))
    check("another provider on one process is a new row", store.sessions.count == 3 && live(store).map(\.provider) == ["Codex"])

    store = AgentStore()
    _ = store.apply(scan([process(1), process(2)], project: "Leaf"), projects: true, at: time(20))
    check("folder is an estimate", store.sessions.first?.project == Fact(value: "Leaf", source: .scan, at: time(20), estimated: true))
    _ = store.apply(scan([process(1)], project: "Leaf"), projects: true, at: time(30))
    check("no scanned folder when off", store.apply(scan([process(1)], project: "Leaf"), projects: false, at: time(40)) == .detail &&
      store.sessions.count == 2 && store.sessions.allSatisfy { $0.project == nil })
  }

  private static func verifyJoining() {
    // Rule 2, then rule 1.
    var store = AgentStore()
    _ = store.apply(scan([process(1)]), projects: true, at: time(20))
    let row = store.sessions.first?.id
    check("upgrade is a detail", store.apply([report("a", process(1), at: 21)], at: time(21)) == .detail)
    check("upgrade keeps the UUID", row != nil && store.sessions.map(\.id) == [row] && store.sessions.first?.key == key("a"))
    check("same key is the same row", store.apply([report("a", nil, .waiting, at: 22)], at: time(22)) == .rows &&
      store.sessions.map(\.id) == [row] && store.sessions.first?.state.value == .waiting)
    check("same report twice is none", store.apply([report("a", nil, .waiting, at: 22)], at: time(22)) == .none &&
      store.apply([report("a", nil, .waiting, at: 23)], at: time(23)) == .none && store.sessions.count == 1)
    check("a scan keeps the joined row", store.apply(scan([process(1)]), projects: true, at: time(24)) == .none &&
      store.sessions.map(\.id) == [row] && store.sessions.first?.state.value == .waiting)

    // Rule 3: a new session in the same process.
    check("new key on one process", store.apply([report("b", process(1), at: 30)], at: time(31)) == .rows)
    check("it ends one row and starts one", over(store).map(\.id) == [row] && over(store).first?.ended?.value == time(30) &&
      live(store).map(\.key) == [key("b")] && live(store).first?.id != row)
    check("a late report can't switch back", store.apply([report("a", process(1), at: 29)], at: time(32)) == .none &&
      store.apply([report("c", process(1), at: 28)], at: time(32)) == .none && live(store).map(\.key) == [key("b")])
    check("a real return to the first session is a new row", store.apply([report("a", process(1), at: 40)], at: time(40)) == .rows &&
      live(store).map(\.key) == [key("a")] && live(store).first?.id != row && store.sessions.count == 3)

    // Same process number with a new start time, by report.
    store = AgentStore()
    _ = store.apply(scan([process(1)]), projects: true, at: time(20))
    _ = store.apply([report("a", process(1), at: 21)], at: time(21))
    check("report for a reused process ID", store.apply([report("a", process(1, 25), at: 26)], at: time(26)) == .rows &&
      store.sessions.count == 2 && live(store).first?.process == process(1, 25) && over(store).first?.process == process(1))
    check("report from the earlier process", store.apply([report("a", process(1), at: 27)], at: time(27)) == .none)

    // A shared server.
    store = AgentStore()
    _ = store.apply(scan([process(1)], agent: "Codex"), projects: true, at: time(20))
    _ = store.apply([report("a", process(1), at: 21, provider: "Codex", shared: true),
                     report("b", process(1), at: 21, provider: "Codex", shared: true)], at: time(21))
    check("sharedProcess never joins a scanned row", live(store).count == 3 && live(store).first?.key == nil &&
      live(store).first?.state.value == .running && live(store).filter { $0.process != nil }.count == 1)

    // T3 Code knows "a" without a process, Herdr has "b" on process 1, then Herdr says "a" is there too.
    store = AgentStore()
    _ = store.apply(scan([process(1)]), projects: true, at: time(20))
    _ = store.apply([report("a", at: 21, from: .t3code), report("b", process(1), at: 21)], at: time(21))
    _ = store.apply([report("a", process(1), at: 22)], at: time(22))
    let pair = live(store).map(\.id)
    check("two live rows with one process stay two", pair.count == 2 && live(store).allSatisfy { $0.process == process(1) })
    check("a report without a key picks neither", pair.count == 2 && store.apply([report(nil, process(1), .waiting, at: 23)], at: time(23)) == .none)
    check("a third key joins neither", store.apply([report("c", process(1), at: 24)], at: time(24)) == .rows &&
      live(store).count == 3 && Array(live(store).map(\.id).prefix(2)) == pair)

    // Nothing but folder, title and start time in common.
    store = AgentStore()
    _ = store.apply(scan([process(1)], project: "Leaf"), projects: true, at: time(20))
    var twin = report("a", at: 21)
    twin.project = Fact(value: "Leaf", source: .herdr, at: time(21))
    twin.started = Fact(value: time(10), source: .herdr, at: time(21))
    _ = store.apply([twin], at: time(21))
    check("equal folder and start time don't join", live(store).count == 2 && live(store).first?.key == nil)
    var other = twin
    other.key = key("b")
    _ = store.apply([other], at: time(21))
    check("equal reports with two keys don't join", live(store).count == 3)
    check("nothing to recognise it by is no row", store.apply([report(nil, at: 22)], at: time(22)) == .none && live(store).count == 3)

    // Another provider's report on the same process.
    store = AgentStore()
    _ = store.apply(scan([process(1)]), projects: true, at: time(20))
    _ = store.apply([report("a", process(1), at: 21, provider: "Codex")], at: time(21))
    check("another provider doesn't join", live(store).map(\.provider) == ["Claude", "Codex"])

    // Subagents.
    store = AgentStore()
    _ = store.apply([report("a", process(1), at: 21)], at: time(21))
    var parent = report("a", process(1), at: 22)
    parent.children = Fact(value: 3, source: .herdr, at: time(22))
    check("a subagent count changes no row count", store.apply([parent], at: time(22)) == .detail &&
      store.sessions.count == 1 && store.sessions.first?.children?.value == 3)
  }

  private static func verifyEnds() {
    var store = AgentStore()
    _ = store.apply(scan([process(1)]), projects: true, at: time(20))
    _ = store.apply([report("a", process(1), at: 21)], at: time(21))
    _ = store.apply(scan([], ended: [process(1): time(25)]), projects: true, at: time(30))
    let ended = store.sessions
    var late = report("a", process(1), at: 24)
    check("a late report after an exit", ended.count == 1 && ended.first?.state.value == .ended &&
      store.apply([late], at: time(31)) == .none && store.sessions == ended)
    late.state = Fact(value: .waiting, source: .herdr, at: time(32))
    check("even one with a later time", ended.count == 1 && store.apply([late], at: time(32)) == .none && store.sessions == ended)
    late.key = nil
    let keyless = store.apply([late], at: time(32))
    late.key = key("a"); late.process = nil
    check("with only the process or only the key", ended.count == 1 && keyless == .none && store.apply([late], at: time(32)) == .none &&
      store.sessions == ended)
    check("the same key on a new process is a new row", store.apply([report("a", process(2, 40), at: 41)], at: time(41)) == .rows &&
      store.sessions.count == 2 && live(store).first?.process == process(2, 40) && over(store).map(\.id) == ended.map(\.id))
    _ = store.apply(scan([process(2, 40)]), projects: true, at: time(42))
    check("the scan finds that row", store.sessions.count == 2)
    check("a late report from the first process", store.apply([report("a", process(1), .waiting, at: 43)], at: time(43)) == .none)

    // Only a scan that has seen a row may end it.
    store = AgentStore()
    _ = store.apply([report("a", process(1), at: 21), report("b", at: 21, from: .t3code)], at: time(21))
    check("a scan can't end what it never saw", store.sessions.count == 2 && store.apply(scan([]), projects: true, at: time(22)) == .none &&
      live(store).count == 2)
    _ = store.apply(scan([process(1)]), projects: true, at: time(23))
    _ = store.apply(scan([]), projects: true, at: time(24))
    check("it ends the one it has seen", live(store).map(\.key) == [key("b")])
    check("silence isn't an end", store.apply([AgentReport](), at: time(99)) == .none && live(store).count == 1)
    var done = report("b", nil, .ended, at: 50, from: .t3code)
    check("a reported end", store.apply([done], at: time(51)) == .rows && live(store).isEmpty &&
      store.sessions.first?.ended == Fact(value: time(50), source: .t3code, at: time(50)))
    done.state = Fact(value: .working, source: .t3code, at: time(60))
    check("a session without a process stays ended", store.sessions.count == 2 && store.apply([done], at: time(60)) == .none)
    done.started = Fact(value: time(55), source: .t3code, at: time(60))
    check("until a later start is reported", store.apply([done], at: time(60)) == .rows && live(store).count == 1 && store.sessions.count == 3)
  }

  private static func verifySources() {
    var store = AgentStore()
    _ = store.apply(scan([process(1)], project: "Leaf"), projects: true, at: time(30))
    var exact = report("a", process(1), .yourTurn, at: 21)
    exact.project = Fact(value: "Exact", source: .herdr, at: time(21))
    check("your turn is a detail", store.apply([exact], at: time(31)) == .detail)
    check("an older report beats the scan's running", store.sessions.first?.state.value == .yourTurn)
    check("exact beats a newer estimate", store.sessions.first?.project?.value == "Exact")
    _ = store.apply(scan([process(1)], project: "Leaf"), projects: true, at: time(40))
    check("a newer scan takes neither back", store.sessions.first?.state.value == .yourTurn && store.sessions.first?.project?.value == "Exact")
    var guess = report("a", nil, .working, at: 50, from: .t3code)
    guess.state = Fact(value: .working, source: .t3code, at: time(50), estimated: true)
    _ = store.apply([guess], at: time(50))
    check("a newer estimate loses to exact", store.sessions.first?.state.value == .yourTurn)
    _ = store.apply([report("a", at: 60, from: .t3code)], at: time(60))
    check("the newer of two exact values wins", store.sessions.first?.state == Fact(value: .working, source: .t3code, at: time(60)))
    check("the older one doesn't", store.apply([report("a", nil, .waiting, at: 55)], at: time(61)) == .none &&
      store.sessions.first?.state.value == .working)
    check("waiting changes rows both ways", store.apply([report("a", nil, .waiting, at: 62)], at: time(62)) == .rows &&
      store.apply([report("a", nil, .working, at: 63)], at: time(63)) == .rows)
    var began = report("a", at: 64)
    began.started = Fact(value: time(15), source: .herdr, at: time(64))
    _ = store.apply([began], at: time(64))
    check("a session's own start stays", store.apply(scan([process(1)], project: "Leaf"), projects: true, at: time(70)) == .none &&
      store.sessions.first?.started.value == time(15))

    // One session from Herdr, T3 Code and the scan, whichever comes first.
    enum Step: CaseIterable { case scan, herdr, t3code }
    let orders: [[Step]] = Step.allCases.flatMap { a in Step.allCases.filter { $0 != a }.flatMap { b in
      Step.allCases.filter { $0 != a && $0 != b }.map { [a, b, $0] }
    } }
    func rows(_ order: [Step], herdr: AgentReport, t3code: AgentReport) -> (count: Int, again: AgentStore.Change) {
      var store = AgentStore()
      func round(_ now: Date) -> AgentStore.Change {
        var last = AgentStore.Change.none
        for step in order {
          let change = switch step {
          case .scan: store.apply(scan([process(1)]), projects: true, at: now)
          case .herdr: store.apply([herdr], at: now)
          case .t3code: store.apply([t3code], at: now)
          }
          if change != .none { last = change }
        }
        return last
      }
      _ = round(time(20))
      return (live(store).count, round(time(20)))
    }
    for order in orders {
      let name = order.map { "\($0)" }.joined(separator: ", ")
      let byKey = rows(order, herdr: report("a", process(1), at: 20), t3code: report("a", at: 20, from: .t3code))
      check("one row by key: " + name, byKey.count == 1 && byKey.again == .none)
      let byProcess = rows(order, herdr: report(nil, process(1), at: 20), t3code: report("a", process(1), at: 20, from: .t3code))
      check("one row by process: " + name, byProcess.count == 1 && byProcess.again == .none)
      let unlinked = rows(order, herdr: report(nil, process(1), at: 20), t3code: report("a", at: 20, from: .t3code))
      check("two rows with no link: " + name, unlinked.count == 2 && unlinked.again == .none)
    }
    // The scan's row survives when a report links it to one that T3 Code started.
    store = AgentStore()
    _ = store.apply([report("a", nil, .waiting, at: 19, from: .t3code)], at: time(19))
    _ = store.apply(scan([process(1)]), projects: true, at: time(20))
    let scanned = store.sessions.first { $0.process != nil }?.id
    let link = AgentReport(provider: "Claude", key: key("a"), process: process(1), model: Fact(value: "Model", source: .herdr, at: time(21)))
    check("a link folds two rows into the scan's", store.sessions.count == 2 && store.apply([link], at: time(21)) == .rows &&
      store.sessions.map(\.id) == [scanned] && store.sessions.first?.state.value == .waiting)
    _ = store.apply(scan([]), projects: true, at: time(22))
    check("and its exit ends it", store.sessions.count == 1 && live(store).isEmpty)
  }

  private static func verifyLimits() {
    var store = AgentStore()
    let all = (1...101).map { process(Int32($0)) }
    _ = store.apply(scan(all + [process(500)]), projects: true, at: time(20))
    let exits = Dictionary(uniqueKeysWithValues: all.map { ($0, time(100 + Double($0.pid))) })
    _ = store.apply(scan([process(500)], ended: exits), projects: true, at: time(300))
    check("101 ended rows keep the 100 newest", live(store).count == 1 && over(store).count == 100 &&
      over(store).first?.process == process(101) && over(store).last?.process == process(2))
  }

  private static func verifySize() {
    var store = AgentStore()
    let before = footprint()
    let ids = (1...200).map { process(Int32($0)) }
    _ = store.apply(scan(Array(ids), project: "Synthetic project folder name"), projects: true, at: time(20))
    _ = store.apply(ids.map { id in
      var full = report(String(format: "%064d", id.pid), id, at: 21)
      full.model = Fact(value: "Synthetic model \(id.pid) long", source: .herdr, at: time(21))
      full.version = Fact(value: "Synthetic version \(id.pid)", source: .herdr, at: time(21))
      full.project = Fact(value: "Synthetic project folder \(id.pid)", source: .herdr, at: time(21))
      full.turnStarted = Fact(value: time(21), source: .herdr, at: time(21))
      full.children = Fact(value: 2, source: .herdr, at: time(21))
      return full
    }, at: time(21))
    let after = footprint()
    let stride = MemoryLayout<AgentSession>.stride
    let grown = Int64(after) - Int64(before)
    print("SIZE stride=\(stride) records=\(store.sessions.count) inline=\(stride * store.sessions.count) " +
          "footprint-before=\(before) footprint-after=\(after) grown=\(grown)")
    check("200 records in 0.5 MB", store.sessions.count == 200 && before > 0 && grown <= 524_288)
  }

  private static func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
  }
}
