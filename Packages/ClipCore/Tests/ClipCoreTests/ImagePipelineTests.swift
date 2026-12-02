import ClipCore
import ClipCoreTestSupport
import CoreGraphics
import Foundation
import ImageIO
import Testing

@Suite("Image pipeline and blob lifetime")
struct ImagePipelineTests {
  @Test("Image and file URL payloads are independent dedup keys")
  func imageAndFileIdentity() throws {
    let store = try freshStore()
    let clock = Clock()
    let firstImage = Synthetic.image(width: 120, height: 80, format: .png, seed: 18)
    let otherImage = Synthetic.image(width: 120, height: 80, format: .png, seed: 19)
    let firstURL = Synthetic.fileURL("/tmp/orbit-synthetic/file-one")
    let otherURL = Synthetic.fileURL("/tmp/orbit-synthetic/file-two")

    let a = try #require(store.copy([(T.png, .bytes(firstImage))], clock: clock).0.itemID)
    let b = try #require(store.copy([(T.png, .bytes(otherImage))], clock: clock).0.itemID)
    let file = try #require(store.copy([
      (T.universalClipboard, .bytes(Data())), (T.fileURL, .bytes(firstURL)),
    ], clock: clock).0.itemID)
    let otherFile = try #require(store.copy([(T.fileURL, .bytes(otherURL))], clock: clock).0.itemID)
    #expect(Set([a, b, file, otherFile]).count == 4)
    #expect(try store.copy([(T.fileURL, .bytes(firstURL))], clock: clock).0 == .merged(file))
    #expect(try store.summary(a).title.hasPrefix("Image · 120×80 · PNG"))
    #expect(try store.summary(file).title == "file-one")
    #expect(try store.representations(file).first?.data == firstURL)
  }

  @Test("F011/F017 Universal Clipboard captures text and a file reference together")
  func universalClipboardTextAndFileReference() throws {
    let store = try freshStore()
    let sourceDirectory = try makeTemporaryStoreDirectory("universal-clipboard-file")
    defer { try? FileManager.default.removeItem(at: sourceDirectory) }
    let file = sourceDirectory.appendingPathComponent("remote-file.txt")
    try Data(repeating: 0x61, count: 8_192).write(to: file)

    let text = "Synthetic Universal Clipboard text"
    let textData = Data(text.utf8)
    let reference = Data(file.absoluteString.utf8)
    let snapshot = RecordingSnapshot(changeCount: 1, items: [
      RecordingItem([(T.universalClipboard, .unavailable), (T.plainText, .text(text))]),
      RecordingItem([(T.fileURL, .bytes(reference))]),
    ])
    let outcome = try store.ingest(snapshot, context: CaptureContext())
    let id = try #require(outcome.itemID)

    #expect(outcome == .stored(id))
    #expect(snapshot.readTypes == [T.plainText, T.fileURL])
    #expect(try store.representations(id) == [
      Representation(type: T.plainText, data: textData),
      Representation(type: T.fileURL, data: reference),
    ])
    #expect(try store.diskUsage().blobFileCount == 0)

    let plan = try store.writePlan(for: id, mode: .normal)
    #expect(plan.items.count == 2)
    #expect(plan.items.first?[T.plainText] == .data(textData))
    #expect(plan.items.last?[T.fileURL] == .data(reference))
  }

  @Test("The chosen PNG deduplicates across type sets and thumbnail work is reused")
  func imageRecopyKeepsIdentity() async throws {
    let store = try freshStore()
    let clock = Clock()
    let png = Synthetic.image(width: 180, height: 110, format: .png, seed: 5)
    let tiff = Synthetic.image(width: 180, height: 110, format: .tiff, seed: 5)
    let (first, initialSnapshot) = try store.copy([(T.tiff, .bytes(tiff)), (T.png, .bytes(png))], clock: clock)
    let id = try #require(first.itemID)
    let firstCopied = try store.summary(id).firstCopiedAt
    try store.pin(id)
    try await store.drainBackgroundWork()
    let preview = try #require(try store.thumbnailURL(id))
    let previewDate = try preview.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate

    let again = try store.copy([(T.png, .bytes(png))], clock: clock).0
    try await store.drainBackgroundWork()
    let summary = try store.summary(id)
    #expect(initialSnapshot.readTypes == [T.png])
    #expect(again == .merged(id))
    #expect(summary.firstCopiedAt == firstCopied)
    #expect(summary.isPinned)
    #expect(summary.numberOfCopies == 2)
    #expect(try store.diskUsage().blobFileCount == 1)
    #expect(try store.thumbnailURL(id) == preview)
    #expect(try preview.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == previewDate)

    try store.delete(id)
    #expect(try store.diskUsage().blobFileCount == 0)
    #expect(!FileManager.default.fileExists(atPath: preview.path))
  }

  @Test("Converted TIFF and its thumbnail preserve Display P3")
  func displayP3RoundTrip() async throws {
    let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let context = try #require(CGContext(
      data: nil, width: 350, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(try #require(CGColor(colorSpace: space, components: [0.91, 0.19, 0.32, 1])))
    context.fill(CGRect(x: 0, y: 0, width: 350, height: 200))
    let image = try #require(context.makeImage())
    let tiffBytes = NSMutableData()
    let tiffDestination = try #require(CGImageDestinationCreateWithData(tiffBytes, T.tiff as CFString, 1, nil))
    CGImageDestinationAddImage(tiffDestination, image, nil)
    try #require(CGImageDestinationFinalize(tiffDestination))
    let tiff = tiffBytes as Data

    let store = try freshStore()
    let clock = Clock()
    let id = try #require(store.copy([(T.tiff, .bytes(tiff))], clock: clock).0.itemID)
    let png = try #require(store.representations(id).first?.data)
    let original = try decoded(tiff)
    let converted = try decoded(png)
    let originalProfile = try #require(original.colorSpace?.copyICCData() as Data?)
    #expect(converted.colorSpace?.copyICCData() as Data? == originalProfile)
    #expect(Synthetic.pixelsEqual(png, tiff))
    let second = try store.copy([(T.tiff, .bytes(tiff))], clock: clock).0
    #expect(second == .merged(id))

    try await store.drainBackgroundWork()
    let url = try #require(try store.thumbnailURL(id))
    let thumbnail = try decoded(Data(contentsOf: url))
    #expect(max(thumbnail.width, thumbnail.height) == 256)
    #expect(pixel(in: thumbnail, as: space) == pixel(in: original, as: space))
  }

  @Test("Original image formats offer lazy PNG and TIFF without changing bytes", arguments: [
    (T.jpeg, Synthetic.ImageFormat.jpeg), (T.heic, .heic), (T.gif, .gif),
  ])
  func offersLazyAlternatives(type: String, format: Synthetic.ImageFormat) throws {
    let store = try freshStore()
    let original = Synthetic.image(width: 80, height: 60, format: format, seed: 1, frames: type == T.gif ? 3 : 1)
    let id = try #require(store.copy([(type, .bytes(original))], clock: Clock()).0.itemID)
    let plan = try store.writePlan(for: id, mode: .normal)
    let item = try #require(plan.items.first)
    #expect(item[type] == .data(original))
    #expect(item[T.png] == .lazyImageConversion(fromType: type))
    #expect(item[T.tiff] == .lazyImageConversion(fromType: type))
    #expect(!plan.items.contains { $0[T.fileURL] != nil })
  }

  @Test("Replacing and deleting representations only removes a blob without any references")
  func sharedBlobLivesUntilLastReference() throws {
    let store = try freshStore()
    let clock = Clock()
    let data = Synthetic.bytes(count: 10_000, seed: 5)
    let type = "com.example.blob"
    let a = try #require(store.copy([(T.plainText, .text("first")), (type, .bytes(data))], clock: clock).0.itemID)
    let b = try #require(store.copy([(T.plainText, .text("second")), (type, .bytes(data))], clock: clock).0.itemID)
    #expect(try store.diskUsage().blobFileCount == 1)
    #expect(try store.copyText("first", clock: clock) == .merged(a))
    #expect(try store.diskUsage().blobFileCount == 1)
    #expect(try store.representations(b).first { $0.type == type }?.data == data)
    try store.delete(b)
    #expect(try store.diskUsage().blobFileCount == 0)
  }

  @Test("Every distinct capture receives a preview")
  func thumbnailQueueKeepsEveryImage() async throws {
    let store = try freshStore()
    let clock = Clock()
    var ids: [ItemID] = []
    for seed in 1...5 {
      let png = Synthetic.image(width: 330, height: 190, format: .png, seed: UInt64(seed))
      ids.append(try #require(store.copy([(T.png, .bytes(png))], clock: clock).0.itemID))
    }
    try await store.drainBackgroundWork()
    var previews: Set<URL> = []
    for id in ids {
      let thumbnail = try #require(try store.thumbnailURL(id))
      #expect(FileManager.default.fileExists(atPath: thumbnail.path))
      previews.insert(thumbnail)
    }
    #expect(previews.count == ids.count)
  }

  @Test("A pasteboard change during the chosen image read publishes nothing")
  func changedSnapshotNeverPublishes() throws {
    let store = try freshStore()
    let image = Synthetic.image(width: 120, height: 75, format: .png, seed: 5)
    let snapshot = ChangingImageSnapshot(image)
    let outcome = try store.ingest(snapshot, context: CaptureContext())
    #expect(outcome == .skipped(.changedDuringCapture))
    #expect(snapshot.item.readTypes == [T.png])
    #expect(try store.page(.images).items.isEmpty)
    #expect(try store.diskUsage().blobFileCount == 0)
  }

  private final class ChangingImageSnapshot: PasteboardSnapshot {
    let changeCount = 1
    let item: RecordingItem
    var items: [any PasteboardItemSnapshot] { [item] }
    var currentChangeCount: Int { item.reads.isEmpty ? changeCount : changeCount + 1 }

    init(_ png: Data) {
      item = RecordingItem([(T.png, .bytes(png)), (T.tiff, .unavailable)])
    }
  }

  private func decoded(_ data: Data) throws -> CGImage {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
  }

  private func pixel(in image: CGImage, as space: CGColorSpace) -> [UInt8]? {
    var rgba = [UInt8](repeating: 0, count: 4)
    let drew = rgba.withUnsafeMutableBytes { bytes in
      guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                    bytesPerRow: 4, space: space,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      return true
    }
    return drew ? rgba : nil
  }
}
