import Foundation
import ImageIO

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
    if type != PasteboardTypes.tiff {
      return Image(type: type, data: data, width: width, height: height)
    }

    // ImageIO inherits the source properties, including the colour profile. Avoid
    // drawing through a new colour space when transcoding TIFF pixels to PNG.
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, PasteboardTypes.png as CFString, 1, nil) else {
      return nil
    }
    CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return Image(type: PasteboardTypes.png, data: output as Data, width: width, height: height)
  }

  static func thumbnail(from url: URL) -> Data? {
    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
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
