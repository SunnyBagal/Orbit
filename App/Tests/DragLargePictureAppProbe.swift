import AppKit
import ClipCore
import ClipCoreTestSupport
import CryptoKit
import Darwin
import ImageIO

/// A very large picture dragged into another app: how long Orbit stands still while that app gets it, what the app
/// gets, and what stays in memory. The other app is a second process that reads a private drag pasteboard.
/// No drag is ever started. Made-up picture, own store.
@main @MainActor
enum DragLargePictureAppProbe {
  struct Failure: Error { let what: String }
  static let width = 8000, height = 6000
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func seconds(_ duration: Duration) -> Double { duration / .seconds(1) }
  static func short(_ value: Double) -> String { String(format: "%.2f", value) }

  // MARK: The picture

  /// Colours that change slowly, with a little noise as in a photo.
  static func photo() -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
    var state: UInt64 = 7
    for y in 0..<height {
      for x in 0..<width {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let at = (y * width + x) * 4, noise = Int(state >> 61)
        pixels[at] = UInt8(min(x * 255 / width + noise, 255))
        pixels[at + 1] = UInt8(min(y * 255 / height + noise, 255))
        pixels[at + 2] = UInt8(min((x + y) * 255 / (width + height) + noise, 255))
      }
    }
    let output = NSMutableData(), destination = CGImageDestinationCreateWithData(output, PasteboardTypes.jpeg as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
  }

  /// Type, size, colour profile and every pixel, in a few words.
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
    print("GOT|\(format(data))|\(data.count)|\(waited)|\(autoreleasepool { look(data) })")
  }

  struct Got { var type = "", bytes = 0, waited = 0.0, look = "", stood = 0.0 }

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
    let lines = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).split(separator: "\n")
    guard app.terminationStatus == 0, let line = lines.first(where: { $0.hasPrefix("GOT|") }) else { throw Failure(what: "the other app") }
    let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    (got.type, got.bytes, got.waited, got.look) = (parts[1], Int(parts[2])!, Double(parts[3])!, parts[4])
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
    let photo = autoreleasepool { Self.photo() }, original = autoreleasepool { look(photo) }
    let store = try ClipStore(directory: makeTemporaryStoreDirectory("drag-large"))
    let snapshot = RecordingSnapshot(changeCount: 1, [(PasteboardTypes.jpeg, .bytes(photo))])
    guard case .stored(let id) = try store.ingest(snapshot, context: CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date())) else { throw Failure(what: "seed") }
    try await store.drainBackgroundWork()
    let drag = NSPasteboard.withUniqueName()
    defer { drag.releaseGlobally() }
    @MainActor func begin() throws {
      drag.clearContents()
      guard let writer = ClipDrag.item(for: id, in: store, tell: { _ in }), drag.writeObjects([writer]) else { throw Failure(what: "drag") }
    }

    // What ImageIO takes when it chooses everything itself, on this Mac under this load.
    let plain = autoreleasepool {
      let start = ContinuousClock.now
      let output = NSMutableData(), source = CGImageSourceCreateWithData(photo as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
      let destination = CGImageDestinationCreateWithData(output, PasteboardTypes.png as CFString, 1, nil)!
      CGImageDestinationAddImageFromSource(destination, source, 0, nil)
      precondition(CGImageDestinationFinalize(destination))
      print("     plain PNG \(output.length / 1_000_000) MB")
      return seconds(.now - start)
    }
    print("     plain PNG \(short(plain)) s")

    let before = try await rest()
    try begin()
    let same = try await ask(drag, PasteboardTypes.jpeg)
    check(same.type == PasteboardTypes.jpeg && same.bytes == photo.count && same.look == original, "an app gets the picture as it was copied")
    let tiff = try await ask(drag, PasteboardTypes.tiff)
    check(tiff.type == PasteboardTypes.tiff && tiff.look == original, "as TIFF it is the same picture", tiff.look)
    let png = try await ask(drag, PasteboardTypes.png)
    check(png.type == PasteboardTypes.png && png.look == original, "as PNG it is the same picture", png.look)
    check(png.stood < plain / 2, "a very large picture as PNG holds Orbit less than half as long as ImageIO's own way",
          "\(short(png.stood)) of \(short(plain)) s")
    ClipDrag.end(.copy)
    let after = try await rest()
    for _ in 0..<3 {
      try begin()
      _ = try await ask(drag, PasteboardTypes.png)
      ClipDrag.end(.copy)
    }
    let later = try await rest()
    let seen = "before \(short(before)), after one drag \(short(after)), after four \(short(later)) MiB"
    check(after - before < 60, "memory falls back after the drag", seen)
    check(later - after < 20, "…and doesn't grow with every drag", seen)
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    let environment = ProcessInfo.processInfo.environment
    if let board = environment["LARGE_BOARD"], let asked = environment["LARGE_TYPE"] { return otherApp(board, asked) }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try requireOrbitGuard(); try await large() } catch { check(false, "large", "stopped: \((error as? Failure)?.what ?? "\(type(of: error))")") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
