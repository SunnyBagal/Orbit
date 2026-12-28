import Foundation
import ImageIO

/// The largest picture Orbit decodes or converts, in width times height. A larger one is kept and pasted as it came,
/// and shows as a plain tile. Every decode of a clip asks here first. It reads the picture's header only.
public enum PictureLimit {
  /// Room for a phone's 200-megapixel photo. ImageIO took 0.8 to 1.5 GB to convert one that large, and about twice that
  /// for 400 megapixels.
  public static let pixels = 200_000_000

  public static func allows(_ source: CGImageSource) -> Bool {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, uncached) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else { return false }
    return allows(width: width, height: height)
  }

  public static func allows(_ data: Data) -> Bool {
    let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
    return CGImageSourceCreateWithData(data as CFData, uncached).map(allows) == true
  }

  static func allows(width: Int, height: Int) -> Bool {
    let (area, isTooMuch) = width.multipliedReportingOverflow(by: height)
    return width > 0 && height > 0 && !isTooMuch && area <= pixels
  }
}

enum ImageProcessor {
  struct Image {
    let type: String
    let data: Data
    let width: Int
    let height: Int

    var title: String {
      let format = type.split(separator: ".").last?.uppercased() ?? "Image"
      let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
      return "Image · \(width)×\(height) · \(format) · \(size)"
    }
  }

  static func prepare(type: String, data: Data) -> Image? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
    if type != PasteboardTypes.tiff || !PictureLimit.allows(width: width, height: height) {
      return Image(type: type, data: data, width: width, height: height)
    }

    // ImageIO inherits the source properties, including the colour profile. Avoid
    // drawing through a new colour space when transcoding TIFF pixels to PNG.
    // The PNG gets all its room at the start: four parts for each pixel at the file's depth, one byte more for each
    // row, and a megabyte for the profile. Growing bit by bit it would leave its smaller blocks behind, and malloc
    // keeps them. Room that isn't written to costs no memory; with too little the PNG only grows.
    let bytes = min(4, max(1, ((properties[kCGImagePropertyDepth] as? Int ?? 8) + 7) / 8))
    let output = NSMutableData(capacity: height * (width * 4 * bytes + 1) + 1_048_576) ?? NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, PasteboardTypes.png as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return Image(type: PasteboardTypes.png, data: output as Data, width: width, height: height)
  }

  static func thumbnail(from url: URL) -> Data? {
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions), PictureLimit.allows(source) else { return nil }
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCache: false,
      kCGImageSourceThumbnailMaxPixelSize: 256,
    ] as CFDictionary
    guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, PasteboardTypes.png as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImage(destination, thumbnail, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
  }
}
