import ClipCore
import ClipCoreTestSupport
import Foundation

enum BenchmarkSeed {
  private enum Failure: String, Error {
    case invalidArguments
    case invalidWorkload
    case captureRejected
    case missingThumbnails
  }

  private struct Workload: Decodable {
    struct Text: Decodable {
      let count: Int
      let minLength: Int
      let maxLength: Int
      let richFraction: Double
    }

    struct Image: Decodable {
      let count: Int
      let w: Int
      let h: Int
      let format: Synthetic.ImageFormat
    }

    struct Unknown: Decodable {
      let count: Int
      let bytes: Int
      let type: String
    }

    struct Generation: Decodable {
      let seed: UInt64
      let text: Text
      let images: [Image]
      let files: Int
      let unknown: Unknown
    }

    let version: Int
    let generate: Generation

    func textCount(for scale: Int?) throws -> Int {
      let g = generate
      guard version == 1,
            (0...100_000).contains(g.text.count),
            (8...65_536).contains(g.text.minLength),
            (g.text.minLength...65_536).contains(g.text.maxLength),
            (0...1).contains(g.text.richFraction),
            (0...10_000).contains(g.files),
            (0...10_000).contains(g.unknown.count),
            (1...250_000).contains(g.unknown.bytes),
            g.unknown.type.hasPrefix("com."),
            g.images.count <= 100,
            g.images.allSatisfy({ (0...1_000).contains($0.count)
              && (1...8_192).contains($0.w) && (1...8_192).contains($0.h) }) else {
        throw Failure.invalidWorkload
      }
      let other = g.images.reduce(0) { $0 + $1.count } + g.files + g.unknown.count
      let total = scale ?? (g.text.count + other)
      guard (1...100_000).contains(total), total >= other else { throw Failure.invalidWorkload }
      return total - other
    }
  }

  private struct Summary: Encodable {
    var itemCounts: [String: Int] = [:]
    var representationBytes: [String: Int] = [:]
    var sourceImageCounts: [String: Int] = [:]
    var richTextCount = 0
    var thumbnailCount = 0
  }

  static func run(_ args: [String]) async -> Int32 {
    do {
      var workloadURL: URL?
      var destination: URL?
      var scale: Int?
      var retentionBytes: Int?
      guard args.count.isMultiple(of: 2) else { throw Failure.invalidArguments }
      for index in stride(from: 0, to: args.count, by: 2) {
        let value = args[index + 1]
        switch args[index] {
        case "--workload": workloadURL = URL(fileURLWithPath: value)
        case "--db": destination = URL(fileURLWithPath: value, isDirectory: true)
        case "--scale":
          guard let count = Int(value) else { throw Failure.invalidArguments }
          scale = count
        case "--retention-bytes":
          guard let bytes = Int(value), (1...2_000_000_000).contains(bytes) else {
            throw Failure.invalidArguments
          }
          retentionBytes = bytes
        default: throw Failure.invalidArguments
        }
      }
      guard let destination else { throw Failure.invalidArguments }
      let seed: (URL) async throws -> Summary
      if let retentionBytes, workloadURL == nil, scale == nil {
        seed = { try generateRetention(bytes: retentionBytes, at: $0) }
      } else if let workloadURL, retentionBytes == nil {
        let spec = workloadURL.resolvingSymlinksInPath()
        guard spec.pathExtension.lowercased() == "json" else { throw Failure.invalidWorkload }
        let workload = try JSONDecoder().decode(Workload.self, from: Data(contentsOf: spec))
        let textCount = try workload.textCount(for: scale)
        seed = { try await generate(workload.generate, textCount: textCount, at: $0) }
      } else {
        throw Failure.invalidArguments
      }
      let lease = try BenchStoreLease.seed(at: destination)
      let summary = try await seed(lease.directory)
      try lease.markReady(itemCount: summary.itemCounts.values.reduce(0, +))
      let json = JSONEncoder()
      json.outputFormatting = [.sortedKeys]
      FileHandle.standardOutput.write(try json.encode(summary) + Data("\n".utf8))
      return 0
    } catch Failure.invalidArguments {
      FileHandle.standardError.write(Data("""
        usage: clipcore-ingest --bench-seed --workload <fixture.json> --db <directory> [--scale <total-items>]
               clipcore-ingest --bench-seed --retention-bytes <min-blob-bytes> --db <directory>

        """.utf8))
      return 1
    } catch let error as Failure {
      FileHandle.standardError.write(Data("bench seed: \(error.rawValue)\n".utf8))
      return 2
    } catch let error as BenchStoreLease.Failure {
      FileHandle.standardError.write(Data("bench seed: \(error.rawValue)\n".utf8))
      return 2
    } catch {
      FileHandle.standardError.write(Data("bench seed: \(type(of: error))\n".utf8))
      return 2
    }
  }

  private static func generateRetention(bytes: Int, at directory: URL) throws -> Summary {
    // Four private types stay within ClipStore's per-type and per-item caps. Keeping the
    // row count below the default history limit makes it the disk budget that drives eviction.
    let bytesPerBlob = 1_000_000
    let blobsPerItem = 4
    let bytesPerItem = bytesPerBlob * blobsPerItem
    let count = max(6, (bytes - 1) / bytesPerItem + 1)
    let store = try ClipStore(directory: directory)
    var representationBytes = 0
    for index in 0..<count {
      try autoreleasepool {
        // Inline text also gives incremental vacuum pages to reclaim as the oldest rows go.
        let text = String(repeating: "orbit fixture ", count: 260) + String(index)
        var entries: [(String, Provider)] = [(PasteboardTypes.plainText, .text(text))]
        for slot in 0..<blobsPerItem {
          let data = Synthetic.bytes(count: bytesPerBlob, seed: UInt64(index * blobsPerItem + slot))
          entries.append(("com.example.retention-fixture.\(slot)", .bytes(data)))
        }
        let snapshot = RecordingSnapshot(changeCount: index + 1, entries)
        let now = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
        guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(now: now)),
              try store.lastDroppedRepresentations().isEmpty else {
          throw Failure.captureRejected
        }
        if index == 0 || index == count - 1 { try store.pin(id) }
        representationBytes += bytesPerItem + text.utf8.count
      }
    }
    return Summary(itemCounts: ["text": count], representationBytes: ["text": representationBytes])
  }

  private static func generate(_ spec: Workload.Generation, textCount: Int, at directory: URL) async throws -> Summary {
    let store = try ClipStore(directory: directory)
    var summary = Summary()
    var sequence = 0
    var state = spec.seed

    func nextSeed() -> UInt64 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return state
    }

    func capture(_ kind: String, _ entries: [(String, Provider)]) throws {
      sequence += 1
      let snapshot = RecordingSnapshot(changeCount: sequence, entries)
      let now = Date(timeIntervalSince1970: 1_700_000_000 + Double(sequence))
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(now: now)),
            try store.lastDroppedRepresentations().isEmpty,
            try store.summary(id).panel == (kind == "image" ? .images : .text) else {
        throw Failure.captureRejected
      }
      let bytes = try store.representations(id).reduce(0) { $0 + $1.data.count }
      summary.itemCounts[kind, default: 0] += 1
      summary.representationBytes[kind, default: 0] += bytes
    }

    let richCount = Int((Double(textCount) * spec.text.richFraction).rounded())
    let lengthRange = UInt64(spec.text.maxLength - spec.text.minLength + 1)
    for index in 0..<textCount {
      let seed = nextSeed()
      let length = spec.text.minLength + Int((seed >> 32) % lengthRange)
      // Even a minimum-length copy needs a unique allow-listed identity.
      let prefix = String(index, radix: 36) + " "
      let text = prefix + Synthetic.text(length: length - prefix.count, seed: seed)
      var entries: [(String, Provider)] = [(PasteboardTypes.plainText, .text(text))]
      if (index + 1) * richCount / textCount != index * richCount / textCount {
        entries.append((PasteboardTypes.rtf, .bytes(Synthetic.rtf(text))))
        entries.append((PasteboardTypes.html, .bytes(Synthetic.html(text))))
        summary.richTextCount += 1
      }
      try capture("text", entries)
    }

    // A different text count must leave the non-text workload comparable.
    state = spec.seed &+ 1
    for image in spec.images {
      let key = "\(image.format.rawValue)-\(image.w)x\(image.h)"
      for _ in 0..<image.count {
        let seed = nextSeed()
        try autoreleasepool {
          let data = Synthetic.image(width: image.w, height: image.h, format: image.format, seed: seed)
          try capture("image", [(imageType(image.format), .bytes(data))])
        }
        summary.sourceImageCounts[key, default: 0] += 1
      }
    }

    for index in 0..<spec.files {
      let url = Synthetic.fileURL("/var/empty/orbit-fixture/file-\(spec.seed)-\(index).txt")
      try capture("file", [(PasteboardTypes.fileURL, .bytes(url))])
    }
    for _ in 0..<spec.unknown.count {
      try capture("unknown", [(spec.unknown.type, .bytes(Synthetic.bytes(count: spec.unknown.bytes, seed: nextSeed())))])
    }

    try await store.drainBackgroundWork()
    summary.thumbnailCount = try FileManager.default.contentsOfDirectory(
      atPath: directory.appendingPathComponent("thumbnails").path
    ).count
    guard summary.thumbnailCount == summary.itemCounts["image", default: 0] else { throw Failure.missingThumbnails }
    return summary
  }

  private static func imageType(_ format: Synthetic.ImageFormat) -> String {
    switch format {
    case .png: PasteboardTypes.png
    case .jpeg: PasteboardTypes.jpeg
    case .tiff: PasteboardTypes.tiff
    case .heic: PasteboardTypes.heic
    case .gif: PasteboardTypes.gif
    }
  }
}
