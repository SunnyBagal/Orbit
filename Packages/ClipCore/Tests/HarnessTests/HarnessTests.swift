import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// The verifier must be verified: these tests pin down the harness itself and
/// must stay green while ClipCore's behaviour tests are still red.
@Suite("Harness self-tests")
struct HarnessTests {
  @Test func recordingItemRecordsEveryReadInOrder() {
    let item = RecordingItem([
      (PasteboardTypes.plainText, .text("synthetic")),
      ("com.example.private", .bytes(Data(count: 10))),
    ])
    #expect(!item.reads.isEmpty) // NEGATIVE CONTROL: intentionally broken harness test
    _ = item.data(forType: "com.example.private")
    _ = item.data(forType: PasteboardTypes.plainText)
    _ = item.data(forType: "not.offered")
    #expect(item.readTypes == ["com.example.private", PasteboardTypes.plainText, "not.offered"])
    #expect(item.reads.map(\.byteCount) == [10, 9, nil])
  }

  @Test func typeListIsReadableWithoutAnyDataRead() {
    let snapshot = RecordingSnapshot(changeCount: 1, items: [
      RecordingItem([(PasteboardTypes.plainText, .text("a"))]),
      RecordingItem([(PasteboardTypes.concealed, .bytes(Data()))]),
    ])
    #expect(snapshot.allTypes == [PasteboardTypes.plainText, PasteboardTypes.concealed])
    #expect(snapshot.reads.isEmpty)
  }

  @Test func lazyProviderDelaysAndRecordsThread() {
    let item = RecordingItem([("com.example.slow", .lazy(delay: 0.05, Data(count: 3)))])
    let start = Date()
    let data = item.data(forType: "com.example.slow")
    #expect(Date().timeIntervalSince(start) >= 0.045)
    #expect(data?.count == 3)
    #expect(item.reads.count == 1)
  }

  @Test func syntheticBytesAreDeterministic() {
    #expect(Synthetic.bytes(count: 1000, seed: 7) == Synthetic.bytes(count: 1000, seed: 7))
    #expect(Synthetic.bytes(count: 1000, seed: 7) != Synthetic.bytes(count: 1000, seed: 8))
    #expect(Synthetic.bytes(count: 13, seed: 1).count == 13)
  }

  @Test(arguments: [Synthetic.ImageFormat.png, .jpeg, .tiff, .heic, .gif])
  func syntheticImagesHaveRequestedSizeAndType(format: Synthetic.ImageFormat) throws {
    let data = Synthetic.image(width: 64, height: 40, format: format, seed: 3)
    let info = try #require(Synthetic.imageInfo(data))
    #expect(info.width == 64)
    #expect(info.height == 40)
  }

  @Test func gifCanHaveMultipleFrames() throws {
    let data = Synthetic.image(width: 16, height: 16, format: .gif, seed: 1, frames: 3)
    let info = try #require(Synthetic.imageInfo(data))
    #expect(info.frames == 3)
    #expect(info.type == "com.compuserve.gif")
  }

  @Test func pixelsEqualDetectsLosslessAndLossy() {
    let png = Synthetic.image(width: 32, height: 32, format: .png, seed: 5)
    let tiff = Synthetic.image(width: 32, height: 32, format: .tiff, seed: 5)
    let other = Synthetic.image(width: 32, height: 32, format: .png, seed: 6)
    #expect(Synthetic.pixelsEqual(png, tiff))
    #expect(!Synthetic.pixelsEqual(png, other))
  }

  @Test func generatorExpandsExactCountsDeterministically() {
    let fixture = Fixture(version: 1, description: nil, events: nil, generate: .init(
      seed: 42,
      text: .init(count: 30, minLength: 5, maxLength: 80, richFraction: 0.5),
      images: [.init(count: 4, w: 32, h: 32, format: .png)],
      files: 3,
      unknown: .init(count: 2, bytes: 2048, type: "com.example.private")
    ))
    func shape(_ events: [Fixture.Event]) -> [[String]] {
      events.map { event in event.items[0].types.map { entry in entry.type } }
    }
    let a = fixture.expandedEvents(), b = fixture.expandedEvents()
    #expect(a.count == 39)
    #expect(shape(a) == shape(b))
    let snapshots = fixture.snapshots()
    let counts: [Int] = snapshots.map { pair in pair.0.changeCount }
    #expect(counts == Array(1...39))
    #expect(snapshots.allSatisfy { $0.0.reads.isEmpty })
  }

  @Test func benchWorkloadFixtureMatchesSpec() throws {
    // SPEC.md fixture: 1,000 items = 100 images (10 are 5K), 20 files, 10 unknown, rest text.
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("bench/workload/fixture-v1.json")
    let fixture = try Fixture.load(url)
    let generator = try #require(fixture.generate)
    let images = generator.images ?? []
    #expect(images.reduce(0) { $0 + $1.count } == 100)
    #expect(images.filter { $0.w >= 5120 }.reduce(0) { $0 + $1.count } == 10)
    #expect(generator.files == 20)
    #expect(generator.unknown?.count == 10)
    #expect(fixture.expandedEvents().count == 1_000)
  }

  @Test func storeDirectoryIsFreshAndEmpty() throws {
    let dir = try makeTemporaryStoreDirectory()
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
  }
}
