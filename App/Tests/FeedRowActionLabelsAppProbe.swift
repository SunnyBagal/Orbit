import AppKit
import ClipCore
import ClipCoreTestSupport

/// What a feed row offers is named by the clip's kind, never by its content, and acts on that row's
/// own clip: a checkbox, and "Copy text clip" / "More actions for text clip" (and "image clip") as
/// VoiceOver actions. Synthetic store, off-screen.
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
      print("Feed row: checkbox, Copy and More are named by clip kind, act on their own clip, and hold no content.")
    } catch {
      print("Feed row action labels probe failed: \(error)")
      exit(1)
    }
  }

  static func cells(in view: NSView) -> [NSView] {
    (view.subviews.contains { $0 is StudyCheckbox } ? [view] : []) + view.subviews.flatMap(cells)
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

    var copies: [ItemID] = [], menus: [ItemID] = []
    LibraryWindow.probeMoreMenu = { menus.append($0) }
    defer { LibraryWindow.probeMoreMenu = nil }
    let library = LibraryWindow()
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { id, _, _ in copies.append(id) }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let content = window.contentView, let model = library.activeModel else { throw Failure(description: "No Library") }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
    window.setContentSize(NSSize(width: 1340, height: 820))
    for _ in 0..<60 { if model.items.count == 2 { break }; try await Task.sleep(for: .milliseconds(50)) }
    for _ in 0..<8 { window.displayIfNeeded(); try await Task.sleep(for: .milliseconds(60)) }

    let rows = cells(in: content)
    guard rows.count == 2 else { throw Failure(description: "Expected 2 rows with a checkbox, found \(rows.count)") }
    var kinds: Set<String> = []
    for (item, cell) in zip(model.items, rows.sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }) {
      let kind = item.panel == .images ? "image clip" : "text clip"
      let stops = (cell.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
      guard let check = stops.first(where: { $0.accessibilityRole() == .checkBox }), let clip = stops.first(where: { $0.accessibilityRole() == .cell }) else {
        throw Failure(description: "The \(kind) row lacks a checkbox or clip element")
      }
      let actions = clip.accessibilityCustomActions() ?? []
      for expected in ["Copy \(kind)", "More actions for \(kind)"] {
        guard actions.filter({ $0.name == expected }).count == 1 else { throw Failure(description: "No action named \"\(expected)\": \(actions.map(\.name))") }
      }
      guard check.accessibilityLabel()?.hasPrefix("Select \(kind)") == true, check.accessibilityValue() as? Int == 0 else {
        throw Failure(description: "The checkbox is not named by its kind, or starts checked")
      }
      guard check.accessibilityPerformPress(), check.accessibilityValue() as? Int == 1, model.marks.ids == [item.id] else {
        throw Failure(description: "The checkbox did not check its own clip")
      }
      model.resetMarks()
      for (name, wantCopy) in [("Copy \(kind)", true), ("More actions for \(kind)", false)] {
        copies = []; menus = []
        _ = actions.first { $0.name == name }?.handler?()
        guard copies == (wantCopy ? [item.id] : []), menus == (wantCopy ? [] : [item.id]) else {
          throw Failure(description: "\(name) did not act alone on its own clip: copies \(copies.count), menus \(menus.count)")
        }
      }
      let spoken = ([check.accessibilityLabel(), clip.accessibilityLabel()].compactMap { $0 }) + actions.map(\.name)
      guard !spoken.contains("More") else { throw Failure(description: "A row's More action still reads just \"More\"") }
      guard !spoken.contains(where: { $0.contains("Secret") }) else { throw Failure(description: "A label carries clip content") }
      kinds.insert(kind)
    }
    guard kinds == ["text clip", "image clip"] else { throw Failure(description: "Only \(kinds) checked") }
  }
}
