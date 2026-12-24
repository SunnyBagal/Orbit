import AppKit
import ClipCore
import ClipCoreTestSupport
import KeyboardShortcuts

/// The logo beside `LogoColoursAppProbe`: one menu bar picture on two screens at once, what is left
/// after Settings was opened often, and Settings and the Library open together.
/// Offscreen only, own defaults, synthetic clips.
@main @MainActor
enum FaultLogoAppProbe {
  struct Failure: Error { let what: String }
  static var good = 0, bad = 0
  static func check(_ ok: Bool, _ name: String, _ seen: String = "") {
    if ok { good += 1 } else { bad += 1 }
    print("\(ok ? "ok  " : "BAD ") \(name)\(seen.isEmpty ? "" : " | " + seen)")
  }
  static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { all($0) } }

  /// As a menu bar draws it: 18 pt, on a screen of that sharpness, light or dark.
  static func picture(_ image: NSImage?, _ scale: Int, dark: Bool) throws -> Data {
    guard let image, let context = CGContext(
      data: nil, width: 18 * scale, height: 18 * scale, bitsPerComponent: 8, bytesPerRow: 72 * scale,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw Failure(what: "no picture") }
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    let old = NSGraphicsContext.current
    defer { NSGraphicsContext.current = old }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    NSAppearance(named: dark ? .vibrantDark : .vibrantLight)!.performAsCurrentDrawingAppearance {
      image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
    }
    return Data(bytes: context.data!, count: 72 * scale * 18 * scale)
  }

  static func twoScreens() throws {
    for coloured in [false, true] {
      LogoColour.showsInMenuBar = coloured
      LogoColour.current = coloured ? .lagoon : .dusk
      func fresh() -> NSImage? { BrandIcons.menuBar(accessibilityDescription: "Orbit") }
      let shared = fresh(), places = [(1, true), (2, false), (1, false), (2, true)]
      var wrong = 0
      for (scale, dark) in places + places.reversed() + places
      where try picture(shared, scale, dark: dark) != picture(fresh(), scale, dark: dark) { wrong += 1 }
      check(wrong == 0, "one picture drawn in turn on 1x and 2x, light and dark (\(coloured ? "in colour" : "plain"))", "\(wrong) of 12 differ")
      let differs = try picture(shared, 2, dark: true) != picture(shared, 2, dark: false)
      check(differs == coloured, "…\(coloured ? "and light and dark differ" : "and as a template it is the same in both")")
    }
    LogoColour.showsInMenuBar = false
  }

  static func windows() async throws {
    let suite = "orbit-fault-logo-" + UUID().uuidString, name = KeyboardShortcuts.Name(suite)
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(what: "no defaults") }
    defer { defaults.removePersistentDomain(forName: suite); KeyboardShortcuts.reset(name) }
    let settings = AppSettings(defaults: defaults, shortcutName: name)
    let pickers = NSHashTable<AnyObject>.weakObjects()
    @MainActor func open() -> (NSWindow, OrbitSettingsViewController) {
      OrbitSettingsViewController.lastSelectedTab = .appearance
      let controller = OrbitSettingsViewController(
        settings: settings, onRevealFolder: { _ in }, directPaste: DirectPasteAccess(isTrusted: { false }, openSettings: { _ in }))
      let window = OrbitCueWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 900),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentViewController = controller
      window.setContentSize(NSSize(width: 760, height: 900))
      controller.view.layoutSubtreeIfNeeded()
      return (window, controller)
    }
    for _ in 0..<30 {
      try autoreleasepool {
        let (window, controller) = open()
        let found = all(controller.view).filter { $0 is LogoColourPicker }
        guard found.count == 1 else { throw Failure(what: "\(found.count) pickers") }
        found.forEach(pickers.add)
        window.contentViewController = nil
        window.close()
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    try await Task.sleep(for: .seconds(1))
    check(pickers.allObjects.count <= 1, "Settings opened 30 times: no picker stays and listens", "\(pickers.allObjects.count) alive")

    let store = try ClipStore(directory: makeTemporaryStoreDirectory("fault-logo"))
    let library = LibraryWindow()
    library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {})
    let (window, controller) = open()
    defer { window.contentViewController = nil; library.close() }
    for _ in 0..<4 { library.activeWindow?.displayIfNeeded(); try await Task.sleep(for: .milliseconds(50)) }
    guard let content = library.activeWindow?.contentView,
          let badge = all(content).first(where: { $0 is LogoBadge }),
          let picker = all(controller.view).first(where: { $0 is LogoColourPicker }) else { throw Failure(what: "no Library") }
    let tiles = all(picker).filter { $0.accessibilityRole() == .radioButton }
    var wrong = 0
    for index in [3, 8, 0, 9] {
      let before = badge.bitmapImageRepForCachingDisplay(in: badge.bounds)!
      badge.cacheDisplay(in: badge.bounds, to: before)
      _ = tiles[index].accessibilityPerformPress()
      let after = badge.bitmapImageRepForCachingDisplay(in: badge.bounds)!
      badge.cacheDisplay(in: badge.bounds, to: after)
      if before.tiffRepresentation == after.tiffRepresentation || LogoColour.current != LogoColour.allCases[index] { wrong += 1 }
    }
    check(wrong == 0, "Settings and Library open together: the Library follows each choice", "\(wrong) of 4 wrong")
  }

  static func main() async {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let saved = [LogoColour.key, LogoColour.menuBarKey].map { ($0, UserDefaults.standard.object(forKey: $0)) }
    @MainActor func restore() { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
    do {
      try twoScreens()
      try await windows()
    } catch { restore(); print("STOPPED \(error)"); exit(2) }
    restore()
    print("\(good) of \(good + bad) ok")
    if bad > 0 { exit(1) }
  }
}
