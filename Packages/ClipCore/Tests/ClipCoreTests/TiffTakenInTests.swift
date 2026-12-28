import ClipCoreTestSupport
import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import ClipCore

/// A copied TIFF is stored as PNG, and stored pictures are found by their hash. However much room the PNG gets while
/// it is written, its bytes are the ones it gets when it grows from nothing. Noise, made here.
@Suite("A TIFF taken in keeps its bytes")
struct TiffTakenInTests {
  static func image(gray: Bool = false, alpha: Bool = false, bits: Int = 8, seed: UInt64 = 5) throws -> CGImage {
    let width = 211, height = 97, parts = (gray ? 1 : 3) + (alpha ? 1 : 0), row = width * parts * bits / 8
    let provider = try #require(CGDataProvider(data: Synthetic.bytes(count: row * height, seed: seed) as CFData))
    let space = try #require(CGColorSpace(name: gray ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.displayP3))
    let order = bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0
    return try #require(CGImage(
      width: width, height: height, bitsPerComponent: bits, bitsPerPixel: parts * bits, bytesPerRow: row, space: space,
      bitmapInfo: CGBitmapInfo(rawValue: (alpha ? CGImageAlphaInfo.last : .none).rawValue | order), provider: provider,
      decode: nil, shouldInterpolate: false, intent: .defaultIntent))
  }

  static func tiff(_ images: [CGImage], _ facts: [CFString: Any] = [:]) throws -> Data {
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, T.tiff as CFString, images.count, nil))
    for image in images { CGImageDestinationAddImage(destination, image, facts as CFDictionary) }
    try #require(CGImageDestinationFinalize(destination))
    return output as Data
  }

  /// The PNG that grows from nothing.
  static func grown(_ tiff: Data) throws -> Data {
    let output = NSMutableData()
    let source = try #require(CGImageSourceCreateWithData(tiff as CFData, [kCGImageSourceShouldCache: false] as CFDictionary))
    let destination = try #require(CGImageDestinationCreateWithData(output, T.png as CFString, 1, nil))
    CGImageDestinationAddImageFromSource(destination, source, 0, nil)
    try #require(CGImageDestinationFinalize(destination))
    return output as Data
  }

  static func kinds() throws -> [(String, Data)] {
    try [
      ("colour, 8 bits", tiff([image()])),
      ("colour, 16 bits", tiff([image(bits: 16)])),
      ("see-through, 8 bits", tiff([image(alpha: true)])),
      ("see-through, 16 bits", tiff([image(alpha: true, bits: 16)])),
      ("grey, 8 bits", tiff([image(gray: true)])),
      ("grey, 16 bits", tiff([image(gray: true, bits: 16)])),
      ("turned, with a resolution", tiff([image()], [kCGImagePropertyOrientation: 6, kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144])),
      ("two pages", tiff([image(), image(seed: 6)])),
    ]
  }

  @Test("the PNG is byte for byte the one that grows from nothing, in every kind")
  func bytes() throws {
    for (name, tiff) in try Self.kinds() {
      let taken = try #require(ImageProcessor.prepare(type: T.tiff, data: tiff), "\(name)")
      #expect(taken.type == T.png, "\(name)")
      #expect(try taken.data == Self.grown(tiff), "\(name)")
    }
  }

  @Test("a clip taken in as TIFF is found again by that PNG")
  func found() throws {
    let store = try freshStore(), clock = Clock()
    for (name, tiff) in try Self.kinds().dropLast() {
      let id = try #require(store.copy([(T.tiff, .bytes(tiff))], clock: clock).0.itemID, "\(name)")
      #expect(try store.copy([(T.png, .bytes(Self.grown(tiff)))], clock: clock).0 == .merged(id), "\(name)")
    }
  }
}
