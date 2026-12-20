import AppKit
import ClipCore
import ClipCoreTestSupport

/// Synthetic, offscreen checks for category marks and persistent source-list disclosures.
@main
@MainActor
enum LibraryIconsSidebarAppProbe {
  struct Failure: Error { let message: String }
  static var checks = 0
  static func require(_ condition: Bool, _ message: String) throws {
    checks += 1
    if !condition { throw Failure(message: message) }
  }
  static func descendants(_ view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants($0) }
  }
  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try colors()
      try await sidebar()
      print("PASS category/disclosure checks=\(checks)")
    } catch let error as Failure {
      print("FAIL category/disclosure: \(error.message)")
      exit(1)
    } catch {
      print("FAIL category/disclosure setup")
      exit(1)
    }
  }
  static func rgb(_ color: NSColor) -> SRGBColor {
    let c = color.usingColorSpace(.sRGB)!
    return SRGBColor(r: Double(c.redComponent), g: Double(c.greenComponent), b: Double(c.blueComponent), a: Double(c.alphaComponent))
  }
  static func colors() throws {
    let symbols: [(LibraryCategory, String)] = [(.notes, "text.alignleft"), (.snippets, "text.bubble"),
      (.links, "globe"), (.code, "terminal"), (.files, "doc"), (.images, "photo")]
    for (category, symbol) in symbols {
      try require(category.symbolName == symbol && NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "category symbol mapping")
    }
    var pairs = 0
    var worst = Double.infinity
    for design in LibraryDesign.allCases {
      for light in [false, true] {
        NSApp.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        for contrast in [false, true] {
          for opaque in [false, true] {
            let theme = LibraryTheme.make(design).adjusted(increaseContrast: contrast, reduceTransparency: opaque)
            let c = theme.colors
            let canvas = rgb(c.canvas).withAlpha(1)
            let glow = SRGBColor.composite(rgb(theme.backdropPalette.glow).withAlpha(min(0.45, 0.18 * Double(theme.backdropPalette.intensity))), over: canvas)
            let background = theme.isLight ? SRGBColor.composite(SRGBColor.white.withAlpha(0.42 * Double(theme.backdropPalette.intensity)), over: glow) : glow
            let surface = SRGBColor.composite(rgb(c.surface), over: background)
            let grounds = [surface, SRGBColor.composite(rgb(c.hoverFill), over: surface), SRGBColor.composite(rgb(c.selectedFill), over: surface)]
            for category in LibraryCategory.allCases {
              let ink = rgb(theme.categoryInk(category))
              for ground in grounds {
                let tile = SRGBColor.composite(ink.withAlpha(Double(LibraryTheme.categoryTileAlpha)), over: ground)
                let ratio = SRGBColor.contrastRatio(foreground: ink, over: tile)
                worst = min(worst, ratio)
                pairs += 1
                try require(ratio >= 3, "category symbol/tile contrast: \(category.rawValue) in \(theme.variant.rawValue), increased contrast \(contrast), opaque \(opaque): \(ratio)")
              }
            }
          }
        }
      }
    }
    print("PASS contrast pairs=\(pairs) minimum=\(String(format: "%.3f", worst))")
  }
  static func key(_ code: UInt16) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
  }
  static func png(_ view: NSView, _ path: URL) throws {
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    let scale = view.window?.backingScaleFactor ?? 1
    guard let layer = view.layer,
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale),
            bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw Failure(message: "render bitmap") }
    context.scaleBy(x: scale, y: scale)
    if view.isFlipped {
      context.translateBy(x: 0, y: view.bounds.height)
      context.scaleBy(x: 1, y: -1)
    }
    layer.render(in: context)
    guard let image = context.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw Failure(message: "render PNG") }
    try data.write(to: path, options: .atomic)
  }
  static func sidebar() async throws {
    let directory = try makeTemporaryStoreDirectory("icons-sidebar")
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "com.t84.icons-sidebar." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let store = try ClipStore(directory: directory)
    let file = directory.appendingPathComponent("synthetic.txt")
    try Data("Synthetic file".utf8).write(to: file)
    let clips: [(String, Provider)] = [
      (PasteboardTypes.plainText, .text("https://example.invalid/synthetic")),
      (PasteboardTypes.plainText, .text("swift test --synthetic")),
      (PasteboardTypes.plainText, .text(String(repeating: "Synthetic note. ", count: 12))),
      (PasteboardTypes.plainText, .text("Synthetic snippet")),
      (PasteboardTypes.fileURL, .text(file.absoluteString)),
      (PasteboardTypes.png, .bytes(Synthetic.image(width: 240, height: 160, format: .png, seed: 84)))
    ]
    for (index, clip) in clips.enumerated() {
      _ = try store.ingest(RecordingSnapshot(changeCount: index + 1, [clip]), context: CaptureContext(frontmostAppBundleID: "com.example.synthetic", now: Date(timeIntervalSince1970: Double(index + 1))))
    }
    try await store.drainBackgroundWork()
    let library = LibraryWindow()
    LibraryTheme.select(.graphite, defaults: defaults)
    library.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel, let root = window.contentView else { throw Failure(message: "library setup") }
    for _ in 0..<150 where model.items.count != clips.count || model.stats?.topApps.count != 1 { try await Task.sleep(for: .milliseconds(20)) }
    try require(model.items.count == clips.count, "fixture count")
    try require(Set(model.items.map(LibraryCategory.classify)).count == 6, "fixture categories")
    let headers = descendants(root).compactMap { $0 as? SidebarSectionButton }
    try require(headers.count == 2, "two disclosure headers")
    let categories = headers.first { $0.section == "Categories" }!
    let apps = headers.first { $0.section == "Apps" }!
    let rowCount = library.probeSidebarRows.count
    try require(categories.expanded && apps.expanded, "default expanded")
    try require(categories.canBecomeKeyView && categories.acceptsFirstResponder, "keyboard focus")
    try require(window.makeFirstResponder(categories), "header focus")
    categories.keyDown(with: key(123))
    try require(!categories.expanded && library.probeSidebarRows.count == rowCount - 5, "left collapses category rows")
    try require(window.firstResponder === categories, "focus retained after collapse")
    try require(settings.librarySectionCollapsed("Categories"), "collapse persisted")
    try require(AppSettings(defaults: UserDefaults(suiteName: suite)!).librarySectionCollapsed("Categories"), "fresh settings reads persisted collapse")
    try require(categories.accessibilityRole() == .disclosureTriangle && !categories.isAccessibilityExpanded(), "AX collapsed state")
    try require(categories.accessibilityPerformPress(), "AX press")
    try require(categories.expanded && library.probeSidebarRows.count == rowCount, "AX expands category rows")
    categories.keyDown(with: key(49))
    categories.keyDown(with: key(124))
    try require(categories.expanded, "space then right expands")
    categories.keyDown(with: key(36))
    try require(!categories.expanded, "return collapses")
    categories.keyDown(with: key(124))
    let mouse = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
    apps.mouseDown(with: mouse)
    try require(!apps.expanded && categories.expanded && library.probeSidebarRows.count == rowCount - 1, "mouse collapse independent Apps")
    _ = apps.accessibilityPerformPress()
    let reduced = SidebarSectionButton(section: "Synthetic")
    reduced.reduceMotionProvider = { true }
    reduced.setExpanded(false, animated: true)
    reduced.setExpanded(true, animated: true)
    try require((reduced.layer?.sublayers ?? []).allSatisfy { ($0.animationKeys() ?? []).isEmpty }, "Reduce Motion omits animation")
    try require(SidebarSectionButton.animationDuration <= 0.2, "animation duration bound")
    if let output = ProcessInfo.processInfo.environment["T84_OUT"] {
      let out = URL(fileURLWithPath: output)
      for design in LibraryDesign.allCases {
        for light in [false, true] {
          NSApp.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
          LibraryTheme.select(design, defaults: defaults)
          window.setContentSize(LibraryWindow.targetContentSize)
          window.contentView?.layoutSubtreeIfNeeded()
          try await Task.sleep(for: .milliseconds(250))
          try png(window.contentView!, out.appendingPathComponent("library-\(design.rawValue)-\(light ? "light" : "dark").png"))
        }
      }
      guard let currentRoot = window.contentView else { throw Failure(message: "render root") }
      let currentHeaders = descendants(currentRoot).compactMap { $0 as? SidebarSectionButton }
      for header in currentHeaders { header.keyDown(with: key(123)) }
      try require(currentHeaders.count == 2 && currentHeaders.allSatisfy { !$0.expanded }, "render collapsed sections")
      try await Task.sleep(for: .milliseconds(250))
      try png(currentRoot, out.appendingPathComponent("library-collapsed.png"))
    }
    library.close()
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {})
    guard let reopened = library.activeWindow?.contentView else { throw Failure(message: "reopen") }
    let reopenedHeaders = descendants(reopened).compactMap { $0 as? SidebarSectionButton }
    try require(reopenedHeaders.first { $0.section == "Categories" }?.expanded == !settings.librarySectionCollapsed("Categories"), "reopen restores category state")
    guard let reopenedWindow = library.activeWindow else { throw Failure(message: "missing reopened window") }
    let request = orbitWindowRequest(reopenedWindow)
    try require(request.alpha == 0, "Orbit must request a transparent bench window")
    try require(request.ignoresMouse, "Orbit must request a mouse-transparent bench window")
    try require(!request.shadow && !request.key && !request.main, "Bench window must not request a shadow or focus")
    try require(library.activeWindow?.alphaValue == 0 && library.activeWindow?.ignoresMouseEvents == true, "window remains invisible and inert")
  }
}
