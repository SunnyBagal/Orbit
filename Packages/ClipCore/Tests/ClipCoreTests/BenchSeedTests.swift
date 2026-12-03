import ClipCore
import ClipCoreTestSupport
import CryptoKit
import Foundation
import Testing

@Suite("Benchmark seeding and isolated stores")
struct BenchSeedTests {
  private func packageDirectory() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
  }

  private func seed(at destination: URL, scale: Int? = nil) throws -> Data {
    let package = packageDirectory()
    let project = package.deletingLastPathComponent().deletingLastPathComponent()
    let executable = Bundle.allBundles
      .filter { $0.bundleURL.pathExtension == "xctest" }
      .map { $0.bundleURL.deletingLastPathComponent().appendingPathComponent("clipcore-ingest") }
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
      ?? package.appendingPathComponent(".build/debug/clipcore-ingest")
    let task = Process()
    task.executableURL = executable
    var args = ["--bench-seed", "--workload", project.appendingPathComponent("bench/workload/fixture-v1.json").path,
                "--db", destination.path]
    if let scale { args += ["--scale", String(scale)] }
    task.arguments = args
    let pipe = Pipe()
    task.standardOutput = pipe
    try task.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    try #require(task.terminationStatus == 0, "Synthetic seed command did not succeed")
    return output
  }

  private struct Stats: Equatable {
    var counts: [String: Int] = [:]
    var sizes: [String: [Int]] = [:]
    var digests: [String: [String]] = [:]
    var imageDimensions: [String: Int] = [:]
  }

  private func stats(at directory: URL) throws -> Stats {
    let store = try ClipStore(directory: directory)
    var stats = Stats()
    for panel in Panel.allCases {
      var cursor: PageCursor?
      repeat {
        let page = try store.page(panel, after: cursor)
        for item in page.items {
          let representations = try store.representations(item.id)
          let types = Set(representations.map(\.type))
          let kind: String
          if panel == .images {
            kind = "image"
            let image = try #require(representations.first)
            let info = try #require(Synthetic.imageInfo(image.data))
            stats.imageDimensions["\(info.width)x\(info.height)", default: 0] += 1
          }
          else if types.contains(PasteboardTypes.fileURL) { kind = "file" }
          else if types.contains(PasteboardTypes.plainText) {
            kind = types.contains(PasteboardTypes.rtf) && types.contains(PasteboardTypes.html) ? "rich" : "text"
          } else {
            try #require(types == ["com.example.fixture.private"])
            kind = "unknown"
          }
          stats.counts[kind, default: 0] += 1
          stats.sizes[kind, default: []].append(representations.reduce(0) { $0 + $1.data.count })
          for rep in representations {
            stats.digests[kind, default: []].append(SHA256.hash(data: rep.data).description)
          }
        }
        cursor = page.next
      } while cursor != nil
    }
    return stats
  }

  @Test("The frozen fixture seeds identical stored representation bytes in two fresh stores")
  func repeatedSeedsPreserveFixtureMixAndBytes() throws {
    let root = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("first")
    let second = root.appendingPathComponent("second")
    let firstOutput = try seed(at: first)
    let secondOutput = try seed(at: second)
    #expect(firstOutput == secondOutput)
    let a = try stats(at: first)
    let b = try stats(at: second)
    #expect(a.counts == ["text": 609, "rich": 261, "image": 100, "file": 20, "unknown": 10])
    #expect(a.imageDimensions == ["1280x800": 50, "1920x1080": 20, "800x600": 10,
                                 "640x480": 5, "320x240": 5, "5120x2880": 10])
    let sameSizes = a.sizes == b.sizes
    let samePayloads = a.digests == b.digests
    #expect(sameSizes)
    #expect(samePayloads)
    // Each requested image must survive real capture and produce its thumbnail.
    let thumbs = try FileManager.default.contentsOfDirectory(atPath: first.appendingPathComponent("thumbnails").path)
    #expect(thumbs.count == 100)

    let scaled = root.appendingPathComponent("scaled")
    _ = try seed(at: scaled, scale: 1_001)
    let c = try stats(at: scaled)
    #expect(c.counts == ["text": 610, "rich": 261, "image": 100, "file": 20, "unknown": 10])
    let stableNonText = ["image", "file", "unknown"].allSatisfy {
      a.sizes[$0] == c.sizes[$0] && a.digests[$0] == c.digests[$0]
    }
    #expect(stableNonText)

  }

  @Test("A benchmark lease rejects protected stores, unrelated directories and an open fixture")
  func isolatedLeaseAndReseeding() throws {
    let root = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let protected = root.appendingPathComponent("ordinary")
    let alias = root.appendingPathComponent("alias")
    let unrelated = root.appendingPathComponent("unrelated")
    let bench = root.appendingPathComponent("bench")
    #expect(try BenchStoreLease.forApp(benchHooks: false, directoryOverride: bench.path) == nil)
    #expect(!FileManager.default.fileExists(atPath: bench.path))
    try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: protected)
    try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
    try Data([9]).write(to: unrelated.appendingPathComponent("keep"))

    #expect(throws: BenchStoreLease.Failure.protectedStore) { try BenchStoreLease.seed(at: alias, protecting: protected) }
    #expect(throws: BenchStoreLease.Failure.protectedStore) { try BenchStoreLease.seed(at: protected, protecting: protected) }
    #expect(throws: BenchStoreLease.Failure.unownedDirectory) { try BenchStoreLease.seed(at: unrelated, protecting: protected) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: unrelated.path) == ["keep"])

    do {
      let seeding = try BenchStoreLease.seed(at: bench, protecting: protected)
      #expect(throws: BenchStoreLease.Failure.inUse) { try BenchStoreLease.open(at: bench, protecting: protected) }
      try seeding.markReady(itemCount: 100_000)
    }
    do {
      let opened = try BenchStoreLease.open(at: bench, protecting: protected)
      #expect(opened.seededItemCount == 100_000)
      #expect(throws: BenchStoreLease.Failure.inUse) {
        try BenchStoreLease.forApp(benchHooks: true, directoryOverride: bench.path)
      }
      #expect(throws: BenchStoreLease.Failure.inUse) { try BenchStoreLease.seed(at: bench, protecting: protected) }
      withExtendedLifetime(opened) {}
    }
    let reseeding = try BenchStoreLease.seed(at: bench, protecting: protected)
    try reseeding.markReady(itemCount: 1_000)
  }

  @Test("Bench capture ignores a saved pause and preserves its persisted keys")
  func benchLaunchIgnoresSavedPause() throws {
    let root = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "orbit-bench-pause-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = root.appendingPathComponent("bench")
    do {
      let seeding = try BenchStoreLease.seed(at: directory)
      try seeding.markReady(itemCount: 0)
    }
    let opened = try BenchStoreLease.forApp(benchHooks: true, directoryOverride: directory.path)
    let bench = try #require(opened)
    let store = try ClipStore(directory: bench.directory)
    let pausedKey = CapturePauseController.pausedDefaultsKey
    let untilKey = CapturePauseController.pauseUntilDefaultsKey

    // A live pause would suppress capture. An expired one would clear the user's keys.
    for (index, offset) in [3_600.0, -3_600.0].enumerated() {
      let timestamp = Date().timeIntervalSince1970 + offset
      defaults.set(true, forKey: pausedKey)
      defaults.set(timestamp, forKey: untilKey)
      try store.update(settings: {
        $0.paused = true
        $0.ignoreNextCopy = true
      })

      let controller = try CapturePauseController.forLaunch(store: store, benchmark: true, defaults: defaults)
      #expect(controller == nil)
      #expect(!store.settings.paused && !store.settings.ignoreNextCopy)
      #expect(defaults.bool(forKey: pausedKey))
      #expect(defaults.object(forKey: untilKey) as? Double == timestamp)
      let snapshot = RecordingSnapshot(changeCount: index + 1, [(PasteboardTypes.plainText, .text("synthetic bench copy \(index)"))])
      if case .stored = try store.ingest(snapshot, context: CaptureContext()) { continue }
      Issue.record("An isolated benchmark copy was not stored")
    }
  }

}
