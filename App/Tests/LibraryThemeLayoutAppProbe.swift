import AppKit
import ClipCore
import ClipCoreTestSupport

/// Every Library design shares one layout (round 8): category tiles and thumbnails in one column,
/// the time at the right (on the metadata line in narrow rows), a selection without an outline,
/// and the same buttons. Runs the real window and picker across live switches, off-screen, on a
/// synthetic store. No general pasteboard.
@main
@MainActor
enum LibraryThemeLayoutAppProbe {
  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try await verify()
      print("Library layout: one layout in \(LibraryDesign.allCases.count) designs at both widths, shared buttons, accessible picker and live switching passed.")
    } catch {
      print("Library layout probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func descendants(of view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants(of: $0) }
  }

  static func verify() async throws {
    let directory = try makeTemporaryStoreDirectory("library-theme-layout")
    defer { try? FileManager.default.removeItem(at: directory) }
    let suite = "theme-layout-probe-" + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No test defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }

    let store = try ClipStore(directory: directory)
    let clips: [(String, Provider)] = [
      (PasteboardTypes.plainText, .text("Sample note number one")),
      (PasteboardTypes.png, .bytes(Synthetic.image(width: 300, height: 200, format: .png, seed: 5))),
      (PasteboardTypes.plainText, .text("Sample note number two")),
      (PasteboardTypes.plainText, .text("https://example.org/sample")),
    ]
    for (n, clip) in clips.enumerated() {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: n + 1, [clip]),
        context: CaptureContext(frontmostAppBundleID: "com.example.notes")
      )
    }

    let library = LibraryWindow()
    LibraryTheme.select(.graphite, defaults: defaults)
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, _ in }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel else { throw Failure(description: "No Library") }
    for _ in 0..<150 where model.items.count != clips.count { try await Task.sleep(for: .milliseconds(20)) }
    try require(model.items.count == clips.count, "Fixture did not load")
    guard let selected = model.items.first(where: { $0.panel == .text }) else { throw Failure(description: "No text clip") }
    model.selectItem(selected)

    // The same numbers in every design, so a design can't drift into its own layout.
    var reference: [CGFloat: [NSRect]] = [:]
    for design in Array(LibraryDesign.allCases.reversed()) + [.graphite] {
      LibraryTheme.select(design, defaults: defaults)
      try require(LibraryDesign.stored(in: defaults) == design, "\(design.displayName) was not stored")
      try require(library.activeWindow === window && library.activeModel === model && model.activeSection == .library
                    && model.selectedID == selected.id, "Switching to \(design.displayName) lost the window, section or selection")
      for size in [LibraryWindow.minimumContentSize, LibraryWindow.targetContentSize] {
        window.setContentSize(size)
        window.contentView?.layoutSubtreeIfNeeded()
        let frames = try checkRows(library, model: model, selected: selected.id, design: design, narrow: size.width < 1000)
        try await checkSelectionFill(library, model: model, selected: selected, design: design)
        try checkHeader(library, design: design)
        if let expected = reference[size.width] {
          try require(frames == expected, "\(design.displayName) lays rows out differently at width \(size.width)")
        } else {
          reference[size.width] = frames
        }
      }
      try checkButtons(window, design: design)
    }

    try checkPicker(library, window: window, defaults: defaults)
  }

  static func checkRows(_ library: LibraryWindow, model: LibraryViewModel, selected: ItemID, design: LibraryDesign,
                        narrow: Bool) throws -> [NSRect] {
    let name = "\(design.displayName) (\(narrow ? "narrow" : "wide"))"
    var frames: [NSRect] = []
    var leadingX: Set<CGFloat> = [], leadingSizes: Set<[CGFloat]> = []
    var sawImage = false, sawTile = false
    for item in model.items {
      guard let index = library.probeRow(of: item.id), let row = library.probeRowLayout(index) else {
        throw Failure(description: "\(name): a row is missing")
      }
      let isSelected = item.id == selected
      sawImage = sawImage || row.isImage
      sawTile = sawTile || !row.isImage
      leadingX.insert(row.leading.minX)
      leadingSizes.insert([row.leading.width, row.leading.height])
      try require(row.otherLeadingHidden, "\(name): a row shows both a thumbnail and a tile")
      try require(abs(row.leading.midY - row.bounds.midY) <= 1, "\(name): the tile is not centred in its row")
      // A label draws its text 2 pt inside its frame, so a 7 or 11 pt gap puts the frame at 5 or 9.
      try require(row.title.minX == row.leading.maxX + (narrow ? 5 : 9) && row.meta.minY > row.title.minY && row.meta.minX >= row.title.minX,
                  "\(name): the title and app lines are not stacked beside the tile")

      // The study's row: a 14 pt checkbox, 6 pt inside the highlight, centred, before the tile and clear of it.
      try require(row.checkbox.size == NSSize(width: 14, height: 14) && row.checkbox.minX == row.selection.minX + 6
                    && abs(row.checkbox.midY - row.leading.midY) <= 1 && row.checkbox.maxX + 10 <= row.leading.minX,
                  "\(name): the checkbox is not at the row's left edge")
      try require(!row.checked && abs(row.checkboxStrength - 0.42) < 0.01, "\(name): an unchecked box is not at rest")
      try require(row.timeHidden == narrow, "\(name): the time shows in wide rows only, selected or not")
      let right = row.selection.maxX
      try require((right < 390) == narrow, "\(name): the window width does not give the intended row width")
      try require(row.selection.minX == 14 && row.bounds.width - right == 14, "\(name): the highlight is not inset evenly")
      if narrow {
        try require(row.title.maxX >= right - 14, "\(name): the title does not use the full line")
      } else {
        try require(right - row.time.maxX <= 12 && row.time.maxX < right, "\(name): the time is not at the right edge")
        try require(abs(row.time.midY - row.bounds.midY) <= 1, "\(name): the time is not centred in its row")
        try require(row.title.maxX <= row.time.minX, "\(name): the title runs under the time")
        try require(row.meta.maxX <= row.time.minX, "\(name): the app name runs under the time")
      }
      try require(row.title.maxX <= right && row.meta.maxX <= right, "\(name): text leaves the row")

      let outline = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? RowSelectionView.borderWidth : 0
      try require(row.outlineWidth == (isSelected ? outline : 0), "\(name): unexpected outline, \(row.outlineWidth) pt")
      frames += [row.checkbox, row.leading, row.title, row.meta, row.time, row.selection]
    }
    try require(sawImage && sawTile, "\(name): the fixture needs an image and a text row")
    try require(leadingX.count == 1 && leadingSizes == [narrow ? [34, 30] : [47, 39]], "\(name): thumbnails and tiles don't share a column: \(leadingSizes)")
    return frames
  }

  /// Drawn, not declared: the selected row's fill reaches both ends evenly, with no strip of another
  /// colour, and once another row is selected, the same row draws exactly what an unselected row does.
  static func checkSelectionFill(_ library: LibraryWindow, model: LibraryViewModel, selected: ItemSummary, design: LibraryDesign) async throws {
    guard let window = library.activeWindow, let table = library.probeController?.probeFeedTable,
          let index = library.probeRow(of: selected.id), let other = model.items.first(where: { $0.id != selected.id }),
          let otherIndex = library.probeRow(of: other.id) else { throw Failure(description: "\(design.displayName): no rows to draw") }
    /// Every device pixel of the selection's top band (4 pt in, clear of all labels) and of both end
    /// columns at mid-height, leaving out only a 1.25 pt Increase Contrast outline if one is drawn.
    func samples(_ row: Int) throws -> [[UInt8]] {
      window.displayIfNeeded()
      guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false), let layout = library.probeRowLayout(row), let layer = cell.layer else {
        throw Failure(description: "\(design.displayName): row \(row) is not drawn")
      }
      let scale = 2, w = Int(cell.bounds.width) * scale, h = Int(cell.bounds.height) * scale
      let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
      layer.render(in: context)
      let data = context.data!.assumingMemoryBound(to: UInt8.self)
      let s = layout.selection, inset = Int(ceil(layout.outlineWidth * CGFloat(scale)))
      let left = Int(s.minX) * scale + inset, right = Int(s.maxX) * scale - inset, mid = Int(s.midY) * scale
      func px(_ x: Int, _ y: Int) -> [UInt8] { let o = ((h - 1 - y) * w + x) * 4; return [data[o], data[o + 1], data[o + 2], data[o + 3]] }
      // Both straight edges, their full height between the rounded corners, 4 pt in from each side.
      let round = Int(ceil(LibraryTokens.radii.row)) + 1 // past the design's own rounded corners
      let straight = (round * scale)..<(Int(s.height) - round) * scale
      let ends = straight.flatMap { y in (left..<(left + 4 * scale)).map { px($0, y) } + ((right - 4 * scale)..<right).map { px($0, y) } }
        + (left..<(left + 6 * scale)).map { px($0, mid) }
      let corner = max(10, round) * scale // the corners are rounded: the band starts past them
      let band = [4 * scale, Int(s.height - 4) * scale].flatMap { y in ((left + corner)..<(right - corner)).map { px($0, y) } }
      return ends + band
    }
    let lit = try samples(index)
    let counts = Dictionary(lit.map { $0.map(Int.init) }.map { ($0, 1) }, uniquingKeysWith: +)
    // Even to within 4 of 255 per channel: an edge's antialiasing, never a strip of another colour.
    let even = lit.allSatisfy { p in zip(p, lit[0]).allSatisfy { abs(Int($0) - Int($1)) <= 4 } }
    try require(even, "\(design.displayName): the selected row's fill is uneven or has a strip: \(counts.sorted { $0.value > $1.value }.prefix(4)) first odd at \(lit.firstIndex { $0 != lit[0] } ?? -1) of \(lit.count)")
    let unselected = try samples(otherIndex)
    try require(lit[0] != unselected[0], "\(design.displayName): the selected row draws no fill")
    model.selectItem(other)
    for _ in 0..<30 where model.selectedID != other.id { try await Task.sleep(for: .milliseconds(20)) }
    let reused = try samples(index), plain = try samples(library.probeRow(of: model.items.first { $0.id != selected.id && $0.id != other.id }!.id)!)
    try require(reused == plain, "\(design.displayName): a deselected row keeps some of its selection")
    // Every unselected row's highlight is clear, with no border: a strip shared by all of them shows here.
    for row in 0..<table.numberOfRows where row != (library.probeRow(of: other.id) ?? -1) {
      guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { throw Failure(description: "\(design.displayName): row \(row) has no cell") }
      let highlights = cell.subviews.compactMap { $0 as? RowSelectionView }
      try require(highlights.count == 1, "\(design.displayName): row \(row) has \(highlights.count) highlights")
      for highlight in highlights {
        // Hovered or not, an unselected row has no outline and nothing inside its highlight; only a
        // hovered one may have a fill.
        let fill = highlight.layer?.backgroundColor?.alpha ?? 0
        let residue = (highlight.layer?.sublayers ?? []).filter { !$0.isHidden && $0.opacity > 0 }
        try require((fill == 0 || highlight.state == .hovered) && highlight.layer?.borderWidth == 0 && residue.isEmpty,
                    "\(design.displayName): unselected row \(row) draws a highlight")
      }
    }
    model.selectItem(selected)
    for _ in 0..<30 where model.selectedID != selected.id { try await Task.sleep(for: .milliseconds(20)) }
  }

  /// The header lines up with the cards below it, and its text and button are centred in it.
  static func checkHeader(_ library: LibraryWindow, design: LibraryDesign) throws {
    guard let h = library.headerLayout else { throw Failure(description: "No header") }
    let name = design.displayName
    let left: CGFloat = 18, right = h.preview.minX
    if let plate = h.plate {
      try require(plate.minX == left && plate.maxX == right, "\(name): the header card is wider or narrower than the cards below")
      try require(h.heading.minX - plate.minX == 16 && plate.maxX - h.button.maxX == 16, "\(name): the header's side insets differ")
      try require(h.search.minY - plate.maxY == 12, "\(name): the gap under the header is not the cards' gap")
      let text = h.heading.union(h.stats)
      try require(abs(text.midY - plate.midY) <= 1 && abs(h.button.midY - plate.midY) <= 1, "\(name): the header's content is off centre")
    } else {
      // The study's header sits on the list pane itself: the heading at its margin, Export at its end.
      try require(h.heading.minX == left && right - h.button.maxX == 17, "\(name): the header is not aligned with the list: \(h)")
      try require(abs(h.button.midY - h.heading.midY) <= 1, "\(name): Export is not on the heading's line")
    }
    try require(h.heading.minX == h.stats.minX && h.heading.maxX <= h.button.minX, "\(name): the header's text is misaligned")
  }

  static func checkButtons(_ window: NSWindow, design: LibraryDesign) throws {
    guard let root = window.contentView else { throw Failure(description: "No content view") }
    let buttons = descendants(of: root).compactMap { $0 as? StudyButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
    let expected: [(String, StudyButton.Look)] = [("Copy", .copy), ("Save .txt", .pill), ("Save As…", .pill), ("Reveal", .pill), ("Change", .pill)]
    for (title, look) in expected {
      try require(buttons.contains { $0.accessibilityLabel() == title && $0.look == look && $0.isEnabled }, "\(design.displayName): no \(title) button in its shared style")
    }
    try require(buttons.contains { $0.accessibilityLabel() == "Export text clips" && $0.look == .square }, "\(design.displayName): no Export button")
    try require(buttons.allSatisfy { $0.palette.isLight == LibraryTheme.make(design).isLight },
                "\(design.displayName): a button kept another design's palette")
  }

  /// The picker in Settings: every design has an unclipped, correctly selected tile at both widths,
  /// and a switch made there keeps the open Settings section.
  static func checkPicker(_ library: LibraryWindow, window: NSWindow, defaults: UserDefaults) throws {
    library.benchDrive("settings:appearance")
    LibraryTheme.select(.harbor, defaults: defaults)
    try require(library.activeWindow === window && library.activeModel?.activeSection == .settings,
                "Design switch lost the open settings session")
    for size in [LibraryWindow.minimumContentSize, LibraryWindow.targetContentSize] {
      window.setContentSize(size)
      window.layoutIfNeeded()
      guard let root = window.contentView else { throw Failure(description: "No content view") }
      root.layoutSubtreeIfNeeded()
      let tiles = descendants(of: root).filter { $0.accessibilityRole() == .radioButton }
      for design in LibraryDesign.allCases {
        guard let tile = tiles.first(where: { $0.accessibilityLabel()?.hasPrefix(design.displayName + " design") == true }),
              let parent = tile.superview, parent.bounds.contains(tile.frame),
              (tile.accessibilityValue() as? Int) == (design == .harbor ? 1 : 0)
        else { throw Failure(description: "Missing, clipped or incorrectly selected design at width \(size.width)") }
        try require(!tiles.contains { $0 !== tile && $0.superview === parent && $0.frame.intersects(tile.frame) },
                    "Overlapping design tiles")
      }
    }
  }
}
