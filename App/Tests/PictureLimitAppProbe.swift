import AppKit
import ClipCore
import ClipCoreTestSupport
import ImageIO

/// A picture larger than Orbit decodes: it pastes as it came, and the previews show none. One just below still shows.
/// Pictures of one colour in a made-up store, a private pasteboard and no window.
@main @MainActor
enum PictureLimitAppProbe {
  static var passed = 0, failures = 0

  static func check(_ ok: Bool, _ what: String) {
    if ok { passed += 1 } else { failures += 1; print("MISS " + what) }
  }
  static func wait(_ seconds: Double = 20, _ done: () -> Bool) async -> Bool {
    let end = ContinuousClock.now + .seconds(seconds)
    while !done(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(10)) }
    return done()
  }

  static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }

  /// 1 bit per pixel, so it is made quickly.
  static func picture(_ type: String, _ width: Int, _ height: Int) -> Data {
    let row = (width + 7) / 8, output = NSMutableData()
    let image = CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: row, space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGBitmapInfo(rawValue: 0), provider: CGDataProvider(data: Data(count: row * height) as CFData)!, decode: nil,
                        shouldInterpolate: false, intent: .defaultIntent)!
    let destination = CGImageDestinationCreateWithData(output, type as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return output as Data
  }

  static func main() async throws {
    try requireOrbitGuard()
    setvbuf(stdout, nil, _IONBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let folder = try makeTemporaryStoreDirectory("picture-limit-app-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let suite = "orbit-picture-limit-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let width = 20_000, most = PictureLimit.pixels / width
    var count = 0
    func add(_ type: String, _ height: Int) throws -> (ItemID, Data) {
      count += 1
      let data = picture(type, width, height)
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: count, [(type, .bytes(data))]), context: CaptureContext()) else { throw CocoaError(.coderInvalidValue) }
      return (id, data)
    }
    let above = [try add(PasteboardTypes.png, most + 1), try add(PasteboardTypes.tiff, most + 1)], below = try add(PasteboardTypes.png, most)

    for (id, data) in above {
      let summary = try store.summary(id), type = NSPasteboard.PasteboardType(summary.title.contains("TIFF") ? PasteboardTypes.tiff : PasteboardTypes.png)
      guard let item = try Paster.pasteboardItems(for: store.writePlan(for: id, mode: .normal)).first else { throw CocoaError(.coderInvalidValue) }
      check(item.types.filter { [.png, .tiff].contains($0) } == [type], "\(type.rawValue): only the kind that came is offered, not \(item.types.map(\.rawValue))")
      let board = NSPasteboard.withUniqueName()
      board.clearContents()
      check(board.writeObjects([item]) && board.data(forType: type) == data, "\(type.rawValue): and it pastes byte for byte")
      board.releaseGlobally()
      let loaded = PreviewPopover.load(store: store, id: id, pixels: NSSize(width: 800, height: 600))
      if case .unavailable = loaded.contents { check(loaded.metadata != nil, "\(type.rawValue): the preview still has its facts") } else { check(false, "\(type.rawValue): the preview shows no picture") }
    }
    guard let item = try Paster.pasteboardItems(for: store.writePlan(for: below.0, mode: .normal)).first else { throw CocoaError(.coderInvalidValue) }
    check(item.types.contains(.png) && item.types.contains(.tiff), "at the limit both kinds are offered")
    if case .image = PreviewPopover.load(store: store, id: below.0, pixels: NSSize(width: 800, height: 600)).contents { check(true, "") } else { check(false, "at the limit the preview shows it") }

    let model = LibraryViewModel(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    model.reloadAll()
    check(await wait { model.items.count == 3 }, "the Library lists all three")
    for (id, shows) in [(above[0].0, false), (above[1].0, false), (below.0, true)] {
      guard let clip = model.items.first(where: { $0.id == id }) else { continue }
      model.selectItem(clip)
      _ = await wait { model.isLoadingDetail }
      check(await wait { !model.isLoadingDetail && (model.selectedImagePreview != nil) == shows }, "the Library's preview \(shows ? "shows the one at the limit" : "ends without a picture")")
      let look = QuickLookOverlay(item: clip, store: store, palette: .current(history: true), hint: nil)
      let zoom = descendants(look).compactMap { $0 as? ZoomableImageView }.first
      func hasPicture() -> Bool { (zoom?.accessibilityValue() as? String) != "No image" }
      _ = await wait(shows ? 20 : 3) { hasPicture() }
      check(zoom != nil && hasPicture() == shows, "Quick Look \(shows ? "shows the one at the limit" : "stays empty")")
    }
    print("CHECKS \(passed) passed, \(failures) missed")
    guard failures == 0 else { exit(1) }
    print("PASS pictures above the limit are kept, pasted and never decoded")
  }
}
