import ClipCoreTestSupport
import Foundation
import ImageIO
import Testing

@testable import ClipCore

/// Pictures of one colour, made here. The large ones are 1 bit per pixel, so making them is quick.
@Suite("Pictures above the size limit", .serialized)
struct PictureLimitTests {
  static func picture(_ type: String, width: Int, height: Int) throws -> Data {
    let row = (width + 7) / 8
    let provider = try #require(CGDataProvider(data: Data(count: row * height) as CFData))
    let image = try #require(CGImage(
      width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: row,
      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
      decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, type as CFString, 1, nil))
    // 5 is LZW, so an empty TIFF is small.
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]] as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return output as Data
  }

  /// One row more than fits.
  static let width = 20_000
  static let height = PictureLimit.pixels / width + 1

  static func onDisk(_ data: Data) throws -> URL {
    let url = try makeTemporaryStoreDirectory("picture-limit").appendingPathComponent("picture")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    return url
  }

  @Test("the limit counts width times height, without overflow")
  func counts() {
    #expect(PictureLimit.allows(width: PictureLimit.pixels, height: 1))
    #expect(!PictureLimit.allows(width: PictureLimit.pixels, height: 2))
    #expect(!PictureLimit.allows(width: .max, height: .max))
    #expect(!PictureLimit.allows(width: 0, height: 5))
    for (width, height) in [(6016, 3384), (7680, 4320), (11_648, 8736)] {
      #expect(PictureLimit.allows(width: width, height: height), "a 6K and an 8K screen and a photo of 100 megapixels")
    }
    #expect(!PictureLimit.allows(Data("no picture".utf8)))
  }

  @Test("a picture above it gets no thumbnail, and one at the limit does")
  func thumbnails() throws {
    let above = try Self.onDisk(Self.picture(T.png, width: Self.width, height: Self.height))
    defer { try? FileManager.default.removeItem(at: above.deletingLastPathComponent()) }
    #expect(ImageProcessor.thumbnail(from: above) == nil)
    let at = try Self.onDisk(Self.picture(T.png, width: Self.width, height: Self.height - 1))
    defer { try? FileManager.default.removeItem(at: at.deletingLastPathComponent()) }
    #expect(ImageProcessor.thumbnail(from: at) != nil)
  }

  @Test("a copied TIFF above it is kept byte for byte, and one of 100 megapixels still becomes a PNG")
  func copies() async throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let clock = Clock(), large = try Self.picture(T.tiff, width: Self.width, height: Self.height)
    let id = try #require(store.copy([(T.tiff, .bytes(large))], clock: clock).0.itemID)
    let summary = try store.summary(id)
    #expect(summary.panel == .images)
    #expect(summary.title.contains("\(Self.width)×\(Self.height)"))
    #expect(try store.exportableImage(for: id)?.data == large)
    #expect(try store.writePlan(for: id, mode: .normal).items.first?[T.tiff] == .data(large))
    try await store.drainBackgroundWork()
    #expect(try store.thumbnailLookup(id) == .unavailable)
    // The same copy again is the same clip.
    #expect(try store.copy([(T.tiff, .bytes(large))], clock: clock).0.itemID == id)

    let photo = try Self.picture(T.tiff, width: 11_648, height: 8736)
    let other = try #require(store.copy([(T.tiff, .bytes(photo))], clock: clock).0.itemID)
    let kept = try #require(try store.exportableImage(for: other)?.data)
    #expect(Synthetic.imageInfo(kept)?.type == T.png)
    try await store.drainBackgroundWork()
    #expect(try store.thumbnailURL(other) != nil)
  }

  @Test("a dropped TIFF above it is kept byte for byte")
  func drops() throws {
    let store = try freshStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let large = try Self.picture(T.tiff, width: Self.width, height: Self.height)
    let snapshot = RecordingSnapshot(changeCount: 1, [(T.tiff, .bytes(large))])
    let outcome = try DropIngestor(store: store).ingest(snapshot, context: CaptureContext())
    guard case .saved(let id, .image) = outcome else { Issue.record("not saved: \(outcome)"); return }
    #expect(try store.exportableImage(for: id)?.data == large)
  }
}
