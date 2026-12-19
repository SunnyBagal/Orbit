import AppKit
import QuartzCore

/// Synthetic images and directly delivered events only; no clipboard or global input.
@main
@MainActor
enum ZoomableImageAppProbe {
  struct Failure: Error { let message: String }

  static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw Failure(message: message) }
  }

  static func image(width: Int = 1200, height: Int = 600) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(NSColor.windowBackgroundColor.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verify()
      print("Zoomable image: fit, bounds, pointer anchoring, smart magnify, keyboard/pan, resize, resolution and release passed.")
    } catch {
      print("Zoomable image probe failed: \(error)")
      exit(1)
    }
  }

  static func verify() async throws {
    let waitingForLayout = ZoomableImageView(frame: .zero)
    var prematureRequests: [Int] = []
    waitingForLayout.onNeedsResolution = { prematureRequests.append($0) }
    waitingForLayout.setImage(image(), pixelSize: CGSize(width: 4000, height: 2000))
    try await Task.sleep(for: .milliseconds(200))
    try require(prematureRequests.isEmpty, "Unattached zero-sized view requested full-resolution pixels")
    waitingForLayout.setImage(nil, pixelSize: .zero)

    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    defer { window.orderOut(nil); window.contentView = nil }
    let view = ZoomableImageView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    window.contentView = view
    view.cornerRadius = 12
    view.setImage(image(), pixelSize: CGSize(width: 4000, height: 2000))
    view.layoutSubtreeIfNeeded()
    guard let scroll = view.subviews.compactMap({ $0 as? NSScrollView }).first else {
      throw Failure(message: "Missing native scroll view")
    }
    try require(scroll.documentView?.layer?.contents != nil, "Image contents missing after load")
    let actual = 1 / window.backingScaleFactor
    let fit = min(actual, 600.0 / 4000.0, 400.0 / 2000.0)
    try require(abs(scroll.magnification - fit) < 0.001, "Image did not fit on load")
    try require(!scroll.hasHorizontalScroller && !scroll.hasVerticalScroller, "Scrollers visible at fit")
    try require(view.accessibilityRole() == .image, "Missing image accessibility role")
    try require(view.accessibilityValue() is String, "Missing accessible zoom level")
    try require(window.makeFirstResponder(view), "Image cannot receive keyboard focus")

    let point = NSPoint(x: 210, y: 160)
    let event = NSEvent.mouseEvent(with: .leftMouseDown, location: view.convert(point, to: nil),
                                   modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    scroll.scrollerStyle = .legacy // Simulate a delayed preferred-style notification.
    try require(scroll.scrollerStyle == .overlay, "Canvas accepted layout-shifting legacy scrollers")
    let before = scroll.contentView.convert(event.locationInWindow, from: nil)
    scroll.smartMagnify(with: event)
    try await Task.sleep(for: .milliseconds(250))
    try require(abs(scroll.magnification - actual) < 0.001, "Smart magnify did not reach actual pixels")
    let after = scroll.contentView.convert(event.locationInWindow, from: nil)
    try require(hypot(before.x - after.x, before.y - after.y) < 2, "Zoom moved the pointer's image coordinate: \(before) -> \(after), viewport \(scroll.frame), bounds \(scroll.contentView.bounds)")
    scroll.smartMagnify(with: event)
    try await Task.sleep(for: .milliseconds(250))
    try require(abs(scroll.magnification - fit) < 0.001, "Smart magnify did not return to fit")

    scroll.setMagnification(scroll.maxMagnification * 2, centeredAt: .zero)
    try require(scroll.magnification <= scroll.maxMagnification, "Maximum magnification exceeded")
    scroll.magnification = scroll.minMagnification / 2
    try require(scroll.magnification >= scroll.minMagnification, "Minimum magnification exceeded")
    view.resetToFit()
    window.setContentSize(NSSize(width: 400, height: 300))
    view.layoutSubtreeIfNeeded()
    try require(abs(scroll.magnification - 0.1) < 0.001, "Resize at fit did not refit")

    func key(_ text: String, code: UInt16, modifiers: NSEvent.ModifierFlags = .command) {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                   timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                   characters: text, charactersIgnoringModifiers: text,
                                   isARepeat: false, keyCode: code)!
      view.keyDown(with: event)
    }
    key("+", code: 24)
    try require(scroll.magnification > scroll.minMagnification, "Command-plus did not zoom")
    let zoom = scroll.magnification
    window.setContentSize(NSSize(width: 450, height: 320))
    view.layoutSubtreeIfNeeded()
    try require(abs(scroll.magnification - zoom) < 0.001, "Resize while zoomed reset magnification")
    key("-", code: 27)
    key("0", code: 29)
    try require(abs(scroll.magnification - scroll.minMagnification) < 0.001, "Command-0 did not fit")

    var requests: [Int] = []
    view.onNeedsResolution = { requests.append($0) }
    scroll.setMagnification(actual, centeredAt: NSPoint(x: 2000, y: 1000))
    let origin = scroll.contentView.bounds.origin
    key("", code: 124, modifiers: [])
    try require(scroll.contentView.bounds.origin.x > origin.x, "Keyboard pan did not move the zoomed image")
    try await Task.sleep(for: .milliseconds(250))
    try require(requests == [4000], "Expected one debounced original-resolution request, got \(requests), zoom \(scroll.magnification)")
    let oldZoom = scroll.magnification
    let oldBounds = scroll.contentView.bounds
    view.setImage(image(width: 2000, height: 1000), pixelSize: CGSize(width: 4000, height: 2000))
    try require(abs(scroll.magnification - oldZoom) < 0.001 && scroll.contentView.bounds == oldBounds,
                "Resolution replacement changed the viewport")
    try await Task.sleep(for: .milliseconds(250))
    try require(requests.count == 1, "Identical outstanding resolution request repeated")
    view.setImage(image(width: 4000, height: 2000), pixelSize: CGSize(width: 4000, height: 2000))
    view.resetToFit()
    let fitPixels = Int(ceil(4000 * scroll.minMagnification * window.backingScaleFactor))
    try await Task.sleep(for: .milliseconds(250))
    try require(requests == [4000, fitPixels], "Returning to fit did not request retirement of the full-resolution image")
    view.setImage(image(width: fitPixels, height: fitPixels / 2), pixelSize: CGSize(width: 4000, height: 2000))
    view.setImage(nil, pixelSize: .zero)
    try require(scroll.documentView?.layer?.contents == nil, "Nil image retained layer contents")
    try await Task.sleep(for: .milliseconds(250))
    try require(requests.count == 2, "A stale resolution request fired after image release")

    // A provider release callback proves that nil drops the actual image bytes,
    // rather than merely hiding the image or retaining it in another field.
    let witness = ImageReleaseWitness()
    autoreleasepool { view.setImage(releasableImage(witness), pixelSize: CGSize(width: 16, height: 8)) }
    try require(!witness.released, "Image provider was not retained while displayed")
    view.setImage(nil, pixelSize: .zero)
    CATransaction.flush()
    for _ in 0..<20 where !witness.released {
      try await Task.sleep(for: .milliseconds(20))
    }
    try require(witness.released, "Image provider bytes were retained after nil")
    try require(view.accessibilityValue() as? String == "No image", "Empty accessibility state not updated")

    view.setImage(image(width: 100, height: 50), pixelSize: CGSize(width: 100, height: 50))
    try require(abs(scroll.magnification - actual) < 0.001, "Small image enlarged beyond actual pixels at fit")
    try require(abs(scroll.contentView.bounds.midX - 50) < 1 && abs(scroll.contentView.bounds.midY - 25) < 1,
                "Small image not centered in the clip view")
    try require(view.accessibilityCustomActions()?.count == 8, "Missing accessible zoom/pan actions")
    try require(view.accessibilityPerformIncrement(), "Accessible zoom-in did not act")
    try require(scroll.magnification > actual, "Accessible zoom-in did not magnify")
    view.setImage(nil, pixelSize: .zero)
    try require(!view.accessibilityPerformIncrement(), "Accessible zoom available without an image")
  }

  private static func releasableImage(_ witness: ImageReleaseWitness) -> CGImage {
    let count = 16 * 8 * 4
    let pixels = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
    pixels.initializeMemory(as: UInt8.self, repeating: 0, count: count)
    let provider = CGDataProvider(dataInfo: Unmanaged.passRetained(witness).toOpaque(),
                                  data: pixels, size: count, releaseData: { info, pixels, _ in
      Unmanaged<ImageReleaseWitness>.fromOpaque(info!).takeRetainedValue().markReleased()
      UnsafeMutableRawPointer(mutating: pixels).deallocate()
    })!
    return CGImage(width: 16, height: 8, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 16 * 4,
                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
  }
}

private final class ImageReleaseWitness: @unchecked Sendable {
  private let lock = NSLock()
  private var didRelease = false
  var released: Bool { lock.withLock { didRelease } }
  func markReleased() { lock.withLock { didRelease = true } }
}
