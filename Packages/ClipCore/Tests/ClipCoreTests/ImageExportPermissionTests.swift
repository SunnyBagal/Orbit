import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

/// Exported images are owner-only, like exported text (both image paths).
struct ImageExportPermissionTests {
  private func mode(_ url: URL) throws -> Int? {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
  }

  private let image = ExportableImage(
    type: PasteboardTypes.png, fileExtension: "png", data: Synthetic.image(width: 8, height: 8, format: .png, seed: 1))

  @Test("an image saved into a folder is 0600, and the folder keeps its own permissions")
  func folderExport() throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
    let saved = try ClipboardExporter.exportImage(image, into: folder)
    #expect(try mode(saved) == 0o600)
    #expect(try mode(folder) == 0o755)
    #expect(try Data(contentsOf: saved) == image.data)
  }

  @Test("an image saved to a chosen path is 0600, even when it replaces a 0644 file")
  func chosenPathExport() throws {
    let folder = try makeTemporaryStoreDirectory()
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("chosen.png")
    try Data("old".utf8).write(to: destination)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.path)
    try ClipboardExporter.exportImage(image, to: destination)
    #expect(try mode(destination) == 0o600)
    #expect(try Data(contentsOf: destination) == image.data)
  }
}
