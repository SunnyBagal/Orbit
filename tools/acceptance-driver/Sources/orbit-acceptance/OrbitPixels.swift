import AppKit
import DriverCore
import ScreenCaptureKit

/// Rendered pixels of one of Orbit's panels (A026, A027). The panels show clipboard history, so the
/// pixels stay in this process's memory: callers turn them into luminance or colour averages at once,
/// and nothing here writes, encodes or keeps an image. Needs Screen Recording for the
/// terminal; the driver only checks for it and never asks for it.
@MainActor
enum OrbitPixels {
  struct Pixels {
    let rgba: [UInt8]
    let width: Int
    let height: Int
    /// Pixels per point.
    let scale: CGFloat
  }

  private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CGImage?
    private var finished = false
    func finish(_ value: CGImage?) {
      lock.lock()
      image = value
      finished = true
      lock.unlock()
    }
    var done: Bool {
      lock.lock()
      defer { lock.unlock() }
      return finished
    }
    var result: CGImage? {
      lock.lock()
      defer { lock.unlock() }
      return image
    }
  }

  static var allowed: Bool { CGPreflightScreenCaptureAccess() }

  /// The window of `pid` drawn at `frame` (global top-left points), as sRGB RGBA8 pixels.
  static func capture(pid: pid_t, frame: CGRect) -> Pixels? {
    guard allowed else { return nil }
    let box = Box()
    SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
      let window = content?.windows.first { window in
        window.owningApplication?.processID == pid && abs(window.frame.minX - frame.minX) <= 2
          && abs(window.frame.minY - frame.minY) <= 2 && abs(window.frame.width - frame.width) <= 2
          && abs(window.frame.height - frame.height) <= 2
      }
      guard let window else { return box.finish(nil) }
      let filter = SCContentFilter(desktopIndependentWindow: window)
      let configuration = SCStreamConfiguration()
      let scale = CGFloat(filter.pointPixelScale)
      configuration.width = Int(filter.contentRect.width * scale)
      configuration.height = Int(filter.contentRect.height * scale)
      configuration.colorSpaceName = CGColorSpace.sRGB
      configuration.showsCursor = false
      SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, _ in box.finish(image) }
    }
    guard wait(5.0, until: { box.done }), let image = box.result else { return nil }
    return pixels(image, pointWidth: frame.width)
  }

  private static func pixels(_ image: CGImage, pointWidth: CGFloat) -> Pixels? {
    let width = image.width
    let height = image.height
    guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { return nil }
    return Pixels(rgba: rgba, width: width, height: height, scale: CGFloat(width) / max(pointWidth, 1))
  }

  /// Average red, green and blue (0–255) in `rect` (points, relative to the window's top-left).
  static func mean(_ pixels: Pixels, in rect: CGRect) -> TileColour.RGB? {
    let scaled = CGRect(x: rect.minX * pixels.scale, y: rect.minY * pixels.scale,
                        width: rect.width * pixels.scale, height: rect.height * pixels.scale)
    return TileColour.mean(rgba: pixels.rgba, width: pixels.width, height: pixels.height, in: scaled)
  }

  /// Luminances in `rect` (points, relative to the window's top-left).
  static func luminances(_ pixels: Pixels, in rect: CGRect) -> [Double] {
    let scaled = CGRect(x: rect.minX * pixels.scale, y: rect.minY * pixels.scale,
                        width: rect.width * pixels.scale, height: rect.height * pixels.scale)
    return Luminance.values(rgba: pixels.rgba, width: pixels.width, height: pixels.height, in: scaled)
  }
}
