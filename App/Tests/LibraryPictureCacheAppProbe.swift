import AppKit
import ClipCore
import ClipCoreTestSupport
import Darwin
import ImageIO
import IOSurface
import os
import UniformTypeIdentifiers

/// Opening the Library again and again adds nothing to the system's cache of drawn pictures and leaves no mapped pages
/// or surfaces behind, and its small
/// pictures look like the ones ImageIO makes. Synthetic pictures in a made-up store; prints sizes, never content.
@main @MainActor
enum LibraryPictureCacheAppProbe {
  static var passed = 0, missed: [String] = []

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { missed.append(what); print("MISS " + what) }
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
    try await demands(folder)
    try await pictures(folder)
    await uneven(folder)
    await fringes(folder)
    for what in missed { print("MISS " + what) } // once more: GitHub keeps only the last lines
    print("Library picture cache: \(passed) passed, \(missed.count) failed")
    if !missed.isEmpty { exit(1) }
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

  /// Memory that malloc doesn't know of, in MiB written to or swapped out: private pages without a tag, as `mmap` gives
  /// them to the Library's shrunk pictures, and surfaces, as its preview shows them. Nil when a query fails
  /// anywhere but at the end of the address space: part of a sum is no reading.
  static func outsideMalloc() -> (pages: Double, surfaces: Double)? {
    var pages = 0.0, surfaces = 0.0, regions = 0, at: mach_vm_address_t = 0, depth: natural_t = 0
    while true {
      var size: mach_vm_size_t = 0, info = vm_region_submap_info_64()
      var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_64>.size / MemoryLayout<natural_t>.size)
      let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: Int32.self, capacity: Int(count)) { mach_vm_region_recurse(mach_task_self_, &at, &size, &depth, $0, &count) }
      }
      if result == KERN_INVALID_ADDRESS, regions > 0 { return (pages, surfaces) }
      if result != KERN_SUCCESS { return nil }
      if info.is_submap != 0 { depth += 1; continue }
      regions += 1
      let used = (Double(info.pages_dirtied) + Double(info.pages_swapped_out)) * Double(getpagesize()) / 1_048_576
      if Int32(info.user_tag) == VM_MEMORY_IOSURFACE { surfaces += used } else if info.user_tag == 0, info.external_pager == 0 { pages += used }
      at += size
    }
  }

  /// The gauge has to see one kept picture of each kind, and see it go, or its silence means nothing.
  static func gauge() {
    guard let before = outsideMalloc() else { return check(false, "BAD baseline: the app's memory couldn't be read to its end") }
    let width = 912, height = 570, size = width * height * 4, mib = Double(size) / 1_048_576
    guard let kept = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), kept != MAP_FAILED,
          let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4]) else {
      return check(false, "no memory to try the gauge with")
    }
    memset(kept, 1, size)
    surface.lock(options: [], seed: nil)
    memset(surface.baseAddress, 1, surface.allocationSize)
    surface.unlock(options: [], seed: nil)
    let whileKept = outsideMalloc()
    munmap(kept, size)
    guard let with = whileKept, let without = outsideMalloc() else { return check(false, "BAD gauge: the app's memory couldn't be read to its end") }
    print(String(format: "gauge: a kept picture of %.2f MiB shows as %.2f of pages and %.2f of surfaces; pages after giving back %.2f",
                 mib, with.pages - before.pages, with.surfaces - before.surfaces, without.pages - before.pages))
    check(with.pages - before.pages > mib - 0.25, String(format: "kept pages show as %.2f of %.2f MiB", with.pages - before.pages, mib))
    check(with.surfaces - before.surfaces > mib - 0.25, String(format: "a kept surface shows as %.2f of %.2f MiB", with.surfaces - before.surfaces, mib))
    check(without.pages - before.pages < 0.25, String(format: "pages that were given back still show: %.2f MiB", without.pages - before.pages))
    withExtendedLifetime(surface) {}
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
    // The system makes the zone when it is first asked for; from here on a zone that isn't found is a failure.
    _ = malloc_default_purgeable_zone()
    guard let before = drawnPictures() else { return check(false, "no zone for drawn pictures") }
    // Once without pictures: what a first window costs is not what its pictures leave.
    let nothing = try makeTemporaryStoreDirectory("library-picture-cache-empty")
    defer { try? FileManager.default.removeItem(at: nothing) }
    let empty = try ClipStore(directory: nothing), first = LibraryWindow()
    first.show(store: empty, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {})
    first.activeWindow?.alphaValue = 0.02
    for _ in 0..<10 {
      first.activeWindow?.displayIfNeeded()
      try await Task.sleep(for: .milliseconds(100))
    }
    first.close()
    try await Task.sleep(for: .milliseconds(400))
    guard let base = outsideMalloc() else { return check(false, "BAD baseline: the app's memory couldn't be read to its end") }
    var held: [Double] = [], left: [(pages: Double, surfaces: Double)] = []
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
      guard let now = drawnPictures() else { return check(false, "opening \(opening): no zone for drawn pictures") }
      held.append(now)
      // Up to three seconds: a slow release is no leak.
      var most = (pages: Double.infinity, surfaces: Double.infinity), unread = false
      _ = try await wait(3) {
        guard let now = outsideMalloc() else { unread = true; return true }
        most = (now.pages - base.pages, now.surfaces - base.surfaces)
        return most.pages <= 1 && most.surfaces <= 1
      }
      if unread { return check(false, "BAD opening \(opening): the app's memory couldn't be read to its end") }
      left.append(most)
    }
    print("left by the openings, mapped pages and surfaces in MiB: " + left.map { String(format: "%.2f %.2f", $0.pages, $0.surfaces) }.joined(separator: ", "))
    check(left.allSatisfy { $0.pages <= 1 }, String(format: "closing left %.2f MiB of mapped pages", left.map(\.pages).max()!))
    check(left.allSatisfy { $0.surfaces <= 1 }, String(format: "closing left %.2f MiB of surfaces", left.map(\.surfaces).max()!))
    gauge()
    print(String(format: "drawn pictures: %.2f MiB before, then ", before) + held.map { String(format: "%.2f", $0) }.joined(separator: " "))
    check(held.max()! <= before + 1, String(format: "openings added %.2f MiB of drawn pictures", held.max()! - before))
    // The zone is the right one only if a picture that ImageIO surely draws shows up in it.
    let known = folder.appendingPathComponent("known.png"), last = held.last!
    write(drawn(1600, 1000, CGColorSpace.sRGB), .png, known)
    let kept = [912, 800, 700].compactMap { reference(known, $0) }
    guard let answer = drawnPictures() else { return check(false, "no zone after the known drawing") }
    print(String(format: "zone after 3 pictures drawn by ImageIO: %.2f MiB", answer))
    check(kept.count == 3 && answer > last + 0.5, "the zone doesn't answer to a known drawing")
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

  static func pictures(_ folder: URL) async throws {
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
        let own = await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: side), system = reference(url, side)
        if own == nil, system == nil, name.hasPrefix("cut off") { print("\(name) at \(side): no picture from either"); continue }
        guard let made = own, let wanted = system else {
          check(false, "\(name) at \(side): no picture from \(own == nil ? "the Library" : "ImageIO")")
          continue
        }
        // Three tries each, and the fastest: enough to see a slower way, not a benchmark.
        var ownTime = Double.infinity, systemTime = Double.infinity
        for _ in 0..<3 {
          let start = ContinuousClock.now
          _ = await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: side)
          let middle = ContinuousClock.now
          _ = reference(url, side)
          ownTime = min(ownTime, (middle - start) / .milliseconds(1))
          systemTime = min(systemTime, (ContinuousClock.now - middle) / .milliseconds(1))
        }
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

  /// Pixels wider than high, by their resolution or by the picture's own note: the size must be the one ImageIO corrects them to.
  static func uneven(_ folder: URL) async {
    let image = drawn(1600, 1000, CGColorSpace.sRGB, alpha: false), dots: [CFString: Any] = [kCGImagePropertyDPIWidth: 72, kCGImagePropertyDPIHeight: 144]
    for type in [UTType.png, .jpeg, .tiff] {
      let url = folder.appendingPathComponent("uneven." + type.preferredFilenameExtension!)
      write(image, type, url, dots)
      check(readBack(url, image, dots, frames: 1), "uneven \(type): the made-up picture isn't what it claims to be")
      let made = await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: 912), wanted = reference(url, 912)
      print("uneven \(type): \(made?.width ?? 0) x \(made?.height ?? 0), ImageIO \(wanted?.width ?? 0) x \(wanted?.height ?? 0)")
      check(made != nil && made?.width == wanted?.width && made?.height == wanted?.height, "uneven \(type): another shape than ImageIO's")
    }
  }

  /// Along a sharp see-through edge no colour may be stronger than its alpha: that shows as a bright fringe.
  static func fringes(_ folder: URL) async {
    let context = CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 1600, height: 500))
    context.setFillColor(CGColor(red: 1, green: 0.2, blue: 0, alpha: 1))
    for x in stride(from: 0, to: 1600, by: 90) { context.fill(CGRect(x: x, y: 500, width: 41, height: 400)) }
    let url = folder.appendingPathComponent("edges.png")
    write(context.makeImage()!, .png, url)
    for side in [160, 912] {
      guard let made = await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: side), made.bitsPerPixel == 32, let data = made.dataProvider?.data as Data? else {
        check(false, "sharp edge at \(side): no picture")
        continue
      }
      let little = made.bitmapInfo.contains(.byteOrder32Little), first = [.premultipliedFirst, .first].contains(made.alphaInfo)
      let alpha = first == little ? 3 : 0
      var over = 0, most = 0, clear = 0
      for y in 0..<made.height {
        for at in stride(from: y * made.bytesPerRow, to: y * made.bytesPerRow + made.width * 4, by: 4) {
          let strongest = Int((0..<4).filter { $0 != alpha }.map { data[data.startIndex + at + $0] }.max()!), solid = Int(data[data.startIndex + at + alpha])
          if solid < 255 { clear += 1 }
          if strongest > solid { over += 1; most = max(most, strongest - solid) }
        }
      }
      print("sharp edge at \(side): \(over) pixels stronger than their alpha, by \(most) at most; \(clear) see-through")
      check(clear > 0 && over == 0, "sharp edge at \(side): \(over) pixels stronger than their alpha, by \(most) at most")
    }
  }

  /// Reads the app's memory about every 0.2 ms on a thread of its own. `start` returns once the first reading is in.
  final class Sampler: Sendable {
    private struct State { var first = 0.0, most = 0.0, readings = 0, failed = false, running = true }
    private let state = OSAllocatedUnfairLock(initialState: State()), ready = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)

    private static func footprint() -> Double? {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
      let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
      }
      return result == KERN_SUCCESS && info.phys_footprint > 0 ? Double(info.phys_footprint) / 1_048_576 : nil
    }

    func start() {
      Thread.detachNewThread { [self] in
        var going = true
        while going {
          let now = Self.footprint()
          let (more, isFirst) = state.withLock { state -> (Bool, Bool) in
            if let now {
              if state.readings == 0 { state.first = now }
              state.most = max(state.most, now)
            } else { state.failed = true }
            state.readings += 1
            return (state.running, state.readings == 1)
          }
          if isFirst { ready.signal() }
          going = more
          usleep(200)
        }
        ended.signal()
      }
      ready.wait()
    }

    /// The most above the first reading, in MiB. Nil when a reading failed or there were too few to have seen the work.
    func finish() -> Double? {
      state.withLock { $0.running = false }
      ended.wait()
      return state.withLock { $0.failed || $0.readings < 5 ? nil : $0.most - $0.first }
    }
  }

  /// A small copy of a large picture needs about as much memory as ImageIO takes, and a request nobody waits for makes none.
  static func demands(_ folder: URL) async throws {
    let url = folder.appendingPathComponent("sixteen.png")
    write(drawn(4000, 4000, CGColorSpace.sRGB, alpha: false), .png, url)
    for side in [160, 912] {
      let ownPeak = Sampler(), systemPeak = Sampler()
      ownPeak.start()
      let made = await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: side), own = ownPeak.finish()
      systemPeak.start()
      let wanted = reference(url, side), system = systemPeak.finish()
      guard made != nil, wanted != nil, let own, let system else { check(false, "16 megapixels at \(side): no picture, or its memory couldn't be read"); continue }
      print(String(format: "16 megapixels at %d: %.1f MiB at most, ImageIO %.1f MiB", side, own, system))
      check(own <= system + 10, String(format: "16 megapixels at %d needs %.1f MiB, ImageIO %.1f", side, own, system))
    }

    func request() -> Task<CGImage?, Never> {
      Task.detached(priority: .userInitiated) { await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: 912) }
    }
    let late = await Task.detached { () -> CGImage? in
      withUnsafeCurrentTask { $0?.cancel() }
      return await LibraryViewModel.decodeRowThumbnail(at: url, maxPixelSize: 912)
    }.value
    check(late == nil, "a request cancelled before it began still made its picture")

    // One picture of this size takes some 200 ms to read.
    let admitted = request()
    try await Task.sleep(for: .milliseconds(30))
    admitted.cancel()
    let unwanted = await admitted.value
    check(unwanted == nil, "a request cancelled while its picture was read still made it")

    let busy = [request(), request()]
    try await Task.sleep(for: .milliseconds(20))
    let waiting = request()
    try await Task.sleep(for: .milliseconds(20))
    let cancelled = ContinuousClock.now
    waiting.cancel()
    let none = await waiting.value, took = (ContinuousClock.now - cancelled) / .milliseconds(1)
    var shown = 0
    for task in busy { if await task.value != nil { shown += 1 } }
    let bothTook = (ContinuousClock.now - cancelled) / .milliseconds(1)
    print(String(format: "a waiting request ended %.1f ms after its cancel, the two before it %.1f ms", took, bothTook))
    check(none == nil && shown == 2 && took < bothTook / 2,
          String(format: "a waiting request ended %.1f ms after its cancel, the two before it %.1f ms, %d of them with a picture", took, bothTook, shown))

    // Two at work and eight waiting: other work must still get its turn.
    let many = (0..<10).map { _ in request() }
    try await Task.sleep(for: .milliseconds(30))
    let asked = ContinuousClock.now
    let reached = await Task.detached(priority: .userInitiated) { ContinuousClock.now }.value
    let delay = (reached - asked) / .milliseconds(1)
    var all = 0
    for task in many { if await task.value != nil { all += 1 } }
    print(String(format: "other work began %.1f ms after it was asked for, beside ten requests; %d of them made their picture", delay, all))
    check(delay < 50 && all == 10, String(format: "ten requests held up other work for %.1f ms, %d made their picture", delay, all))
  }
}
