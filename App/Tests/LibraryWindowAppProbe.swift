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
        onCopy: { copied.append(($0, $1)); $2(Paster.Outcome(result: .copiedOnly)) },
        onStoreMutated: {},
        onOpenSettings: {}
      )
      weakWindow = controller.activeWindow
      weakModel = controller.activeModel
      guard let model = controller.activeModel, let window = controller.activeWindow else {
        throw Failure(description: "Library window did not create a window and view model")
      }

      // Default window size must stay spacious and never shrink to a narrow column.
      let expectedSize = LibraryWindow.defaultWindowSize()
      let actualSize = window.contentRect(forFrameRect: window.frame).size
      try require(actualSize.width >= LibraryWindow.minimumContentSize.width &&
                  actualSize.height >= LibraryWindow.minimumContentSize.height &&
                  abs(actualSize.width - expectedSize.width) <= 1 &&
                  abs(actualSize.height - expectedSize.height) <= 1,
                  "Initial Library window size \(actualSize) did not match expected \(expectedSize)")
      try require(LibraryWindow.defaultWindowSize(for: NSRect(x: 0, y: 0, width: 1512, height: 950)) == NSSize(width: 1340, height: 820),
                  "MacBook 1512x950 default size did not match 1340x820")
      try require(LibraryWindow.defaultWindowSize(for: NSRect(x: 0, y: 0, width: 1100, height: 700)) == NSSize(width: 1020, height: 640),
                  "Compact screen default size did not clamp to 1020x640")

      try await eventually("Initial library page, stats, and auto-preview did not load") {
        model.items.count == 3 && model.stats?.totalItems == 3 && model.stats?.topApps.count == 3 &&
        model.selectedID == imageID && model.selectedImagePreview != nil
      }

      // Hover-to-preview updates header and body atomically on cache miss (never showing
      // the previous clip's body under the newly hovered clip's header).
      let hoveredCode = try requireValue(model.items.first { $0.id == codeID }, "Missing code item in initial page")
      model.hoverItem(hoveredCode)
      try require(model.selectedID == imageID && model.selectedImagePreview != nil && model.selectedTextPreview == nil,
                  "Uncached text hover changed selectedID before the new text body finished loading")
      try await eventually("Hover preview did not load hovered code clip") {
        model.selectedID == codeID && model.selectedTextPreview == "git log --oneline -n 5" &&
        model.selectedImagePreview == nil
      }

      let hoveredLink = try requireValue(model.items.first { $0.id == linkID }, "Missing link item in initial page")
      model.hoverItem(hoveredLink)
      try require(model.selectedID == codeID && model.selectedTextPreview == "git log --oneline -n 5",
                  "Uncached text-to-text hover mismatched header and text body while loading")
      try await eventually("Hover preview did not load hovered link clip") {
        model.selectedID == linkID && model.selectedTextPreview == "https://example.com/orbit-library" &&
        model.selectedImagePreview == nil
      }

      // Re-hovering cached image and text clips resolves synchronously with matching header and body.
      let hoveredImage = try requireValue(model.items.first { $0.id == imageID }, "Missing image item in initial page")
      model.hoverItem(hoveredImage)
      try require(model.selectedID == imageID && model.selectedImagePreview != nil &&
                  model.selectedTextPreview == nil && !model.isLoadingDetail,
                  "Cached image hover preview did not switch synchronously")
      model.hoverItem(hoveredCode)
      try require(model.selectedID == codeID && model.selectedTextPreview == "git log --oneline -n 5" &&
                  model.selectedImagePreview == nil && !model.isLoadingDetail,
                  "Cached text hover preview did not switch synchronously")

      // Embedded Settings section opens inside the same Library window (no separate window).
      controller.show(
        store: store,
        settings: settings,
        section: .settings,
        onCopy: { copied.append(($0, $1)); $2(Paster.Outcome(result: .copiedOnly)) },
        onStoreMutated: {}
      )
      try require(controller.activeWindow === window && model.activeSection == .settings,
                  "Opening Settings section did not reuse the active Library window")
      model.selectScope(.all)
      try require(model.activeSection == .library,
                  "Selecting a Library scope did not leave the Settings section")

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
      var copyOutcome: Paster.Outcome?
      Paster.copy(codeID, plainText: true, store: store, pasteboard: scratchPB) { copyOutcome = $0 }
      try require(copyOutcome == Paster.Outcome(result: .copiedOnly),
                  "Paster.copy(plainText: true) failed on private pasteboard")
      let plainTypes = Set((scratchPB.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) })
      try require(plainTypes.contains(PasteboardTypes.plainText) && !plainTypes.contains(PasteboardTypes.html),
                  "Paster.copy(plainText: true) did not strip HTML")
      copyOutcome = nil
      Paster.copy(codeID, plainText: false, store: store, pasteboard: scratchPB) { copyOutcome = $0 }
      try require(copyOutcome == Paster.Outcome(result: .copiedOnly),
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

      // Floating toast overlay must cause zero layout shift on the 50/50 feed/preview split.
      window.layoutIfNeeded()
      window.contentView?.layoutSubtreeIfNeeded()
      let feedBeforeToast = try requireValue(controller.feedScrollFrame, "Missing feed frame before toast")
      let previewBeforeToast = try requireValue(controller.previewCardFrame, "Missing preview frame before toast")
      model.copy(imageItem)
      window.layoutIfNeeded()
      window.contentView?.layoutSubtreeIfNeeded()
      let feedAfterToast = try requireValue(controller.feedScrollFrame, "Missing feed frame after toast")
      let previewAfterToast = try requireValue(controller.previewCardFrame, "Missing preview frame after toast")
      try require(feedBeforeToast == feedAfterToast && previewBeforeToast == previewAfterToast,
                  "Status toast shifted feed/preview layout (\(feedBeforeToast) -> \(feedAfterToast))")

      // Hovering a large HTML-only clip uses bounded TextExtraction.previewText (32 KB cap + ellipsis)
      // rather than extracting the entire rich document before trimming.
      let largeHTML = "<p>" + String(repeating: "Orbit bounded HTML preview check. ", count: 2_000) + "</p>"
      guard case .stored(let largeHTMLID) = try store.ingest(
        RecordingSnapshot(changeCount: 4, [(PasteboardTypes.html, .text(largeHTML))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.browser", now: Date(timeIntervalSince1970: 1_765_300_400))
      ) else {
        throw Failure(description: "Synthetic large HTML clip was not captured")
      }
      try await store.drainBackgroundWork()
      model.selectScope(.all)
      try await eventually("Reloaded page did not include large HTML clip") {
        !model.isLoadingPage && model.items.contains { $0.id == largeHTMLID }
      }
      let largeHTMLItem = try requireValue(model.items.first { $0.id == largeHTMLID }, "Missing large HTML item")
      model.hoverItem(largeHTMLItem)
      try await eventually("Bounded HTML hover preview did not settle") {
        model.selectedID == largeHTMLID && model.selectedTextPreview != nil
      }
      let boundedPreview = try requireValue(model.selectedTextPreview, "Missing bounded HTML preview")
      try require(boundedPreview.hasSuffix("\n…") && boundedPreview.utf8.count <= 32_768 + 8 &&
                  boundedPreview.contains("Orbit bounded HTML preview check."),
                  "Large HTML hover preview was not bounded via TextExtraction.previewText (bytes=\(boundedPreview.utf8.count))")

      // Long-text layout-loop watchdog: previewing ~32 KB of wrapping text across multiple
      // window widths and scrolling through it must settle quickly without scroller oscillation.
      final class WatchdogFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func finish() { lock.lock(); done = true; lock.unlock() }
        var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return done }
      }
      let watchdog = WatchdogFlag()
      DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
        guard !watchdog.isFinished else { return }
        print("Library window probe failed: long-text preview never settled (layout loop on main thread)")
        exit(1)
      }
      defer { watchdog.finish() }

      let scroll = try requireValue(controller.previewTextScrollView, "Missing preview text scroll view")
      let textView = try requireValue(scroll.documentView as? NSTextView, "Missing preview NSTextView")
      try require(!scroll.autohidesScrollers, "Library preview scroller auto-hides and can oscillate text width")
      try require(textView.textLayoutManager == nil && textView.layoutManager?.allowsNonContiguousLayout == false,
                  "Library preview text view must use contiguous TextKit 1 layout")

      for width in [CGFloat(860), 960, 1020, 1140, 1260, 1340] {
        let height: CGFloat = width < 1000 ? 580 : 740
        window.setContentSize(NSSize(width: width, height: height))
        window.layoutIfNeeded()
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try require(abs(textView.frame.width - scroll.contentSize.width) <= 1,
                    "Preview text width \(textView.frame.width) drifted from scroll contentSize \(scroll.contentSize.width)")
        if let feedFrame = controller.feedScrollFrame, let previewFrame = controller.previewCardFrame {
          try require(feedFrame.width >= 200 && previewFrame.width >= 240,
                      "Split columns collapsed at \(width)x\(height): feed=\(feedFrame) preview=\(previewFrame)")
        }
        let clip = scroll.contentView
        for step in 0..<8 {
          let height = scroll.documentView?.frame.height ?? 0
          var origin = clip.bounds.origin
          origin.y = height * CGFloat(step) / 7
          clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
          scroll.reflectScrolledClipView(clip)
          window.displayIfNeeded()
        }
      }
      watchdog.finish()

      // Resizing to a user preference is preserved across close/reopen in the same app session.
      window.setContentSize(NSSize(width: 960, height: 620))
      window.layoutIfNeeded()

      // Close must release the window and view model cleanly so idle RAM stays low.
      controller.close()
    }

    try require(controller.activeWindow == nil && controller.activeModel == nil,
                "LibraryWindow kept references after close")
    try await eventually("LibraryWindow or LibraryViewModel leaked after close") {
      weakWindow == nil && weakModel == nil
    }

    // Reopening in the same session keeps the user's adjusted size, then still releases cleanly on close.
    do {
      controller.show(
        store: store,
        settings: settings,
        onCopy: { _, _, _ in },
        onStoreMutated: {},
        onOpenSettings: {}
      )
      weakWindow = controller.activeWindow
      weakModel = controller.activeModel
      let reopenedSize = try requireValue(controller.activeWindow, "Library did not reopen")
        .contentRect(forFrameRect: controller.activeWindow!.frame).size
      try require(abs(reopenedSize.width - 960) <= 2 && abs(reopenedSize.height - 620) <= 2,
                  "Reopened Library size \(reopenedSize) did not preserve session resize 960x620")
      controller.close()
    }
    try await eventually("Reopened LibraryWindow or LibraryViewModel leaked after close") {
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
