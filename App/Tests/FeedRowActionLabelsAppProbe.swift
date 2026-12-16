import AppKit
import ClipCore
import ClipCoreTestSupport

/// A feed row's icon buttons are named by what they act on, never by the clip's content:
/// "Copy text clip" / "More actions for text clip" (and "image clip"). Synthetic store, off-screen.
@main
@MainActor
enum FeedRowActionLabelsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await verify()
      print("Feed row actions: Copy and More actions are named by clip kind, without the clip's content.")
    } catch {
      print("Feed row action labels probe failed: \(error)")
      exit(1)
    }
  }

  static func buttons(in view: NSView) -> [OrbitPillButton] {
    ((view as? OrbitPillButton).map { [$0] } ?? []) + view.subviews.flatMap(buttons)
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("feed-row-action-labels-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    _ = try store.ingest(RecordingSnapshot(changeCount: 1, [(PasteboardTypes.plainText, .text("Secret synthetic sentence"))]), context: CaptureContext(frontmostAppBundleID: "com.apple.finder", now: Date(timeIntervalSince1970: 100)))
    _ = try store.ingest(RecordingSnapshot(changeCount: 2, [(PasteboardTypes.png, .bytes(Synthetic.image(width: 80, height: 50, format: .png, seed: 3)))]), context: CaptureContext(frontmostAppBundleID: "com.apple.finder", now: Date(timeIntervalSince1970: 200)))
    try await store.drainBackgroundWork()
    let suite = "orbit-feed-row-labels-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }

    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel else { throw Failure(description: "No Library") }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    window.setContentSize(NSSize(width: 1340, height: 820))
    for _ in 0..<60 { if model.items.count == 2 { break }; try await Task.sleep(for: .milliseconds(50)) }
    for _ in 0..<8 { window.displayIfNeeded(); try await Task.sleep(for: .milliseconds(60)) }

    let labels = buttons(in: content).compactMap { $0.accessibilityLabel() }
    for expected in ["Copy text clip", "More actions for text clip", "Copy image clip", "More actions for image clip"] {
      guard labels.contains(expected) else { throw Failure(description: "No button named \"\(expected)\"; row buttons: \(labels.filter { $0.contains("Copy") || $0.contains("More") })") }
    }
    guard !labels.contains("More") else { throw Failure(description: "A row's More button still reads just \"More\"") }
    guard !labels.contains(where: { $0.contains("Secret") }) else { throw Failure(description: "A button label carries clip content") }
  }
}
