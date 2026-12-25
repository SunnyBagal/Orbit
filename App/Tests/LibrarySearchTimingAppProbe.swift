import AppKit
import ClipCore
import ClipCoreTestSupport

/// Synthetic edit to feed layout, not a measurement of display presentation.
@main
@MainActor
enum LibrarySearchTimingAppProbe {
  static func main() async {
    #if DEBUG
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await measure()
    } catch {
      // Keep even unexpected database errors and input values out of the log.
      print("FAIL Library search timing fixture or result check")
      exit(1)
    }
    #else
    print("FAIL Library search timing requires a debug probe host")
    exit(1)
    #endif
  }

  #if DEBUG
  enum Failure: Error { case setup, timeout, unexpectedPage, stale }

  static func waitFor(_ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !ready() {
      guard ContinuousClock.now < deadline else { throw Failure.timeout }
      try await Task.sleep(for: .milliseconds(2))
    }
  }

  static func report(_ label: String, _ samples: [Duration]) {
    let sorted = samples.sorted()
    func ms(_ percentile: Int) -> Double {
      let d = sorted[(sorted.count * percentile + 99) / 100 - 1].components
      return Double(d.seconds) * 1_000 + Double(d.attoseconds) / 1e15
    }
    print("LibrarySearch \(label) count=\(samples.count) p50_ms=\(ms(50)) p95_ms=\(ms(95))")
  }

  static func measure() async throws {
    let directory = try makeTemporaryStoreDirectory("library-search-timing")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try ClipStore(directory: directory.appendingPathComponent("store"))
    let suite = "orbit-library-search-timing-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure.setup }
    defer { defaults.removePersistentDomain(forName: suite) }

    for index in 0..<240 {
      let value = "\(index.isMultiple(of: 2) ? "alpha" : "beta") item \(index)"
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text(value))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.synthetic",
                                now: Date(timeIntervalSince1970: 1_765_300_000 + Double(index))))
    }
    try await store.drainBackgroundWork()

    let controller = LibraryWindow()
    controller.show(store: store, settings: AppSettings(defaults: defaults),
                    onCopy: { _, _, done in done(Paster.Outcome(result: .copiedOnly)) },
                    onStoreMutated: {})
    defer { controller.close() }
    guard let model = controller.activeModel, let window = controller.activeWindow else { throw Failure.setup }
    try await waitFor { model.stats != nil && model.items.count == 50 && !model.isLoadingPage }

    let queries = ["b", "al", "beta", "item 12", "absent", ""]
    let pages = try queries.map {
      try store.libraryPage(filter: LibraryFilter(query: $0), after: nil, limit: 50).items.map(\.id)
    }
    guard pages[4].isEmpty, pages[5].count == 50, pages[0] != pages[1] else { throw Failure.setup }

    var dispatchTimes: [ContinuousClock.Instant] = []
    var feedTimes: [ContinuousClock.Instant] = []
    let previous = model.onChange
    model.onSearchDispatchForProbe = { dispatchTimes.append(.now) }
    model.onChange = { [weak window] change in
      previous?(change)
      if case .feed = change {
        window?.contentView?.layoutSubtreeIfNeeded()
        feedTimes.append(.now)
      }
    }
    defer {
      model.onChange = previous
      model.onSearchDispatchForProbe = nil
    }

    var waits: [Duration] = [], fetches: [Duration] = [], totals: [Duration] = []
    for index in 0..<102 {
      let slot = index % queries.count
      let start = ContinuousClock.now
      model.updateQuery(queries[slot])
      try await waitFor { feedTimes.count > index }
      guard dispatchTimes.count == index + 1, feedTimes.count == index + 1,
            dispatchTimes[index] >= start, feedTimes[index] >= dispatchTimes[index],
            model.items.map(\.id) == pages[slot] else { throw Failure.unexpectedPage }
      waits.append(start.duration(to: dispatchTimes[index]))
      fetches.append(dispatchTimes[index].duration(to: feedTimes[index]))
      totals.append(start.duration(to: feedTimes[index]))
    }

    // A burst in one turn should dispatch only the final edit.
    for value in ["a", "al", "alpha", "beta"] { model.updateQuery(value) }
    try await waitFor { feedTimes.count > totals.count }
    guard dispatchTimes.count == totals.count + 1, feedTimes.count == dispatchTimes.count,
          model.items.map(\.id) == pages[2] else { throw Failure.stale }
    report("input_to_dispatch", waits)
    report("dispatch_to_layout", fetches)
    report("input_to_layout", totals)
    print("PASS Library search result order and burst coalescing")
  }
  #endif
}
