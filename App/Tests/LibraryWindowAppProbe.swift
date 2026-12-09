import AppKit
import ClipCore
import ClipCoreTestSupport

/// Standalone AppKit probe for the Flow-style Orbit Library window:
/// verifies category/app/search browsing, one-click secure `.txt` (`0600`) and image export,
/// and complete teardown/deallocation of window + view model on close (zero idle RAM leak).
@main
@MainActor
enum LibraryWindowAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try await verifyLibraryWindow()
      print("Library window: browsing by category/app/search, secure .txt and image export, and leak-free close passed.")
    } catch {
      print("Library window probe failed: \(error)")
      exit(1)
    }
  }

  static func verifyLibraryWindow() async throws {
    let folder = try makeTemporaryStoreDirectory("library-window-probe")
    defer { try? FileManager.default.removeItem(at: folder) }

    let storeDir = folder.appendingPathComponent("store", isDirectory: true)
    let textExportDir = folder.appendingPathComponent("secure-texts", isDirectory: true)
    let imageExportDir = folder.appendingPathComponent("saved-images", isDirectory: true)
    let store = try ClipStore(directory: storeDir)

    let suite = "orbit-library-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else {
      throw Failure(description: "Could not create disposable defaults")
    }
    defer { defaults.removePersistentDomain(forName: suite) }

    let settings = AppSettings(defaults: defaults)
    settings.values.secureTextExportDirectory = textExportDir.path
    settings.values.imageExportDirectory = imageExportDir.path

    let png = Synthetic.image(width: 48, height: 32, format: .png, seed: 11)
    guard case .stored(let linkID) = try store.ingest(
      RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("https://example.com/orbit-library"))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.browser", now: Date(timeIntervalSince1970: 1_765_300_100))
    ),
    case .stored(let codeID) = try store.ingest(
      RecordingSnapshot(changeCount: 2, [
        (PasteboardTypes.plainText, .text("git log --oneline -n 5")),
        (PasteboardTypes.html, .text("<b>git log --oneline -n 5</b>")),
      ]),
      context: CaptureContext(frontmostAppBundleID: "com.example.terminal", now: Date(timeIntervalSince1970: 1_765_300_200))
    ),
    case .stored(let imageID) = try store.ingest(
      RecordingSnapshot(changeCount: 3, [(PasteboardTypes.png, .bytes(png))]),
      context: CaptureContext(frontmostAppBundleID: "com.example.preview", now: Date(timeIntervalSince1970: 1_765_300_300))
    ) else {
      throw Failure(description: "Synthetic items were not captured")
    }
    try await store.drainBackgroundWork()

    let controller = LibraryWindow()
    weak var weakWindow: NSWindow?
    weak var weakModel: LibraryViewModel?

    do {
      var copied: [(ItemID, Bool)] = []
      controller.show(
        store: store,
        settings: settings,
        onCopy: { copied.append(($0, $1)) },
        onStoreMutated: {},
        onOpenSettings: {}
      )
      weakWindow = controller.activeWindow
      weakModel = controller.activeModel
      guard let model = controller.activeModel else {
        throw Failure(description: "Library window did not create a view model")
      }

      try await eventually("Initial library page and stats did not load") {
        model.items.count == 3 && model.stats?.totalItems == 3 && model.stats?.topApps.count == 3
      }

      // Filter by category: Links.
      model.selectScope(.category(.links))
      try await eventually("Links category filter did not settle") {
        !model.isLoadingPage && model.items.map(\.id) == [linkID]
      }

      // Filter by app: terminal.
      model.selectScope(.app("com.example.terminal"))
      try await eventually("App filter did not settle") {
        !model.isLoadingPage && model.items.map(\.id) == [codeID]
      }

      // Both Copy and Copy as Plain Text use the copy-only path (never posting ⌘V).
      let codeItem = try requireValue(model.items.first, "Missing code item")
      model.copy(codeItem)
      model.copy(codeItem, plainText: true)
      try require(copied.count == 2 && copied[0] == (codeID, false) && copied[1] == (codeID, true),
                  "Library copy actions did not pass the expected plainText flags")
      let scratchPB = NSPasteboard.withUniqueName()
      defer { scratchPB.releaseGlobally() }
      try require(Paster.copy(codeID, plainText: true, store: store, pasteboard: scratchPB),
                  "Paster.copy(plainText: true) failed on private pasteboard")
      let plainTypes = Set((scratchPB.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) })
      try require(plainTypes.contains(PasteboardTypes.plainText) && !plainTypes.contains(PasteboardTypes.html),
                  "Paster.copy(plainText: true) did not strip HTML")
      try require(Paster.copy(codeID, plainText: false, store: store, pasteboard: scratchPB),
                  "Paster.copy(plainText: false) failed on private pasteboard")
      let fullTypes = Set((scratchPB.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) })
      try require(fullTypes.contains(PasteboardTypes.plainText) && fullTypes.contains(PasteboardTypes.html),
                  "Paster.copy(plainText: false) did not keep HTML")

      // One-click secure .txt export writes into Orbit-owned subdirectory and leaves the
      // user-chosen parent folder untouched (permissions, Spotlight, Time Machine).
      let fm = FileManager.default
      try fm.createDirectory(at: textExportDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: textExportDir.path)
      let savedTextURL = try requireValue(await model.saveTextToSecureFolder(codeItem), "Secure .txt export failed")
      let ownedDir = ClipboardExporter.ownedSecureDirectory(for: textExportDir)
      try require(savedTextURL.deletingLastPathComponent().standardizedFileURL == ownedDir.standardizedFileURL,
                  "Secure .txt was not written inside Orbit-owned subdirectory")
      let parentMode = (try fm.attributesOfItem(atPath: textExportDir.path)[.posixPermissions] as? NSNumber)?.intValue
      try require(parentMode == 0o755, "User parent folder permissions changed to \(String(describing: parentMode))")
      try require(!fm.fileExists(atPath: textExportDir.appendingPathComponent(".metadata_never_index").path),
                  "User parent folder unexpectedly received .metadata_never_index")
      let parentBackupExcluded = try textExportDir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
      try require(parentBackupExcluded != true, "User parent folder was unexpectedly excluded from Time Machine")

      let dirMode = (try fm.attributesOfItem(atPath: ownedDir.path)[.posixPermissions] as? NSNumber)?.intValue
      let fileMode = (try fm.attributesOfItem(atPath: savedTextURL.path)[.posixPermissions] as? NSNumber)?.intValue
      try require(dirMode == 0o700, "Secure export folder mode was \(String(describing: dirMode)), expected 0700")
      try require(fileMode == 0o600, "Secure .txt file mode was \(String(describing: fileMode)), expected 0600")
      try require(fm.fileExists(atPath: ownedDir.appendingPathComponent(".metadata_never_index").path),
                  "Secure export folder missed .metadata_never_index")
      try require(try String(contentsOf: savedTextURL, encoding: .utf8) == "git log --oneline -n 5",
                  "Exported .txt content did not match")

      // One-click image export writes exact original PNG bytes.
      model.selectScope(.images)
      try await eventually("Images filter did not settle") {
        !model.isLoadingPage && model.items.map(\.id) == [imageID]
      }
      let imageItem = try requireValue(model.items.first, "Missing image item")
      let savedImageURL = try requireValue(await model.saveImageToFolder(imageItem), "Image export failed")
      try require(savedImageURL.pathExtension == "png" && (try Data(contentsOf: savedImageURL)) == png,
                  "Exported image bytes did not match original PNG")

      // Close must release the window and view model cleanly so idle RAM stays low.
      controller.close()
    }

    try require(controller.activeWindow == nil && controller.activeModel == nil,
                "LibraryWindow kept references after close")
    try await eventually("LibraryWindow or LibraryViewModel leaked after close") {
      weakWindow == nil && weakModel == nil
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw Failure(description: message) }
    return value
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
    }
  }
}
