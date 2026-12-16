import AppKit
import ClipCore
import ClipCoreTestSupport

/// Over Frosted glass the Library's embedded Settings page puts its title and subtitle on a plate
/// (the Settings card layer); every other design has none. Synthetic store, off-screen window.
@main
@MainActor
enum FrostedSettingsHeaderPlateAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await verify()
      print("Frosted settings header plate: plate behind the title and subtitle over glass only passed.")
    } catch {
      print("Frosted settings header plate probe failed: \(error)")
      exit(1)
    }
  }

  static func fields(in view: NSView) -> [NSTextField] {
    ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("frosted-header-plate-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder)
    let suite = "orbit-frosted-header-plate-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)

    for (design, light, expectPlate) in [(LibraryDesign.frosted, false, true), (.frosted, true, true), (.graphite, false, false), (.paper, true, false)] {
      NSApp.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
      LibraryTheme.select(design, defaults: defaults, persist: false)
      LibraryTheme.followSystemAppearance(defaults)
      let library = LibraryWindow()
      library.show(store: store, settings: settings, section: .settings, onCopy: { _, _, _ in }, onStoreMutated: {})
      defer { library.close() }
      guard let window = library.activeWindow, let content = window.contentView else { throw Failure(description: "No Library") }
      window.setFrameOrigin(NSPoint(x: -5000, y: -5000))
      window.setContentSize(NSSize(width: 1340, height: 820))
      for _ in 0..<10 { window.displayIfNeeded(); try await Task.sleep(for: .milliseconds(60)) }
      guard let subtitle = fields(in: content).first(where: { $0.stringValue == "Changes apply right away" }), let parent = subtitle.superview else {
        throw Failure(description: "\(design) light=\(light): no Settings subtitle")
      }
      // The plate is a card view behind the labels that spans the subtitle.
      let plates = parent.subviews.enumerated().filter { _, view in
        String(describing: type(of: view)) == "LayerCardView"
          && view.frame.minY <= subtitle.frame.minY && view.frame.maxY >= subtitle.frame.maxY
          && view.frame.minX <= subtitle.frame.minX && view.frame.maxX >= subtitle.frame.minX + 100
          && view.frame.height < 100
      }
      let subtitleIndex = parent.subviews.firstIndex(of: subtitle) ?? 0
      let behind = plates.contains { $0.offset < subtitleIndex }
      guard behind == expectPlate else {
        throw Failure(description: "\(design) light=\(light): plate behind subtitle = \(behind), expected \(expectPlate)")
      }
    }
  }
}
