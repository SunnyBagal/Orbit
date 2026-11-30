import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Deterministic synthetic content. Everything here is generated; nothing comes
/// from a real clipboard.
public enum Synthetic {
  /// Deterministic pseudo-random bytes (SplitMix64), so fixtures are reproducible.
  public static func bytes(count: Int, seed: UInt64) -> Data {
    var state = seed &+ 0x9E37_79B9_7F4A_7C15
    var data = Data(count: count)
    data.withUnsafeMutableBytes { raw in
      let buffer = raw.bindMemory(to: UInt8.self)
      var index = 0
      while index < count {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        for shift in stride(from: 0, to: 64, by: 8) where index < count {
          buffer[index] = UInt8(truncatingIfNeeded: z >> UInt64(shift))
          index += 1
        }
      }
    }
    return data
  }

  /// Lorem-style text of roughly `length` characters, labelled with `seed` so items differ.
  public static func text(length: Int, seed: UInt64) -> String {
    let words = ["orbit", "alpha", "beta", "gamma", "delta", "notch", "panel", "tile", "row", "lorem", "ipsum"]
    var result = "synthetic-\(seed)"
    var i = Int(seed % 7)
    while result.count < length {
      result += " " + words[i % words.count]
      i += 3
    }
    return String(result.prefix(max(length, 1)))
  }

  public static func rtf(_ text: String) -> Data {
    Data(#"{\rtf1\ansi{\fonttbl\f0 Helvetica;}\f0\b "#.utf8) + Data(text.utf8) + Data("}".utf8)
  }

  public static func html(_ text: String) -> Data {
    Data("<meta charset=\"utf-8\"><b>\(text)</b>".utf8)
  }

  /// A `file://` URL reference to a path that need not exist.
  public static func fileURL(_ path: String) -> Data {
    Data(URL(fileURLWithPath: path).absoluteString.utf8)
  }

  public enum ImageFormat: String, Sendable, Codable {
    case png, jpeg, tiff, heic, gif

    var utType: UTType {
      switch self {
      case .png: .png
      case .jpeg: .jpeg
      case .tiff: .tiff
      case .heic: .heic
      case .gif: .gif
      }
    }
  }

  /// Encodes a deterministic gradient-and-noise image. `frames` > 1 only for GIF.
  public static func image(width: Int, height: Int, format: ImageFormat, seed: UInt64, frames: Int = 1) -> Data {
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, format.utType.identifier as CFString, max(frames, 1), nil) else {
      fatalError("ImageIO cannot encode \(format)")
    }
    for frame in 0..<max(frames, 1) {
      CGImageDestinationAddImage(destination, cgImage(width: width, height: height, seed: seed &+ UInt64(frame)), nil)
    }
    guard CGImageDestinationFinalize(destination) else { fatalError("ImageIO failed to finalize \(format)") }
    return output as Data
  }

  public static func cgImage(width: Int, height: Int, seed: UInt64) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let hue = CGFloat(seed % 360) / 360
    let colors = [
      CGColor(red: hue, green: 0.3, blue: 1 - hue, alpha: 1),
      CGColor(red: 1 - hue, green: 0.8, blue: hue, alpha: 1),
    ] as CFArray
    let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
    // A few deterministic blocks so encoders can't compress the whole image away.
    var state = seed
    for _ in 0..<16 {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      let x = Int(state % UInt64(max(width, 1)))
      let y = Int((state >> 20) % UInt64(max(height, 1)))
      context.setFillColor(CGColor(gray: CGFloat(state >> 56) / 255, alpha: 1))
      context.fill(CGRect(x: x, y: y, width: max(width / 10, 1), height: max(height / 10, 1)))
    }
    return context.makeImage()!
  }

  /// Pixel size and type as ImageIO reads them from the header (no full decode).
  public static func imageInfo(_ data: Data) -> (width: Int, height: Int, type: String, frames: Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let type = CGImageSourceGetType(source) as String?,
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = props[kCGImagePropertyPixelWidth] as? Int,
          let height = props[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    return (width, height, type, CGImageSourceGetCount(source))
  }

  /// Decodes both images and compares every pixel, for lossless-conversion checks.
  public static func pixelsEqual(_ a: Data, _ b: Data) -> Bool {
    func pixels(_ data: Data) -> (Int, Int, [UInt8])? {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
      let width = image.width, height = image.height
      var buffer = [UInt8](repeating: 0, count: width * height * 4)
      let drawn: Bool = buffer.withUnsafeMutableBytes { raw in
        guard let context = CGContext(
          data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
      }
      return drawn ? (width, height, buffer) : nil
    }
    guard let pa = pixels(a), let pb = pixels(b) else { return false }
    return pa.0 == pb.0 && pa.1 == pb.1 && pa.2 == pb.2
  }
}
