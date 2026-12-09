import ClipCore
import ClipCoreTestSupport
import Foundation
import Testing

@Suite("Secure export subdirectory ownership")
struct SecureExportDirectoryTests {
  @Test("Exporting into a user folder locks down only '<chosen>/Orbit Secure Texts' and leaves the parent folder untouched")
  func userFolderRemainsUntouched() throws {
    let root = try makeTemporaryStoreDirectory("user-folder-ownership")
    defer { try? FileManager.default.removeItem(at: root) }

    let fm = FileManager.default
    let userFolder = root.appendingPathComponent("Documents", isDirectory: true)
    try fm.createDirectory(at: userFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: userFolder.path)

    let saved = try ClipboardExporter.exportSecureText(
      "synthetic secure note",
      into: userFolder,
      itemDate: Date(timeIntervalSince1970: 1_765_300_500)
    )

    let ownedDir = userFolder.appendingPathComponent(ClipboardExporter.secureSubdirectoryName, isDirectory: true)
    #expect(saved.deletingLastPathComponent().standardizedFileURL == ownedDir.standardizedFileURL)

    // User-chosen parent folder keeps its original permissions, Spotlight indexing, and backup state.
    let parentMode = (try fm.attributesOfItem(atPath: userFolder.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(parentMode == 0o755)
    #expect(!fm.fileExists(atPath: userFolder.appendingPathComponent(".metadata_never_index").path))
    let parentBackupExcluded = try userFolder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    #expect(parentBackupExcluded != true)

    // Orbit-owned subdirectory and exported .txt file are locked down.
    let ownedMode = (try fm.attributesOfItem(atPath: ownedDir.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(ownedMode == 0o700)
    #expect(fm.fileExists(atPath: ownedDir.appendingPathComponent(".metadata_never_index").path))
    let ownedBackupExcluded = try ownedDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    #expect(ownedBackupExcluded == true)
    let fileMode = (try fm.attributesOfItem(atPath: saved.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(fileMode == 0o600)

    // Bulk export also targets the Orbit-owned subdirectory without touching the parent.
    let store = try freshStore()
    let outcome = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(T.plainText, .text("bundle line"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.notes", now: Date(timeIntervalSince1970: 1_765_300_600))
    )
    let summary = try store.summary(try #require(outcome.itemID))
    let bundle = try ClipboardExporter.exportSecureTextBundle(
      [(summary: summary, text: "bundle line")],
      into: userFolder,
      label: "Notes",
      now: Date(timeIntervalSince1970: 1_765_300_600)
    )
    #expect(bundle.deletingLastPathComponent().standardizedFileURL == ownedDir.standardizedFileURL)
    #expect(!fm.fileExists(atPath: userFolder.appendingPathComponent(".metadata_never_index").path))

    // Passing the owned directory directly does not double-nest it.
    let direct = ClipboardExporter.ownedSecureDirectory(for: ownedDir)
    #expect(direct.standardizedFileURL == ownedDir.standardizedFileURL)
  }
}
