import AppKit
import ClipCore
import ClipCoreTestSupport
import Darwin
import ImageIO
import UniformTypeIdentifiers

/// Opening the Library again and again adds nothing to the system's cache of drawn pictures, and its small
/// pictures look like the ones ImageIO makes. Synthetic pictures in a made-up store; prints sizes, never content.
@main @MainActor
enum LibraryPictureCacheAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    let folder = try makeTemporaryStoreDirectory("library-picture-cache-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    // The cache first: the comparison below fills it with ImageIO's own drawing.
    try await openings(folder)
    try pictures(folder)
    print("Library picture cache: \(passed) passed, \(failures) failed")
    if failures > 0 { exit(1) }
  }

  // MARK: The cache

  /// What the malloc zone of purgeable memory holds. CoreGraphics keeps the pictures it has drawn there. Nil without such a zone.
  static func drawnPictures() -> Double? {
    var found = false
    var zones: UnsafeMutablePointer<vm_address_t>?, count: UInt32 = 0, bytes = 0
    malloc_get_all_zones(mach_task_self_, nil, &zones, &count)
    for index in 0..<Int(count) {
      guard let zone = UnsafeMutablePointer<malloc_zone_t>(bitPattern: UInt(zones![index])),
            let name = malloc_get_zone_name(zone), String(cString: name).contains("Purgeable") else { continue }
      found = true
      var statistics = malloc_statistics_t()
      malloc_zone_statistics(zone, &statistics)
      bytes += statistics.size_in_use
    }
    return found ? Double(bytes) / 1_048_576 : nil
  }

  static func wait(_ seconds: Double = 10, _ done: () -> Bool) async throws -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
    return done()
  }

  /// Rows on screen that show a clip's picture; an app's icon is 32 pixels wide.
  static func pictureRows(_ library: LibraryWindow) -> Int {
    func filled(_ layer: CALayer) -> Bool {
      if let contents = layer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID, (contents as! CGImage).width > 32 { return true }
      return (layer.sublayers ?? []).contains(where: filled)
    }
    guard let table = library.probeController?.probeFeedTable else { return 0 }
    let rows = table.rows(in: table.visibleRect)
    return (rows.location..<rows.location + rows.length).filter { row in
      table.view(atColumn: 0, row: row, makeIfNecessary: false)?.layer.map(filled) == true
    }.count
  }

  static func openings(_ folder: URL) async throws {
    let store = try ClipStore(directory: folder)
    for index in 1...40 {
      let outcome = try store.ingest(
        RecordingSnapshot(changeCount: index, [(PasteboardTypes.png, .bytes(Synthetic.image(width: 1600, height: 1000, format: .png, seed: UInt64(index))))]),
        context: CaptureContext(now: Date(timeIntervalSince1970: Double(index))))
      guard case .stored = outcome else { return check(false, "picture \(index) wasn't stored") }
    }
    try await store.drainBackgroundWork()
    let suite = "orbit-picture-cache-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults), library = LibraryWindow()
    let before = drawnPictures() ?? 0
    var held: [Double] = []
    for opening in 1...4 {
      library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {})
      guard let window = library.activeWindow else { return check(false, "opening \(opening): no window") }
      window.alphaValue = 0.02
      let shown = try await wait {
        window.displayIfNeeded()
        return (library.probePreviewPixels?.decoded.width ?? 0) > 160 && pictureRows(library) >= 4
      }
      check(shown, "opening \(opening): preview \(library.probePreviewPixels?.decoded.width ?? 0) pixels wide, \(pictureRows(library)) rows with a picture")
      for _ in 0..<10 {
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
      }
      library.close()
      try await Task.sleep(for: .milliseconds(400))
      held.append(drawnPictures() ?? 0)
    }
    print(String(format: "drawn pictures: %.2f MiB before, then ", before) + held.map { String(format: "%.2f", $0) }.joined(separator: " "))
    check(held.max()! <= before + 1, String(format: "openings added %.2f MiB of drawn pictures", held.max()! - before))
    // The zone is the right one only if a picture that ImageIO surely draws shows up in it.
    let known = folder.appendingPathComponent("known.png"), last = held.last!
    write(drawn(1600, 1000, CGColorSpace.sRGB), .png, known)
    let kept = [912, 800, 700].compactMap { reference(known, $0) }
    let answer = drawnPictures()
    print(String(format: "zone after 3 pictures drawn by ImageIO: %.2f MiB", answer ?? -1))
    check(kept.count == 3 && (answer ?? 0) > last + 0.5, "the zone doesn't answer to a known drawing")
  }

  // MARK: The pictures

  static func reference(_ url: URL, _ side: Int) -> CGImage? {
    CGImageSourceCreateWithURL(url as CFURL, nil).flatMap {
      CGImageSourceCreateThumbnailAtIndex($0, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: side,
      ] as CFDictionary)
    }
  }

  static func pixels(_ image: CGImage) -> [UInt8] {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    bytes.withUnsafeMutableBytes { raw in
      let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                              space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
  }

  /// Stripes, a see-through corner and strong colours, so a wrong turn, colour space or alpha shows.
  static func drawn(_ width: Int, _ height: Int, _ space: CFString, bits: Int = 8, alpha: Bool = true) -> CGImage {
    let color = CGColorSpace(name: space)!, gray = color.model == .monochrome
    let info: CGImageAlphaInfo = gray ? .none : alpha ? .premultipliedLast : .noneSkipLast
    let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bits, bytesPerRow: 0, space: color, bitmapInfo: info.rawValue | order)!
    func fill(_ parts: [CGFloat], _ rect: CGRect) {
      context.setFillColor(CGColor(colorSpace: color, components: gray ? [parts[0], parts[3]] : parts)!)
      context.fill(rect)
    }
    let w = CGFloat(width), h = CGFloat(height)
    fill([0.9, 0.1, 0.2, 1], CGRect(x: 0, y: 0, width: w, height: h / 2))
    fill([0.1, 0.8, 0.3, 1], CGRect(x: 0, y: h / 2, width: w / 2, height: h / 2))
    fill([0.2, 0.3, 1, 0.5], CGRect(x: w / 2, y: h / 2, width: w / 4, height: h / 2))
    for x in stride(from: 0, to: width, by: 7) { fill([0.05, 0.05, 0.05, 1], CGRect(x: x, y: 0, width: 2, height: height / 3)) }
    return context.makeImage()!
  }

  static func write(_ image: CGImage, _ type: UTType, _ url: URL, _ more: [CFString: Any] = [:], frames: Int = 1) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil)!
    for _ in 0..<frames { CGImageDestinationAddImage(destination, image, more as CFDictionary) }
    precondition(CGImageDestinationFinalize(destination))
  }

  /// What a fixture must turn out to be when it is read back, or its case tests nothing.
  static func readBack(_ url: URL, _ image: CGImage, _ asked: [CFString: Any], frames: Int) -> Bool {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) == frames,
          let found = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
    let name = image.colorSpace?.name
    let profile = name == CGColorSpace.displayP3 ? (found[kCGImagePropertyProfileName] as? String)?.contains("P3") == true : true
    let model = found[kCGImagePropertyColorModel] as? String
    return found[kCGImagePropertyPixelWidth] as? Int == image.width && found[kCGImagePropertyPixelHeight] as? Int == image.height
      && found[kCGImagePropertyDepth] as? Int == image.bitsPerComponent && profile
      && model == (image.colorSpace?.model == .monochrome ? "Gray" : "RGB")
      && asked.allSatisfy { key, value in (found[key] as? NSNumber).map { abs($0.doubleValue - (value as! NSNumber).doubleValue) < 1 } == true }
  }

  /// The largest difference of one square of 16 x 16 pixels, on average over its pixels.
  static func worstTile(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> Double {
    var worst = 0.0
    for top in stride(from: 0, to: height, by: 16) {
      for left in stride(from: 0, to: width, by: 16) {
        var sum = 0, count = 0
        for y in top..<min(top + 16, height) {
          for at in (y * width + left) * 4..<(y * width + min(left + 16, width)) * 4 { sum += abs(Int(a[at]) - Int(b[at])); count += 1 }
        }
        worst = max(worst, Double(sum) / Double(count))
      }
    }
    return worst
  }

  static func pictures(_ folder: URL) throws {
    let photo = drawn(1600, 1000, CGColorSpace.sRGB, alpha: false)
    let cases: [(String, CGImage, UTType, [CFString: Any], Int)] = [
      ("see-through", drawn(1600, 1000, CGColorSpace.sRGB), .png, [:], 1),
      ("wide colours", drawn(1600, 1000, CGColorSpace.displayP3), .png, [:], 1),
      ("grey", drawn(1600, 1000, CGColorSpace.genericGrayGamma2_2), .png, [:], 1),
      ("16 bits", drawn(1600, 1000, CGColorSpace.sRGB, bits: 16), .png, [:], 1),
      ("photo", photo, .jpeg, [:], 1),
      ("tiff", photo, .tiff, [:], 1),
      ("heic", photo, .heic, [:], 1),
      ("turned photo", photo, .jpeg, [kCGImagePropertyOrientation: 6], 1),
      ("mirrored photo", photo, .jpeg, [kCGImagePropertyOrientation: 2], 1),
      ("odd shape", drawn(2001, 37, CGColorSpace.sRGB), .png, [:], 1),
      ("one pixel high", drawn(1500, 1, CGColorSpace.sRGB), .png, [:], 1),
      ("one pixel", drawn(1, 1, CGColorSpace.sRGB), .png, [:], 1),
      ("small", drawn(90, 61, CGColorSpace.sRGB), .png, [:], 1),
      ("animated", drawn(600, 400, CGColorSpace.sRGB, alpha: false), .gif, [:], 3),
      ("16 megapixels", drawn(4000, 4000, CGColorSpace.sRGB, alpha: false), .png, [:], 1),
      ("large", drawn(6000, 4000, CGColorSpace.sRGB, alpha: false), .png, [:], 1),
      ("cut off", photo, .png, [:], 1),
      ("cut off photo", photo, .jpeg, [:], 1),
    ]
    for (name, image, type, more, frames) in cases {
      let url = folder.appendingPathComponent(name + "." + type.preferredFilenameExtension!)
      write(image, type, url, more, frames: frames)
      check(readBack(url, image, more, frames: frames), "\(name): the made-up picture isn't what it claims to be")
      if name.hasPrefix("cut off") {
        let whole = try Data(contentsOf: url)
        try whole.prefix(whole.count / 2).write(to: url)
      }
      for side in [160, 912] {
        let own = LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: side), system = reference(url, side)
        if own == nil, system == nil, name.hasPrefix("cut off") { print("\(name) at \(side): no picture from either"); continue }
        guard let made = own, let wanted = system else {
          check(false, "\(name) at \(side): no picture from \(own == nil ? "the Library" : "ImageIO")")
          continue
        }
        // Three tries each, and the fastest: enough to see a slower way, not a benchmark.
        func fastest(_ work: () -> CGImage?) -> Double {
          (0..<3).map { _ in
            let start = ContinuousClock.now
            _ = work()
            return (ContinuousClock.now - start) / .milliseconds(1)
          }.min()!
        }
        let ownTime = fastest { LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: side) }, systemTime = fastest { reference(url, side) }
        guard made.width == wanted.width, made.height == wanted.height else {
          check(false, "\(name) at \(side): \(made.width) x \(made.height), ImageIO makes \(wanted.width) x \(wanted.height)")
          continue
        }
        let a = pixels(made), b = pixels(wanted)
        let mean = Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
        let tile = worstTile(a, b, width: made.width, height: made.height)
        print(String(format: "%@ at %d: mean difference %.2f of 255, %.1f ms, ImageIO %.1f ms, worst square %.1f", name, side, mean, ownTime, systemTime, tile))
        check(mean <= 3, String(format: "%@ at %d differs from ImageIO's by %.2f of 255", name, side, mean))
        check(tile <= 16, String(format: "%@ at %d: one square differs by %.1f of 255", name, side, tile))
      }
    }
  }
}
