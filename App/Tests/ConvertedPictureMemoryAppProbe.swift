import AppKit
import ClipCore
import ClipCoreTestSupport
import CryptoKit
import Darwin
import ImageIO

/// A picture that another app gets in a format it wasn't copied in, after a drag and after a paste: ten more of them leave
/// nothing behind, and the bytes are ImageIO's own. The other app is a second process that reads a private pasteboard. No drag
/// is ever started and nothing is typed. Made-up pictures, own store.
///
/// CONVERTED_PICTURE chooses another one for a measurement, such as heic48: its kind and its megapixels.
@main @MainActor
enum ConvertedPictureMemoryAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }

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
    let facts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9, kCGImagePropertyOrientation: 6, kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144]
    CGImageDestinationAddImage(destination, context.makeImage()!, facts as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
  }

  // MARK: The other app

  /// Takes one type. Asked to compare, it also takes the picture as it was copied and has ImageIO convert it by itself.
  static func otherApp(_ board: String, _ asked: String, compare original: String?) {
    let item = NSPasteboard(name: .init(board)).pasteboardItems?.first, got = item?.data(forType: .init(asked)) ?? Data()
    func mark(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    var own = "-"
    if let original {
      let output = NSMutableData()
      if let copied = item?.data(forType: .init(original)), let source = CGImageSourceCreateWithData(copied as CFData, nil),
         let destination = CGImageDestinationCreateWithData(output, asked as CFString, 1, nil) {
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        if CGImageDestinationFinalize(destination) { own = mark(output as Data) }
      }
    }
    print("GOT|\(got.count)|\(mark(got))|\(own)")
  }

  /// Lets the other app ask, while Orbit's main thread goes round. The bytes it got.
  static func ask(_ board: NSPasteboard, _ asked: String, compare original: String? = nil) async throws -> (bytes: Int, mark: String, own: String) {
    let app = Process(), out = Pipe()
    app.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    app.environment = ProcessInfo.processInfo.environment.merging(["CONVERTED_BOARD": board.name.rawValue, "CONVERTED_TYPE": asked, "CONVERTED_FROM": original ?? ""]) { $1 }
    app.standardOutput = out
    try app.run()
    while app.isRunning {
      autoreleasepool { _ = CFRunLoopRunInMode(.defaultMode, 0.005, false) }
      try await Task.sleep(for: .milliseconds(1))
    }
    let lines = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
    guard app.terminationStatus == 0, let parts = lines.first(where: { $0.hasPrefix("GOT|") })?.split(separator: "|"), let bytes = Int(parts[1]), bytes > 100_000 else { throw Failure(what: "an empty answer") }
    return (bytes, String(parts[2]), String(parts[3]))
  }

  // MARK: Memory

  static func footprint() -> Double {
    var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : .infinity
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

  static func run() async throws {
    let wanted = ProcessInfo.processInfo.environment["CONVERTED_PICTURE"] ?? "jpeg12"
    let kinds = ["jpeg": (PasteboardTypes.jpeg, PasteboardTypes.png), "heic": (PasteboardTypes.heic, PasteboardTypes.png), "png": (PasteboardTypes.png, PasteboardTypes.tiff)]
    // A clip holds 50 MB at most, so the largest PNG has 24 megapixels.
    let sizes = ["12": (4000, 3000), "24": (6000, 4000), "48": (8000, 6000)]
    guard let (from, to) = kinds[wanted.filter(\.isLetter)], let size = sizes[wanted.filter(\.isNumber)] else { throw Failure(what: "unknown picture") }

    let store = try ClipStore(directory: makeTemporaryStoreDirectory("converted-picture")), board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let picture = autoreleasepool { photo(size.0, size.1, as: from) }
    guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: 1, [(from, .bytes(picture))]),
                                                  context: CaptureContext(frontmostAppBundleID: "com.apple.Notes", now: Date())) else { throw Failure(what: "seed") }
    try await store.drainBackgroundWork()

    func drag() throws {
      board.clearContents()
      guard let writer = ClipDrag.item(for: id, in: store, tell: { _ in }), board.writeObjects([writer]) else { throw Failure(what: "drag") }
    }
    func paste() async throws {
      var result: Paster.Outcome?
      Paster.paste(id, mode: .normal, store: store, decision: PasteDecision { false }, pasteboard: board, postCommandV: {}) { result = $0 }
      for _ in 0..<200 where result == nil { try await Task.sleep(for: .milliseconds(10)) }
      guard let result, case .copiedOnlyWithHint = result.result else { throw Failure(what: "paste") }
    }

    for way in ["drag", "paste"] {
      var own = "", same = 0
      func one(compare: Bool = false) async throws -> Int {
        if way == "drag" { try drag() } else { try await paste() }
        let got = try await ask(board, to, compare: compare ? from : nil)
        if way == "drag" { ClipDrag.end(.copy) }
        if compare { own = got.own }
        if got.mark == own { same += 1 }
        return got.bytes
      }
      var bytes = 0
      for number in 1...3 { bytes = try await one(compare: number == 1) }
      board.clearContents()
      let third = try await rest()
      for _ in 0..<10 { _ = try await one() }
      board.clearContents()
      check(same == 13, "\(way), \(wanted): the other app gets ImageIO's own bytes every time", "\(same) of 13, \(bytes / 1_000_000) MB")
      let last = try await rest(), picture = Double(bytes) / 1_048_576
      check(last - third <= picture / 2, "\(way), \(wanted): ten more leave nothing behind",
            String(format: "KEPT %@ %@ third %.2f last %.2f picture %.2f", way, wanted, third, last, picture))
    }
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    let environment = ProcessInfo.processInfo.environment
    if let board = environment["CONVERTED_BOARD"], let asked = environment["CONVERTED_TYPE"] {
      return otherApp(board, asked, compare: environment["CONVERTED_FROM"].flatMap { $0.isEmpty ? nil : $0 })
    }
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do { try requireOrbitGuard(); try await run() } catch { check(false, "converted picture", "stopped: \((error as? Failure)?.what ?? "\(type(of: error))")") }
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
