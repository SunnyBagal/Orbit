import AppKit
import ClipCore
import ClipCoreTestSupport
import Darwin

/// Measures CPU, wakeups and phys_footprint for the System notch page:
/// switched off, switched on but closed, open with the live readings, and after closing.
/// Figures only: no app name or path is printed.
@main @MainActor
enum SystemCostAppProbe {
  private static func usage() -> (wakes: UInt64, cpuMs: Double, footprintMB: Double) {
    var info = rusage_info_v4()
    withUnsafeMutablePointer(to: &info) { p in
      p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
      }
    }
    var base = mach_timebase_info_data_t()
    mach_timebase_info(&base)
    let ns = Double(info.ri_user_time + info.ri_system_time) * Double(base.numer) / Double(base.denom)
    return (
      info.ri_interrupt_wkups + info.ri_pkg_idle_wkups,
      ns / 1e6,
      Double(info.ri_phys_footprint) / (1024 * 1024)
    )
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true

    let suite = "OrbitSystemCost." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = try ClipStore(directory: makeTemporaryStoreDirectory("system-cost-probe"))
    let hub = OrbitWorkspace.shared
    hub.connect(defaults: defaults)
    let notch = WorkspaceNotch()
    defer { notch.hide() }
    let geometry = NotchGeometry(
      screenFrame: NSRect(x: -30000, y: -30000, width: 1440, height: 900),
      menuBarHeight: 32, notchWidth: 200
    )

    let windowSec = 12.0
    func measure(_ label: String, settle: Double = 2.0) -> (wakes: Double, cpuPct: Double, footprintMB: Double) {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: settle))
      let a = usage()
      RunLoop.main.run(until: Date(timeIntervalSinceNow: windowSec))
      let b = usage()
      let wakes = Double(b.wakes &- a.wakes) / windowSec
      let cpuPct = ((b.cpuMs - a.cpuMs) / (windowSec * 1000.0)) * 100.0
      print(String(format: "COST %-14@ wakes=%.2f/s cpu=%.3f%% footprint=%.2fMB",
                   label as NSString, wakes, cpuPct, b.footprintMB))
      return (wakes, cpuPct, b.footprintMB)
    }

    _ = measure("closed-off")
    hub.showsSystemPage = true
    let closed = measure("closed-on")
    var opens: [(wakes: Double, cpuPct: Double, footprintMB: Double)] = []
    for round in 1...3 {
      _ = notch.showDestination(.system, in: geometry, store: store)
      opens.append(measure("open-\(round)"))
      notch.hide()
    }
    let after = measure("after-close")
    let cpu = opens.map(\.cpuPct).sorted()[1]
    print(String(format: "RESULT open median cpu=%.3f%% of a core, footprint open +%.2f MB, after three openings +%.2f MB",
                 cpu, opens.map(\.footprintMB).sorted()[1] - closed.footprintMB, after.footprintMB - closed.footprintMB))

    print("PASS SystemCostAppProbe measured")
  }
}
