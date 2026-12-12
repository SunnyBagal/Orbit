import AppKit
import ClipCore
import ClipCoreTestSupport

/// Exercise the actual picker and the same window across a live switch. No general pasteboard.
@main
@MainActor
enum LibraryHarborAppProbe {
  private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  private static func descendants(of view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants(of: $0) }
  }

  static func main() async throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let directory = try makeTemporaryStoreDirectory("library-harbor")
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "harbor-probe-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("No test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = try ClipStore(directory: directory)
    for n in 1...2 {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: n, [(PasteboardTypes.plainText, .text("Sample note number \(n)"))]),
        context: CaptureContext(frontmostAppBundleID: "com.example.notes")
      )
    }

    let library = LibraryWindow()
    LibraryTheme.select(.slate, defaults: defaults)
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _ in }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel else { throw Failure("No Library") }
    for _ in 0..<150 where model.items.count != 2 { try await Task.sleep(for: .milliseconds(20)) }
    guard model.items.count == 2 else { throw Failure("Fixture did not load") }
    let selected = model.items[1]
    model.selectItem(selected)
    library.benchDrive("settings:appearance")
    LibraryTheme.select(.harbor, defaults: defaults)
    guard LibraryDesign.stored(in: defaults) == .harbor,
          library.activeWindow === window, library.activeModel === model, model.activeSection == .settings
    else { throw Failure("Design switch lost the open settings session") }

    func srgb(_ color: NSColor) -> SRGBColor {
      let rgb = color.usingColorSpace(.sRGB) ?? color
      return SRGBColor(r: rgb.redComponent, g: rgb.greenComponent, b: rgb.blueComponent)
    }
    let colors = OrbitButton.simpleColors(.harbor)
    for fill in colors.fills {
      guard SRGBColor.contrastRatio(foreground: srgb(colors.text), over: srgb(fill)) >= PanelPalette.minimumContrastRatio
      else { throw Failure("Harbor button contrast below AA") }
    }

    for size in [LibraryWindow.minimumContentSize, NSSize(width: 1340, height: 820)] {
      window.setContentSize(size)
      window.layoutIfNeeded()
      guard let root = window.contentView else { throw Failure("No content view") }
      root.layoutSubtreeIfNeeded()
      let tiles = descendants(of: root).filter { $0.accessibilityRole() == .radioButton }
      for design in LibraryDesign.allCases {
        guard let tile = tiles.first(where: { $0.accessibilityLabel()?.hasPrefix(design.displayName + " design") == true }),
              let parent = tile.superview, parent.bounds.contains(tile.frame),
              (tile.accessibilityValue() as? Int) == (design == .harbor ? 1 : 0)
        else { throw Failure("Missing, clipped or incorrectly selected design at width \(size.width)") }
        guard !tiles.contains(where: { $0 !== tile && $0.superview === parent && $0.frame.intersects(tile.frame) })
        else { throw Failure("Overlapping design tiles") }
      }
    }
    library.benchDrive("library")
    guard let root = window.contentView,
          descendants(of: root).compactMap({ $0 as? OrbitButton }).contains(where: { $0.title == "Copy" && $0.kind == .noise })
    else { throw Failure("Harbor Copy should use the shared noise button") }
    LibraryTheme.select(.graphite, defaults: defaults)
    guard model.selectedID == selected.id, library.activeModel === model, model.activeSection == .library
    else { throw Failure("Selection did not survive switching back") }
    print("Harbor: persisted choice, accessible picker at both widths, live switching and selection passed.")
  }
}
