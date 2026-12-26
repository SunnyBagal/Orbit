import AppKit
import Darwin
import IOSurface

/// The dust of the Agents charts needs megabytes for a few seconds. They have to be gone with it: what malloc gets back in large pieces
/// it keeps, and Orbit would stay as big as in that moment. Sizes only, every number is made up.
@main @MainActor
enum AgentDustMemoryAppProbe {
  private final class Live: AgentLiveSource {
    var requests: [AgentRequest] = [], usage: [AgentUsageDay] = [], limits: [AgentLimit] = [], hours: [AgentUsageHour] = []
    var updated: Date? = Date()
    func answer(_ id: UUID, _ answer: AgentRequest.Answer) -> Bool { false }
  }
  static var passed = 0, missed = 0
  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { missed += 1; print("MISS " + what) }
  }
  /// Megabytes in use or compressed that carry one of these tags of the system.
  static func held(_ tags: Set<Int32>) -> Double {
    var sum = 0.0, at: mach_vm_address_t = 0, depth: natural_t = 0
    while true {
      var size: mach_vm_size_t = 0, info = vm_region_submap_info_64()
      var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_64>.size / MemoryLayout<natural_t>.size)
      let result = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: Int32.self, capacity: Int(count)) { mach_vm_region_recurse(mach_task_self_, &at, &size, &depth, $0, &count) }
      }
      if result != KERN_SUCCESS { return sum }
      if info.is_submap != 0 { depth += 1; continue }
      if tags.contains(Int32(info.user_tag)) { sum += Double(info.pages_dirtied + info.pages_swapped_out) * Double(getpagesize()) / 1_048_576 }
      at += size
    }
  }
  static let large: Set<Int32> = [VM_MEMORY_MALLOC_LARGE, VM_MEMORY_MALLOC_LARGE_REUSABLE, VM_MEMORY_MALLOC_LARGE_REUSED, VM_MEMORY_MALLOC_HUGE]
  static func run(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

  /// How the system knows a picture of the dust. A number alone isn't enough: a new surface may get the one of a surface that is gone.
  struct Sheet: Hashable { var id: IOSurfaceID, width: Int, height: Int }
  /// Nil when the layer shows no shared surface.
  static func sheet(_ pages: AgentPages) -> Sheet? {
    guard let view = pages.subviews.first(where: { $0 is AgentDustView }), let sheet = view.layer?.contents as? IOSurface else { return nil }
    return Sheet(id: IOSurfaceGetID(sheet), width: sheet.width, height: sheet.height)
  }
  /// The colours the surface says it has.
  static func colors(_ pages: AgentPages) -> CFString? {
    guard let view = pages.subviews.first(where: { $0 is AgentDustView }), let sheet = view.layer?.contents as? IOSurface,
          let said = IOSurfaceCopyValue(sheet, kIOSurfaceColorSpace) else { return nil }
    return CGColorSpace(propertyListPlist: said)?.name
  }
  static func there(_ ids: Set<Sheet>) -> Int { autoreleasepool { ids.count { s in IOSurfaceLookup(s.id).map { IOSurfaceGetWidth($0) == s.width && IOSurfaceGetHeight($0) == s.height } == true } } }
  /// Shows a few moments of the dust and says which surfaces took part.
  static func fly(_ pages: AgentPages, _ times: [Double]) -> Set<Sheet> {
    var ids: Set<Sheet> = []
    for time in times {
      autoreleasepool {
        pages.pose(time)
        if let id = sheet(pages) { ids.insert(id) }
        CATransaction.flush()
      }
      run(0.05)
    }
    return ids
  }
  static func gone(_ ids: Set<Sheet>, _ what: String) {
    let end = Date(timeIntervalSinceNow: 3)
    while there(ids) > 0, Date() < end { run(0.1) }
    check(there(ids) == 0, "\(what): \(there(ids)) of \(ids.count) surfaces are still there")
  }
  /// The page closes, or gets another size, in the middle of the flight.
  static func breaks(_ panel: NSWindow) {
    for tab in [0, 2, 3] {
      AgentPages.forgetFlown()
      var first: Set<Sheet> = [], second: Set<Sheet> = []
      autoreleasepool {
        let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
        panel.contentView?.addSubview(page)
        autoreleasepool {
          page.show(agents: true)
          page.layoutSubtreeIfNeeded()
          page.tabs.buttons[tab].run?()
          page.layoutSubtreeIfNeeded()
          page.board.freeze()
        }
        first = fly(page.board, [1.0, 1.4, 1.8, 2.2])
        check(!first.isEmpty && there(first) > 0, "page \(tab): the dust is on a shared surface")
        check(colors(page.board) == CGColorSpace.sRGB, "page \(tab): and it says that its colours are sRGB, like the chart's")
        check(first.count <= 3, "page \(tab): they take turns, not \(first.count)")
        autoreleasepool {
          page.setFrameSize(NSSize(width: 860, height: 580))
          page.layoutSubtreeIfNeeded()
          page.board.freeze()
        }
        let time = page.board.week?.time ?? 0
        check(time > 2 && time < 2.5, "page \(tab): with another size the dust flies on, at \(time)")
        second = fly(page.board, [2.4, 2.6, 2.8])
        check(!second.isEmpty && Set(second.map(\.width)).isDisjoint(with: first.map(\.width)), "page \(tab): on surfaces of the new size")
        print("INFO page \(tab): \(first.map { "\($0.id): \($0.width) x \($0.height)" }.sorted()), then \(second.map { "\($0.id): \($0.width) x \($0.height)" }.sorted())")
        gone(first, "page \(tab), another size in flight")
        check(there(second) > 0, "page \(tab): the new ones are there until it closes")
        page.stop()
        page.removeFromSuperview()
      }
      CATransaction.flush()
      gone(second, "page \(tab), closed in flight")
    }
  }

  static func main() throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    LibraryWindow.benchOffscreen = true
    AgentMotionView.reduceMotion = { false }
    AgentMotionView.isSeen = { _ in true }
    let hub = OrbitWorkspace(discovery: AgentDiscovery(prepare: { _ in { AgentSnapshot() } }), adapters: { _ in [] }, usage: nil), live = Live()
    hub.connect(defaults: UserDefaults(suiteName: "orbit-agent-dust-memory-" + UUID().uuidString)!)
    let hour = Calendar.current.dateInterval(of: .hour, for: Date())!.start
    live.hours = (0..<(29 * 24)).map { AgentUsageHour(hour: hour.addingTimeInterval(Double(-$0) * 3600), tokens: 1_000 + ($0 * 7919) % 900_000) }
    hub.live = live
    OrbitWorkspace.shared = hub
    let panel = OrbitPanel.shellWindow(frame: NSRect(x: -30000, y: -30000, width: 900, height: 620))
    panel.orderFrontRegardless() // under the guard, out of sight
    run(0.5)
    let before = held(large)
    for round in 1...2 {
      autoreleasepool {
        AgentPages.forgetFlown()
        let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 900, height: 620))
        panel.contentView?.addSubview(page)
        page.show(agents: true)
        page.layoutSubtreeIfNeeded()
        // From page to page, so that the chart before is blown away as well.
        for tab in [0, 2, 3] {
          autoreleasepool {
            page.tabs.buttons[tab].run?()
            page.layoutSubtreeIfNeeded()
            page.board.freeze()
          }
          check(page.board.week?.time == 0, "round \(round), page \(tab): its dust flies")
          for time in stride(from: 0.2, to: AgentDust.end, by: 0.4) {
            autoreleasepool { page.board.pose(time); CATransaction.flush() }
            run(0.02)
          }
        }
        page.stop()
        page.removeFromSuperview()
      }
      CATransaction.flush()
      run(2)
      let left = held(large) - before
      print(String(format: "INFO round %d: %.1f MB of large blocks stay", round, left))
      check(left < 4, String(format: "round %d: the dust leaves no large blocks behind, not %.1f MB", round, left))
    }
    breaks(panel)
    print("CHECKS \(passed) passed, \(missed) missed")
    guard missed == 0 else { exit(1) }
    print("PASS the dust gives its memory back")
  }
}
