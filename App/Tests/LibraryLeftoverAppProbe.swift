import AppKit
import ClipCore
import ClipCoreTestSupport
import Darwin
import QuartzCore

/// Does the Library keep growing? Opens and closes it 3, 10, 30 and 60 times and prints what is
/// left after each step: the footprint, what malloc really uses, and how many of the Library's own
/// objects are still alive. A cache fills and then stays level; a leak adds the same every time.
/// Runs inside the app's own event loop. Without it nothing empties the main thread's autorelease
/// pool, and every text view alone then seems to leave 17 KiB behind.
/// Synthetic content only; prints sizes and counts, never content.
@main
@MainActor
enum LibraryLeftoverAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static let steps = [1, 3, 10, 30, 60]
  /// What one more opening may leave behind once the caches are full. Counted in blocks the app
  /// still holds: the footprint moves by megabytes with the allocator, and CoreGraphics' own
  /// picture cache (malloc's purgeable zone) fills in jumps.
  static let maxKiBPerOpening = 24.0

  static let views = NSHashTable<AnyObject>.weakObjects()
  static let owners = NSHashTable<AnyObject>.weakObjects()

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    // From a run loop block, so main-queue work still runs inside the event loop.
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
      MainActor.assumeIsolated { NSApp.run() }
    }
    do {
      while !NSApp.isRunning { try await Task.sleep(for: .milliseconds(10)) }
      try await measure()
    } catch {
      print("Library leftover probe failed: \(error)")
      exit(1)
    }
  }

  static func measure() async throws {
    let folder = try makeTemporaryStoreDirectory("library-leftover-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    try fill(store)
    try await store.drainBackgroundWork()

    let suite = "orbit-memory-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let library = LibraryWindow()

    try await settle()
    var results = [report(0)]
    var opened = 0
    for step in steps {
      while opened < step {
        library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {})
        library.activeWindow?.alphaValue = 0.02
        for _ in 0..<8 {
          library.activeWindow?.displayIfNeeded()
          try await Task.sleep(for: .milliseconds(50))
        }
        remember(library)
        library.close()
        opened += 1
      }
      try await settle()
      results.append(report(opened))
    }

    let (level, last) = (results[results.count - 3], results[results.count - 1])
    let perOpening = (last.ownMiB - level.ownMiB) * 1_024 / Double(last.openings - level.openings)
    print(String(format: "GROWTH openings %d to %d: %+.1f KiB in use per opening, footprint %+.2f MiB",
                 level.openings, last.openings, perOpening, last.footprintMiB - level.footprintMiB))
    try require(owners.allObjects.isEmpty, "\(owners.allObjects.count) windows, controllers or models outlived the Library")
    try require(views.allObjects.isEmpty, "\(views.allObjects.count) views outlived the Library")
    try require(perOpening <= maxKiBPerOpening,
                String(format: "Each opening leaves %.1f KiB (limit %.0f KiB)", perOpening, maxKiBPerOpening))
    print("Library leftover: sixty openings stay level passed.")
  }

  /// The same made-up clips as MemoryRetentionAppProbe: 300 texts and 40 pictures from five apps.
  static func fill(_ store: ClipStore) throws {
    let apps = ["com.apple.finder", "com.apple.Safari", "com.apple.TextEdit", "com.apple.Terminal", "com.apple.Notes"]
    for index in 1...300 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.plainText,
                                                .text("Synthetic row \(index) " + String(repeating: "words ", count: index % 40)))]),
        context: CaptureContext(frontmostAppBundleID: apps[index % apps.count],
                                now: Date(timeIntervalSince1970: Double(index))))
    }
    for index in 1...40 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: 1_000 + index,
                          [(PasteboardTypes.png, .bytes(Synthetic.image(width: 1600, height: 1000, format: .png,
                                                                        seed: UInt64(index))))]),
        context: CaptureContext(frontmostAppBundleID: apps[index % apps.count],
                                now: Date(timeIntervalSince1970: 5_000 + Double(index))))
    }
  }

  static func remember(_ library: LibraryWindow) {
    for object in [library.activeWindow, library.activeWindow?.contentViewController, library.activeModel] as [AnyObject?] {
      if let object { owners.add(object) }
    }
    var queue = [library.activeWindow?.contentView].compactMap { $0 }
    while let view = queue.popLast() {
      views.add(view)
      queue += view.subviews
    }
  }

  struct Leftover {
    var openings: Int
    var footprintMiB: Double
    var ownMiB: Double
  }

  static func report(_ openings: Int) -> Leftover {
    var used = 0, held = 0, blocks = 0, pictures = 0
    var zones: UnsafeMutablePointer<vm_address_t>?
    var count: UInt32 = 0
    malloc_get_all_zones(mach_task_self_, nil, &zones, &count)
    for index in 0..<Int(count) {
      guard let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(zones![index])) else { continue }
      var statistics = malloc_statistics_t()
      malloc_zone_statistics(zone, &statistics)
      used += statistics.size_in_use
      held += statistics.size_allocated
      blocks += Int(statistics.blocks_in_use)
      if let name = malloc_get_zone_name(zone), String(cString: name).contains("Purgeable") {
        pictures += statistics.size_in_use
      }
    }
    let info = vmInfo()
    func mib(_ bytes: some BinaryInteger) -> Double { Double(bytes) / 1_048_576 }
    print(String(format: "STEP opens %2d footprint %.2f used %.2f held %.2f blocks %d picture-cache %.2f",
                 openings, mib(info.phys_footprint), mib(used), mib(held), blocks, mib(pictures))
      + String(format: " internal %.2f compressed %.2f reusable %.2f purgeable-kept %.2f purgeable-free %.2f",
               mib(info.internal), mib(info.compressed), mib(info.reusable),
               mib(info.ledger_purgeable_nonvolatile), mib(info.ledger_purgeable_volatile))
      + " alive owners \(owners.allObjects.count) views \(views.allObjects.count)")
    return Leftover(openings: openings, footprintMiB: mib(info.phys_footprint), ownMiB: mib(used - pictures))
  }

  static func vmInfo() -> task_vm_info_data_t {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return info
  }

  /// Ends one turn of the event loop, which is when AppKit empties its autorelease pool.
  static func turn() {
    guard let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) else { return }
    NSApp.postEvent(event, atStart: false)
  }

  /// As in MemoryRetentionAppProbe: pumps the run loop until the footprint is still for 1.2 s.
  static func settle() async throws {
    CATransaction.flush()
    var previous = vmInfo().phys_footprint
    var stable = 0
    for step in 0..<24 {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.05, false) }
      turn()
      malloc_zone_pressure_relief(nil, 0)
      try await Task.sleep(for: .milliseconds(200))
      let current = vmInfo().phys_footprint
      stable = step >= 10 && max(current, previous) - min(current, previous) < 512 * 1024 ? stable + 1 : 0
      if stable >= 6 { break }
      previous = current
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }
}
