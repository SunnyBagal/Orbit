import AppKit
import QuartzCore

/// Resolution-demand edge cases of ZoomableImageView, as the Library owner drives it
/// (1200 px first downsample, re-decodes capped at 2880 px). Synthetic images only.
@main
@MainActor
enum ZoomableImageResolutionAppProbe {
  struct Failure: Error { let message: String }

  static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
    if !value() { throw Failure(message: message) }
  }

  static func image(_ width: Int, _ height: Int) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(NSColor.systemTeal.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verify()
      print("Zoomable image resolution: same-size reselect, capped retirement, small-image fit, deallocation passed.")
    } catch {
      print("Zoomable image resolution probe failed: \(error)")
      exit(1)
    }
  }

  static func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }

  static func verify() async throws {
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 600, height: 400),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    defer { window.orderOut(nil); window.contentView = nil }
    let view = ZoomableImageView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
    window.contentView = view
    guard let scroll = view.subviews.compactMap({ $0 as? NSScrollView }).first else {
      throw Failure(message: "Missing native scroll view")
    }
    let actual = 1 / window.backingScaleFactor
    var requests: [Int] = []
    view.onNeedsResolution = { requests.append($0) }
    let size = CGSize(width: 4000, height: 2000)

    // 1. Item A zoomed to actual pixels, original supplied. The user selects item B with the
    //    same dimensions; the owner supplies B's first downsample and resets to fit (the
    //    documented contract). Zooming B to actual pixels must ask for B's original again.
    view.setImage(image(1200, 600), pixelSize: size)
    view.resetToFit()
    try await settle()
    scroll.setMagnification(actual, centeredAt: NSPoint(x: 2000, y: 1000))
    try await settle()
    try require(requests == [4000], "A: expected one original request, got \(requests)")
    view.setImage(image(4000, 2000), pixelSize: size)
    view.setImage(image(1200, 600), pixelSize: size) // B's first downsample, same dimensions
    view.resetToFit()
    try await settle()
    requests.removeAll()
    scroll.setMagnification(actual, centeredAt: NSPoint(x: 2000, y: 1000))
    try await settle()
    try require(requests == [4000], "B: zooming a same-size reselection did not request its original, got \(requests)")

    // 2. Capped owner: a 6000 px original, zoom delivers the 2880 px cap. Returning to fit
    //    must ask for a smaller copy so the ~20 MB zoom bitmap does not stay resident.
    let big = CGSize(width: 6000, height: 4000)
    view.setImage(image(1200, 800), pixelSize: big)
    try await settle()
    requests.removeAll()
    scroll.setMagnification(actual, centeredAt: NSPoint(x: 3000, y: 2000))
    try await settle()
    try require(requests == [6000], "Capped: expected a 6000 px request, got \(requests)")
    view.setImage(image(2880, 1920), pixelSize: big) // owner honours its 2880 px cap
    view.resetToFit()
    try await settle()
    try require(requests.count == 2 && requests[1] < 2880,
                "Capped: returning to fit kept the 2880 px zoom bitmap (requests \(requests))")

    // 3. A small original that the first decode already delivered whole must not be decoded
    //    again just because the fit is a little smaller than the image.
    let small = CGSize(width: 1000, height: 800)
    window.setContentSize(NSSize(width: 300, height: 240))
    view.setImage(image(1000, 800), pixelSize: small)
    view.layoutSubtreeIfNeeded()
    requests.removeAll()
    try await settle()
    try require(requests.isEmpty, "Small: a whole small original was re-decoded at fit (requests \(requests))")
    view.setImage(nil, pixelSize: .zero)

    // 4. No retain cycle through the scroll/click closures, the debounce task or the
    //    accessibility custom actions: a detached, zoomed view with a pending request deallocates.
    weak var released: ZoomableImageView?
    do {
      let host = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
      window.contentView = host
      let temp = ZoomableImageView(frame: host.bounds)
      host.addSubview(temp)
      temp.onNeedsResolution = { _ in }
      temp.setImage(image(1200, 600), pixelSize: size)
      _ = temp.accessibilityPerformIncrement()
      released = temp
      temp.removeFromSuperview()
    }
    window.contentView = nil
    try await settle()
    try require(released == nil, "ZoomableImageView leaked after removal")
  }
}
