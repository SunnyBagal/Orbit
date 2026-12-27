import AppKit
import ClipCore
import ClipCoreTestSupport
import CryptoKit
import Darwin
import ImageIO

/// A large picture dragged into another app: how long Orbit stands still while that app gets it, what the app
/// gets, and what stays in memory. The other app is a second process that reads a private drag pasteboard.
/// No drag is ever started. Made-up pictures, own store.
@main @MainActor
enum DragLargePictureAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func seconds(_ duration: Duration) -> Double { duration / .seconds(1) }
  static func short(_ value: Double) -> String { String(format: "%.2f", value) }

  // MARK: The picture

  /// Soft waves of colour with a little noise, as in a photo.
  static func photo(_ width: Int, _ height: Int, as type: String) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
    let wave = (0..<(width + height)).map { Int(40 * sin(Double($0) / 37) + 30 * sin(Double($0) / 211)) }
    var state: UInt64 = 7
    for y in 0..<height {
      for x in 0..<width {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let at = (y * width + x) * 4, noise = Int(state >> 61) - 4
        pixels[at] = UInt8(clamping: 60 + x * 120 / width + wave[x] + noise)
        pixels[at + 1] = UInt8(clamping: 60 + y * 120 / height + wave[y] + noise)
        pixels[at + 2] = UInt8(clamping: 60 + (x + y) * 120 / (width + height) + wave[x + y] + noise)
      }
    }
    let output = NSMutableData(), destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil)!
    // Turned, with a resolution and a camera's facts, which have to survive too.
    let facts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9, kCGImagePropertyOrientation: 6,
                                  kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144,
                                  kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [100]]]
    CGImageDestinationAddImage(destination, context.makeImage()!, facts as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
  }

  /// What ImageIO makes of it when it chooses everything itself, and how long it takes on this Mac under this load.
  static func plain(_ data: Data, as type: String) -> (data: Data, took: Double) {
    let start = ContinuousClock.now
    let output = NSMutableData(), source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
    let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil)!
    CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    precondition(CGImageDestinationFinalize(destination))
    return (output as Data, seconds(.now - start))
  }

  /// Everything ImageIO tells about it: size, depth, turn, resolution, profile, camera. As a short mark.
  static func facts(_ data: Data) -> String {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let sorted = try? JSONSerialization.data(withJSONObject: all, options: .sortedKeys) else { return "no facts" }
    return SHA256.hash(data: sorted).prefix(4).map { String(format: "%02x", $0) }.joined()
  }

  /// Size, colour profile and every pixel, in a few words.
  static func look(_ data: Data) -> String {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                  space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return "no picture" }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let digest = SHA256.hash(data: UnsafeRawBufferPointer(start: context.data!, count: image.width * image.height * 4))
    let profile = (image.colorSpace?.name as String?) ?? "no profile"
    return "\(image.width)x\(image.height) \(profile) " + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
  }
  static func format(_ data: Data) -> String {
    CGImageSourceCreateWithData(data as CFData, nil).flatMap(CGImageSourceGetType) as String? ?? "none"
  }

  // MARK: The other app

  static func otherApp(_ board: String, _ asked: String) {
    let start = ContinuousClock.now
    let data = NSPasteboard(name: .init(board)).pasteboardItems?.first?.data(forType: .init(asked)) ?? Data()
    let waited = seconds(.now - start)
    print("GOT|\(format(data))|\(data.count)|\(waited)|\(autoreleasepool { look(data) })|\(facts(data))")
  }

  struct Got { var type = "", bytes = 0, waited = 0.0, look = "", facts = "", stood = 0.0 }

  /// Lets the other app ask, while Orbit's main thread goes round. `stood` is its longest round.
  static func ask(_ board: NSPasteboard, _ asked: String) async throws -> Got {
    let app = Process(), out = Pipe()
    app.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    app.environment = ProcessInfo.processInfo.environment.merging(["LARGE_BOARD": board.name.rawValue, "LARGE_TYPE": asked]) { $1 }
    app.standardOutput = out
    try app.run()
    var got = Got(), last = ContinuousClock.now
    while app.isRunning {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.005, false) }
      try await Task.sleep(for: .milliseconds(1))
      let now = ContinuousClock.now
      got.stood = max(got.stood, seconds(now - last))
      last = now
    }
    let lines = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
    guard app.terminationStatus == 0, let line = lines.first(where: { $0.hasPrefix("GOT|") }) else { throw Failure(what: "the other app") }
    let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    (got.type, got.bytes, got.waited, got.look, got.facts) = (parts[1], Int(parts[2])!, Double(parts[3])!, parts[4], parts[5])
    // Nothing is handed over very quickly.
    guard got.bytes > 0, got.type == asked, got.look != "no picture", got.facts != "no facts" else { throw Failure(what: "an empty or wrong answer for \(asked)") }
    print("     \(asked): stood still \(short(got.stood)) s, the app waited \(short(got.waited)) s, \(got.bytes / 1_000_000) MB")
    return got
  }

  // MARK: Memory

  static func footprint() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return Double(info.phys_footprint) / 1_048_576
  }
  /// The least of three seconds, with nothing helped along: what the app keeps by itself.
  static func rest() async throws -> Double {
    var least = Double.infinity
    for _ in 0..<30 {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.01, false) }
      try await Task.sleep(for: .milliseconds(100))
      least = min(least, footprint())
    }
    return least
  }

  // MARK: Run

  static func large() async throws {
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("drag-large")), drag = NSPasteboard.withUniqueName()
    defer { drag.releaseGlobally() }
    var copies = 0
    func add(_ picture: Data, _ type: String) async throws -> ItemID {
      copies += 1
      let snapshot = RecordingSnapshot(changeCount: copies, [(type, .bytes(picture))])
      guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date())) else { throw Failure(what: "seed") }
      try await store.drainBackgroundWork()
      return id
    }
    func begin(_ id: ItemID) throws {
      drag.clearContents()
      guard let writer = ClipDrag.item(for: id, in: store, tell: { _ in }), drag.writeObjects([writer]) else { throw Failure(what: "drag") }
    }

    /// One picture, dragged and asked for in another format, in turns with ImageIO's own way: both under the same load.
    /// The best of three counts.
    func converted(_ picture: Data, _ id: ItemID, to type: String, _ name: String) async throws -> (stood: Double, plain: Double, bytes: Int) {
      var stood = Double.infinity, took = Double.infinity, bytes = 0, same = true
      for _ in 0..<3 {
        let (wanted, time) = autoreleasepool { plain(picture, as: type) }
        took = min(took, time)
        try begin(id)
        let got = try await ask(drag, type)
        ClipDrag.end(.copy)
        (stood, bytes) = (min(stood, got.stood), got.bytes)
        same = same && got.look == autoreleasepool { look(wanted) } && got.facts == facts(wanted)
      }
      check(same, "\(name): the app gets the same pixels, colours and facts as from ImageIO's own way")
      // Apple calls a quarter of a second without an answer a hang.
      print("     \(name): Orbit stands still \(short(stood)) s, ImageIO's own way \(short(took)) s\(stood >= 0.25 ? ", a hang" : "")")
      return (stood, took, bytes)
    }

    let photo = autoreleasepool { Self.photo(4000, 3000, as: PasteboardTypes.jpeg) }, id = try await add(photo, PasteboardTypes.jpeg)
    try begin(id)
    let same = try await ask(drag, PasteboardTypes.jpeg)
    ClipDrag.end(.copy)
    check(same.type == PasteboardTypes.jpeg && same.bytes == photo.count, "an app gets the picture as it was copied")
    check(same.stood < 0.25, "…without a hang", "\(short(same.stood)) s")
    let usual = try await converted(photo, id, to: PasteboardTypes.png, "12 megapixels as PNG")
    check(usual.stood < usual.plain * 0.8, "…and Orbit stands still clearly shorter than that takes")
    _ = try await converted(photo, id, to: PasteboardTypes.tiff, "12 megapixels as TIFF")

    let shot = autoreleasepool { Self.photo(6000, 4000, as: PasteboardTypes.png) }
    _ = try await converted(shot, add(shot, PasteboardTypes.png), to: PasteboardTypes.tiff, "24 megapixels, PNG as TIFF")

    let huge = autoreleasepool { Self.photo(8000, 6000, as: PasteboardTypes.jpeg) }, hugeID = try await add(huge, PasteboardTypes.jpeg)
    let large = try await converted(huge, hugeID, to: PasteboardTypes.png, "48 megapixels as PNG")
    check(large.stood < large.plain * 0.8, "…and Orbit stands still clearly shorter than that takes")

    // Kept is less than half of one converted picture, so no drag leaves its picture behind. Both times the board is empty.
    drag.clearContents()
    let after = try await rest()
    for _ in 0..<3 {
      try begin(hugeID)
      _ = try await ask(drag, PasteboardTypes.png)
      ClipDrag.end(.copy)
    }
    drag.clearContents()
    let later = try await rest(), one = Double(large.bytes) / 1_048_576
    check(later - after < one / 2, "three more drags leave nothing behind", "\(short(after)), then \(short(later)) MiB; one picture is \(short(one))")
  }

  // MARK: Rarer kinds

  /// A small see-through picture with this many bits per channel. TIFF keeps both.
  static func seeThrough(_ bits: Int, _ start: CGFloat) -> Data {
    let space = CGColorSpace(name: CGColorSpace.displayP3)!
    let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
    let context = CGContext(data: nil, width: 301, height: 203, bitsPerComponent: bits, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | order)!
    for i in 0..<60 {
      let part = CGFloat(i) / 60
      context.setFillColor(CGColor(colorSpace: space, components: [part, 1 - part, start, 0.3 + part / 2])!)
      context.fill(CGRect(x: i * 5, y: i * 3, width: 40, height: 60))
    }
    let output = NSMutableData(), destination = CGImageDestinationCreateWithData(output, PasteboardTypes.tiff as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
  }

  /// Compared as they are stored: drawn into 8 bits, a lost depth wouldn't show.
  static func rarer() {
    func open(_ data: Data?) -> CGImage? {
      data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }
    func same(_ a: CGImage, _ b: CGImage) -> Bool {
      a.bitsPerComponent == b.bitsPerComponent && a.bitsPerPixel == b.bitsPerPixel && a.bytesPerRow == b.bytesPerRow && a.bitmapInfo == b.bitmapInfo
        && a.colorSpace == b.colorSpace && a.dataProvider?.data as Data? == b.dataProvider?.data as Data?
    }
    for bits in [8, 16] {
      let picture = seeThrough(bits, 0.5), wanted = plain(picture, as: PasteboardTypes.png).data
      let got = Paster.converted(picture, to: PasteboardTypes.png)
      guard let a = open(wanted), let b = open(got), let other = open(plain(seeThrough(bits, 0.51), as: PasteboardTypes.png).data) else {
        check(false, "see-through, \(bits) bits: no picture")
        continue
      }
      check(a.bitsPerComponent == bits && a.bitsPerPixel == bits * 4 && ![.none, .noneSkipFirst, .noneSkipLast].contains(a.alphaInfo),
            "control: a see-through picture with \(bits) bits per channel", "\(a.bitsPerComponent)/\(a.bitsPerPixel)")
      check(!same(a, other), "control: another shade is seen as another picture")
      check(same(a, b) && facts(wanted) == got.map(facts) && facts(wanted) != "no facts", "…is the same as PNG, at its own depth")
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    let environment = ProcessInfo.processInfo.environment
    if let board = environment["LARGE_BOARD"], let asked = environment["LARGE_TYPE"] { return otherApp(board, asked) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try requireOrbitGuard(); rarer(); try await large() } catch { check(false, "large", "stopped: \((error as? Failure)?.what ?? "\(type(of: error))")") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
