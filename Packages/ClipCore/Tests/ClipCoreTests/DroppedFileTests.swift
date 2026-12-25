import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// The file of a picture that was dragged into an app that wants one.
struct DroppedFileTests {
  private let png = Synthetic.image(width: 8, height: 8, format: .png, seed: 1)

  @Test("a dropped picture's file is named by its time, is owner-only and replaces nothing")
  func droppedFile() throws {
    let folder = try makeTemporaryStoreDirectory()
    let image = ExportableImage(type: T.png, fileExtension: "png", data: png)
    let name = ClipboardExporter.dragFileName(for: T.jpeg, copied: Date(timeIntervalSince1970: 1_700_000_000))
    #expect(name.range(of: #"^Soltro \d{4}-\d{2}-\d{2}-\d{6}\.jpg$"#, options: .regularExpression) != nil)
    let url = folder.appendingPathComponent(name)
    try ClipboardExporter.writeDropped(image, to: url)
    #expect(try Data(contentsOf: url) == png)
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    let other = ExportableImage(type: T.png, fileExtension: "png", data: Data([1]))
    #expect(throws: (any Error).self) { try ClipboardExporter.writeDropped(other, to: url) }
    #expect(try Data(contentsOf: url) == png)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [name])
  }
}
