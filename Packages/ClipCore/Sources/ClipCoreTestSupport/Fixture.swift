import ClipCore
import Foundation

/// A versioned, synthetic sequence of copies. Used by the fixture CLI and the bench
/// workload (`bench/workload/*.json`). Every byte is generated from the description.
public struct Fixture: Codable, Sendable {
  public var version: Int
  public var description: String?
  public var events: [Event]?
  public var generate: Generator?

  public init(version: Int, description: String?, events: [Event]?, generate: Generator?) {
    self.version = version
    self.description = description
    self.events = events
    self.generate = generate
  }

  public struct Event: Codable, Sendable {
    public var frontmostApp: String?
    public var items: [Item]
  }

  public struct Item: Codable, Sendable {
    public var types: [TypeEntry]
  }

  public struct TypeEntry: Codable, Sendable {
    public var type: String
    public var text: String?
    public var rtfText: String?
    public var htmlText: String?
    public var fileURL: String?
    public var randomBytes: Int?
    public var image: ImageSpec?
    public var delayMs: Int?
    public var seed: UInt64?
  }

  public struct ImageSpec: Codable, Sendable {
    public var w: Int
    public var h: Int
    public var format: Synthetic.ImageFormat
    public var frames: Int?
  }

  /// Bulk generation for the bench workload.
  public struct Generator: Codable, Sendable {
    public var seed: UInt64
    public var text: TextSpec?
    public var images: [ImageBatch]?
    public var files: Int?
    public var unknown: UnknownSpec?

    public init(seed: UInt64, text: TextSpec? = nil, images: [ImageBatch]? = nil, files: Int? = nil, unknown: UnknownSpec? = nil) {
      self.seed = seed
      self.text = text
      self.images = images
      self.files = files
      self.unknown = unknown
    }

    public struct TextSpec: Codable, Sendable {
      public var count: Int
      public var minLength: Int
      public var maxLength: Int
      /// Fraction (0–1) of text items that also carry RTF and HTML.
      public var richFraction: Double?
      public init(count: Int, minLength: Int, maxLength: Int, richFraction: Double? = nil) {
        self.count = count
        self.minLength = minLength
        self.maxLength = maxLength
        self.richFraction = richFraction
      }
    }
    public struct ImageBatch: Codable, Sendable {
      public var count: Int
      public var w: Int
      public var h: Int
      public var format: Synthetic.ImageFormat
      public init(count: Int, w: Int, h: Int, format: Synthetic.ImageFormat) {
        self.count = count
        self.w = w
        self.h = h
        self.format = format
      }
    }
    public struct UnknownSpec: Codable, Sendable {
      public var count: Int
      public var bytes: Int
      public var type: String
      public init(count: Int, bytes: Int, type: String) {
        self.count = count
        self.bytes = bytes
        self.type = type
      }
    }
  }

  public static func load(_ url: URL) throws -> Fixture {
    try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
  }

  /// All events: explicit ones first, then generated ones in a deterministic shuffle.
  public func expandedEvents() -> [Event] {
    (events ?? []) + (generate.map { $0.expand() } ?? [])
  }

  /// Snapshots ready for `ClipStore.ingest`, with `changeCount` = index + 1.
  public func snapshots() -> [(RecordingSnapshot, CaptureContext)] {
    expandedEvents().enumerated().map { index, event in
      let items = event.items.map { item in
        RecordingItem(item.types.map { ($0.type, $0.provider(defaultSeed: UInt64(index))) })
      }
      return (RecordingSnapshot(changeCount: index + 1, items: items),
              CaptureContext(frontmostAppBundleID: event.frontmostApp))
    }
  }
}

extension Fixture.TypeEntry {
  func provider(defaultSeed: UInt64) -> Provider {
    let seed = self.seed ?? defaultSeed
    let data: Data
    if let text { data = Data(text.utf8) }
    else if let rtfText { data = Synthetic.rtf(rtfText) }
    else if let htmlText { data = Synthetic.html(htmlText) }
    else if let fileURL { data = Synthetic.fileURL(fileURL) }
    else if let randomBytes { data = Synthetic.bytes(count: randomBytes, seed: seed) }
    else if let image {
      data = Synthetic.image(width: image.w, height: image.h, format: image.format, seed: seed, frames: image.frames ?? 1)
    } else { return .unavailable }
    if let delayMs { return .lazy(delay: Double(delayMs) / 1000, data) }
    return .bytes(data)
  }
}

extension Fixture.Generator {
  func expand() -> [Fixture.Event] {
    var events: [Fixture.Event] = []
    var counter: UInt64 = seed
    func next() -> UInt64 { counter &+= 1; return counter }
    typealias Entry = Fixture.TypeEntry
    func entry(_ type: String) -> Entry { Entry(type: type) }

    if let text {
      for i in 0..<text.count {
        let s = next()
        let span = max(text.maxLength - text.minLength, 0)
        let length = text.minLength + (span == 0 ? 0 : Int(s % UInt64(span + 1)))
        let body = Synthetic.text(length: length, seed: s)
        var types = [Entry]()
        var plain = entry(PasteboardTypes.plainText); plain.text = body; types.append(plain)
        let richCount = Int((text.richFraction ?? 0) * Double(text.count))
        if i < richCount {
          var rtf = entry(PasteboardTypes.rtf); rtf.rtfText = body; types.append(rtf)
          var html = entry(PasteboardTypes.html); html.htmlText = body; types.append(html)
        }
        events.append(.init(frontmostApp: "com.example.fixture.text", items: [.init(types: types)]))
      }
    }
    for batch in images ?? [] {
      for _ in 0..<batch.count {
        var image = entry(Self.utType(batch.format))
        image.image = .init(w: batch.w, h: batch.h, format: batch.format, frames: nil)
        image.seed = next()
        events.append(.init(frontmostApp: "com.example.fixture.images", items: [.init(types: [image])]))
      }
    }
    for i in 0..<(files ?? 0) {
      var file = entry(PasteboardTypes.fileURL)
      file.fileURL = "/tmp/orbit-fixture/file-\(seed)-\(i).txt"
      events.append(.init(frontmostApp: "com.apple.finder", items: [.init(types: [file])]))
    }
    if let unknown {
      for i in 0..<unknown.count {
        var plain = entry(PasteboardTypes.plainText); plain.text = "synthetic-unknown-\(seed)-\(i)"
        var custom = entry(unknown.type); custom.randomBytes = unknown.bytes; custom.seed = next()
        events.append(.init(frontmostApp: "com.example.fixture.private", items: [.init(types: [plain, custom])]))
      }
    }
    // Deterministic Fisher–Yates shuffle so kinds interleave like real use.
    var state = seed | 1
    for i in stride(from: events.count - 1, to: 0, by: -1) {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      events.swapAt(i, Int((state >> 33) % UInt64(i + 1)))
    }
    return events
  }

  static func utType(_ format: Synthetic.ImageFormat) -> String {
    switch format {
    case .png: PasteboardTypes.png
    case .jpeg: PasteboardTypes.jpeg
    case .tiff: PasteboardTypes.tiff
    case .heic: PasteboardTypes.heic
    case .gif: PasteboardTypes.gif
    }
  }
}
