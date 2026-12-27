import AppKit
import ClipCore
import ClipCoreTestSupport
import Darwin

/// What the System page costs with the live readings: closed before, three openings, and 90 s after closing.
/// The Watch page is opened first, because the first page of any kind brings the notch's windows and fonts.
/// Instructions stand beside the time: a busy Mac makes the same work slower, but not more.
/// One fresh process a run; run it three times and take the medians. Figures only, never a name or path.
@main @MainActor
enum SystemCostAppProbe {
  struct Failure: Error { let reason: String }
  struct Usage { var wakes = 0.0, ms = 0.0, main = 0.0, instructions = 0.0, mb = 0.0 }

  static func usage() -> Usage {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    var base = mach_timebase_info_data_t()
    mach_timebase_info(&base)
    return Usage(wakes: Double(info.ri_interrupt_wkups + info.ri_pkg_idle_wkups),
                 ms: Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom) / 1e6,
                 main: Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6,
                 instructions: Double(info.ri_instructions) / 1e6, mb: Double(info.ri_phys_footprint) / 1_048_576)
  }

  static func wait(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  /// Per second, but for the footprint, which is the one at the end.
  @discardableResult
  static func measure(_ label: String, _ seconds: Double) -> Usage {
    let a = usage()
    wait(seconds)
    let b = usage()
    let u = Usage(wakes: (b.wakes - a.wakes) / seconds, ms: (b.ms - a.ms) / seconds, main: (b.main - a.main) / seconds,
                  instructions: (b.instructions - a.instructions) / seconds, mb: b.mb)
    print(String(format: "COST %-12@ cpu=%.3f%% (main thread %.3f%%) instructions=%.1fM/s wakes=%.2f/s footprint=%.2fMB",
                 label as NSString, u.ms / 10, u.main / 10, u.instructions, u.wakes, u.mb))
    return u
  }

  static func main() throws {
    try requireOrbitGuard()
    setlinebuf(stdout)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "OrbitSystemCost." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("system-cost-probe"))
    OrbitWorkspace.shared.connect(defaults: defaults)
    OrbitWorkspace.shared.showsSystemPage = true
    let notch = WorkspaceNotch()
    let geometry = NotchGeometry(screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900), menuBarHeight: 32, notchWidth: 200)
    /// Until the page has drawn itself.
    func open(_ page: WorkspaceNotch.Destination) -> Double {
      let start = ContinuousClock.now
      _ = notch.showDestination(page, in: geometry, store: store)
      notch.surface?.displayIfNeeded()
      CATransaction.flush()
      return (ContinuousClock.now - start) / .milliseconds(1)
    }

    weak var lastWatch: NSView?
    let watch = autoreleasepool {
      let time = open(.tool(.activity))
      lastWatch = notch.page
      wait(2)
      measure("open-watch", 8)
      notch.hide()
      return time
    }
    wait(2)
    let before = measure("closed", 8)

    var shows: [Double] = [], opens: [Usage] = []
    weak var last: NSView?
    for round in 1...3 {
      autoreleasepool {
        shows.append(open(.system))
        last = notch.page
        wait(2)
        opens.append(measure("open-\(round)", 12))
        notch.hide()
      }
    }
    wait(1)
    print("KEPT after closing: Watch \(lastWatch != nil), System \(last != nil)")
    wait(89)
    let after = usage()
    func middle(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
    print(String(format: "RESULT cpu=%.3f%% footprint=%+.2fMB wakes=%+.2f/s after90s=%+.2fMB show=%.0fms (watch, first of all: %.0fms) load=%.1f",
                 middle(opens.map(\.ms)) / 10, middle(opens.map(\.mb)) - before.mb, middle(opens.map(\.wakes)) - before.wakes,
                 after.mb - before.mb, shows[0], watch, { var l = [0.0, 0, 0]; getloadavg(&l, 3); return l[0] }()))
    if last != nil { throw Failure(reason: "a closed System page is still in memory") }
    print("PASS SystemCostAppProbe measured")
  }
}
