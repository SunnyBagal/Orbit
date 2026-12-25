import AppKit
import ClipCore
import ClipCoreTestSupport

/// The Library preview (synthetic store, disposable defaults, window kept off-screen):
/// - Round 3 distribution: the details own the bottom third of the pane under a hairline, and
///   short content (short text, a wide image) is centred in the top two thirds; tall images and
///   long text take more room (the details get less than a third, about a quarter).
/// - Dynamic preview: a tall image gets a tall frame, a wide one a wide short frame, short text a
///   compact sheet, long text the full height; the text keeps the issue-220 width rule.
/// - Gentle hover: a hovered row is previewed only after the pointer rests on it, and resting on
///   another row ends a click lock (round 3; `LibraryHoverIntentAppProbe` covers the rest).
/// - Aim geometry: moving toward the preview pane is recognised, other moves are not.
/// - Round 6: Reveal and Change keep the same frames in the pane's top-right corner across a text
///   clip, an image clip, a long and a short save path and a scrolled preview; the app + category
///   badge sits right of the details title, above Show More.
/// - Round 7: the path bar's icon glyph, path text and both buttons share the buttons' centre line,
///   for a text clip (lock) and an image clip (folder).
@main
@MainActor
enum LibraryPreviewPaneAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func main() async {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    do {
      try verifyAim()
      try await verify()
      print("Library preview pane: two-thirds/one-third layout, large-content split, fixed Reveal/Change, path bar centre line, header badge, gentle hover and aim geometry passed.")
    } catch {
      print("Library preview pane probe failed: \(error)")
      exit(1)
    }
  }

  static func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
  }

  static func eventually(_ message: String, condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
      try require(ContinuousClock.now < deadline, message)
      try await Task.sleep(for: .milliseconds(15))
    }
  }

  static func verifyAim() throws {
    let pane = CGRect(x: 600, y: 40, width: 400, height: 700)
    let anchor = CGPoint(x: 300, y: 400)
    try require(HoverAim.isAiming(from: anchor, to: CGPoint(x: 380, y: 390), target: pane), "Straight move to the pane not seen as aiming")
    try require(HoverAim.isAiming(from: anchor, to: CGPoint(x: 420, y: 470), target: pane), "Diagonal move toward the pane not seen as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 310, y: 470), target: pane), "Steep move down counted as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 250, y: 400), target: pane), "Move away from the pane counted as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 301, y: 400), target: pane), "A jitter counted as aiming")
    try require(!HoverAim.isAiming(from: anchor, to: CGPoint(x: 620, y: 400), target: pane), "A point inside the pane counted as aiming")
  }

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("library-preview-pane-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let suite = "orbit-library-preview-pane-probe-\(UUID())"
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure(description: "No defaults") }
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    let previousMode = UserDefaults.standard.string(forKey: HoverPreviewMode.defaultsKey)
    defer { UserDefaults.standard.set(previousMode, forKey: HoverPreviewMode.defaultsKey) }
    HoverPreviewMode.current = .gentle

    let longText = (0..<160).map { "Line \($0) of a long synthetic note that wraps across the preview width." }.joined(separator: "\n")
    let clips: [(String, Provider)] = [
      (PasteboardTypes.plainText, .text(longText)),
      (PasteboardTypes.png, .bytes(Synthetic.image(width: 900, height: 1800, format: .png, seed: 3))),
      (PasteboardTypes.png, .bytes(Synthetic.image(width: 2400, height: 600, format: .png, seed: 4))),
      (PasteboardTypes.plainText, .text("A short synthetic sentence.")),
    ]
    for (index, clip) in clips.enumerated() {
      _ = try store.ingest(
        RecordingSnapshot(changeCount: index + 1, [clip]),
        context: CaptureContext(frontmostAppBundleID: "com.example.app\(index)",
                                now: Date(timeIntervalSince1970: 1_765_300_000 + Double(index) * 100)))
    }
    try await store.drainBackgroundWork()

    let controller = LibraryWindow()
    controller.show(store: store, settings: settings, onCopy: { _, _, _ in }, onStoreMutated: {}, onOpenSettings: {})
    defer { controller.close() }
    guard let window = controller.activeWindow, let model = controller.activeModel else {
      throw Failure(description: "Library did not open")
    }
    window.setFrameOrigin(NSPoint(x: -5000, y: -5000)) // never on the owner's screen
    window.setContentSize(NSSize(width: 1340, height: 820))
    try await eventually("Library did not load") { model.items.count == 4 }
    // Newest first: short text, wide image, tall image, long text.
    let short = model.items[0], wide = model.items[1], tall = model.items[2], long = model.items[3]
    try require(wide.panel == .images && tall.panel == .images && short.panel == .text && long.panel == .text,
                "Unexpected item order: \(model.items.map(\.panel))")

    func show(_ item: ItemSummary) async throws -> (content: NSRect, details: NSRect, card: NSRect) {
      controller.benchDrive("item:\(model.items.firstIndex { $0.id == item.id } ?? 0)")
      try await eventually("Preview did not load \(item.panel)") {
        model.selectedID == item.id && !model.isLoadingDetail
          && (item.panel == .text ? model.selectedTextPreview != nil : model.selectedImagePreview != nil)
      }
      window.contentView?.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      let g = try requireValue(controller.previewGeometry, "No preview geometry")
      let card = try requireValue(controller.previewCardFrame, "No preview card")
      // Path bar, preview, details, then the actions at the bottom: in that order, none over another.
      let path = try requireValue(controller.previewPathBarGeometry, "No path bar")
      try require(g.details.minY >= g.content.maxY && g.details.maxY < path.actionsMaxY && path.actionsMaxY <= card.height,
                  "The details are not between the preview and the actions: \(g.details), actions end at \(path.actionsMaxY) of \(card.height)")
      try require(card.height - g.details.maxY >= 44, "The actions have no room under the details: \(g.details) in \(card)")
      try require(g.content.maxY <= g.details.minY - 11, "Content runs into the details: content \(g.content), details \(g.details)")
      try require(abs(g.textWidth - g.textScrollWidth) <= 1, "Text width drifted from its scroll view (issue 220)")
      try requirePathBar(g.content, card)
      try requirePathBarCenterLine(item.panel == .images ? "image clip (folder)" : "text clip (lock)")
      try requireFixedCornerButtons(card, "\(item.panel)")
      try requireBadge()
      return (g.content, g.details, card)
    }

    /// Round 7: the icon's glyph, the path text's cap-height band and both buttons share one centre
    /// line, the buttons' centre, within 1 pt. Glyph boxes, not view frames: a label draws its text
    /// at the top of its frame, and an SF Symbol image carries padding below the glyph.
    var centerLineChecked: Set<String> = []
    func requirePathBarCenterLine(_ what: String) throws {
      let parts = try requireValue(controller.previewPathBarGeometry, "No path bar").parts
      let glyphs = try requireValue(controller.previewPathBarGlyphs, "No path bar glyph boxes")
      try require(glyphs.icon.width > 4 && glyphs.icon.height > 4, "\(what): no icon glyph: \(glyphs.icon)")
      try require(glyphs.text.width > 10 && glyphs.text.height > 4, "\(what): no path text glyph box: \(glyphs.text)")
      let reveal = parts[2], change = parts[3]
      try require(abs(reveal.midY - change.midY) <= 0.5, "\(what): Reveal and Change are not on one line: \(reveal), \(change)")
      let line = change.midY
      for (name, box) in [("icon", glyphs.icon), ("path text", glyphs.text), ("Reveal", reveal)] {
        try require(abs(box.midY - line) <= 1,
                    "\(what): the \(name) centre \(box.midY) is off the buttons' centre line \(line) (\(box))")
      }
      centerLineChecked.insert(what)
    }

    /// Round 6: Reveal and Change sit at one fixed spot in the pane's top-right corner.
    var cornerButtons: [NSRect]?
    func requireFixedCornerButtons(_ card: NSRect, _ what: String) throws {
      let parts = try requireValue(controller.previewPathBarGeometry, "No path bar").parts
      let buttons = Array(parts.suffix(2))
      let margin: CGFloat = card.width <= 400 ? 12 : 18 // the study's path bar padding, narrow and full
      try require(abs(buttons[1].maxX - (card.width - margin)) <= 0.5 && buttons[0].minY <= 16,
                  "\(what): Change is not anchored to the pane's top-right corner: \(buttons[1]) in \(card)")
      if let cornerButtons {
        try require(buttons == cornerButtons, "\(what): Reveal/Change moved: \(cornerButtons) → \(buttons)")
      } else {
        cornerButtons = buttons
      }
    }
    /// Round 6: the badge is on the title line's right, the title ends before it, Show More is under it.
    func requireBadge() throws {
      let h = try requireValue(controller.previewHeaderGeometry, "No details header")
      try require(h.badge.width > 0 && h.badge.height > 0, "No app + category badge in the details header")
      try require(h.title.maxX <= h.badge.minX - 4, "The details title runs into the badge: \(h.title), \(h.badge)")
      // Centred beside the two header lines, name and kind, as in the study (kind is 21 pt under the name).
      let kindLine = try requireValue(controller.probeInspectorParts?.first { $0.name == "kind" }?.frame, "No kind line")
      let lines = (h.title.minY + kindLine.maxY) / 2
      try require(abs(h.badge.midY - lines) <= 2, "The badge is not centred beside the name and kind lines: \(h.title), \(h.badge)")
      try require(h.badge.maxY <= h.more.minY && abs(h.badge.maxX - h.more.maxX) <= 6,
                  "The badge is not above Show More at the right: \(h.badge), \(h.more)")
    }

    /// Round 5: one line at the top of the pane: icon, folder, then Reveal and Change to its right,
    /// in that order, all on the line and above the content; nothing under the actions.
    func requirePathBar(_ content: NSRect, _ card: NSRect) throws {
      let p = try requireValue(controller.previewPathBarGeometry, "No path bar")
      try require(p.bar.width > 0 && p.bar.minY <= 16 && p.bar.minX <= 17, "Path bar is not at the top-left: \(p.bar)")
      try require(p.bar.maxY <= content.minY, "Path bar overlaps the content: \(p.bar), \(content)")
      for (a, b) in zip(p.parts, p.parts.dropFirst()) {
        try require(b.minX >= a.maxX - 0.5, "Path bar parts are out of order: \(p.parts)")
      }
      for part in p.parts {
        try require(part.minY >= p.bar.minY - 0.5 && part.maxY <= p.bar.maxY + 0.5 && part.maxX <= p.bar.maxX + 0.5,
                    "A path bar part leaves its line: \(part) in \(p.bar)")
      }
      try require(card.height - p.actionsMaxY <= 16, "Something sits under the action buttons: actions end at \(p.actionsMaxY) of \(card.height)")
    }
    /// The preview's fixed stage (the study's), and the picture or text centred in it.
    func requireStandard(_ g: (content: NSRect, details: NSRect, card: NSRect), _ what: String) throws {
      try require(g.details.height >= floor(g.card.height / 3) - 1,
                  "\(what): details took less than the standard third: \(g.details.height) of \(g.card.height)")
      // Round 5: the content area starts under the path bar.
      let bar = try requireValue(controller.previewPathBarGeometry, "No path bar").bar
      let areaMid = (bar.maxY + g.details.minY) / 2
      try require(abs(g.content.midY - areaMid) <= 2, "\(what): content is not centred above the details: \(g.content)")
    }
    /// The study's fixed inspector: one stage height for every clip (350 pt at full size, 137 in a short window), between the
    /// path bar and the details, with 13 pt around what it shows.
    func stage(_ g: (content: NSRect, details: NSRect, card: NSRect)) throws -> NSRect {
      let frame = try requireValue(controller.probeInspectorParts?.first { $0.name == "stage" }?.frame, "No stage")
      let bar = try requireValue(controller.previewPathBarGeometry, "No path bar").bar
      try require(frame.minY >= bar.maxY && frame.maxY <= g.details.minY, "The stage is not between the path bar and the details: \(frame)")
      return frame
    }
    /// Large content fills the stage; the stage itself does not move for it.
    func requireFilled(_ g: (content: NSRect, details: NSRect, card: NSRect), _ what: String) throws {
      let s = try stage(g)
      try require(abs(g.content.height - (s.height - 26)) <= 1, "\(what): content does not fill the stage: \(g.content) in \(s)")
    }

    let tallG = try await show(tall)
    try require(tallG.content.height > tallG.content.width * 1.3, "Tall image frame is not tall: \(tallG.content)")
    try requireFilled(tallG, "Tall image")

    let wideG = try await show(wide)
    try require(wideG.content.width > wideG.content.height * 2.5, "Wide image frame is not wide: \(wideG.content)")
    try require(wideG.content.height < tallG.content.height / 2, "Wide image did not get a shorter preview")
    try requireStandard(wideG, "Wide image")

    let shortG = try await show(short)
    try require(shortG.content.height < 120, "Short text sheet is not compact: \(shortG.content)")
    try requireStandard(shortG, "Short text")
    try require(shortG.details == wideG.details, "Details moved between two short clips: \(wideG.details) → \(shortG.details)")

    let longG = try await show(long)
    try require(longG.content.height > shortG.content.height * 3, "Long text did not grow to use the space: \(longG.content)")
    try requireFilled(longG, "Long text")

    try require(centerLineChecked == ["image clip (folder)", "text clip (lock)"],
                "The path bar centre line was not checked for both kinds: \(centerLineChecked)")

    // Round 6: scrolling the preview doesn't move the corner buttons.
    let textScroll = try requireValue(controller.previewTextScrollView, "No text preview scroll view")
    // On a busy Mac the long text can be laid out later than the preview appears.
    func hiddenHeight() -> CGFloat { (textScroll.documentView?.frame.height ?? 0) - textScroll.contentSize.height }
    try await eventually("The long text was not laid out") { hiddenHeight() > 100 }
    textScroll.contentView.scroll(to: NSPoint(x: 0, y: hiddenHeight()))
    textScroll.reflectScrolledClipView(textScroll.contentView)
    try require(textScroll.contentView.bounds.minY > 100, "The long text preview did not scroll")
    window.contentView?.layoutSubtreeIfNeeded()
    try requireFixedCornerButtons(longG.card, "Scrolled long text")

    // Round 6: a long save path truncates before the buttons and moves nothing; a short one neither.
    settings.values.imageExportDirectory = "/Users/example/Documents/Clients/Northwind Traders/Quarterly Reports/2026/Exports/Images/Screenshots/Archive"
    _ = try await show(tall)
    let longPath = try requireValue(controller.previewPathBarGeometry, "No path bar").parts[1]
    settings.values.imageExportDirectory = "/tmp/o"
    _ = try await show(wide)
    let shortPath = try requireValue(controller.previewPathBarGeometry, "No path bar").parts[1]
    try require(longPath.width > shortPath.width * 3, "The path label did not follow the path's length: \(longPath) vs \(shortPath)")
    try require(longPath.maxX <= cornerButtons![0].minX - 8, "The long path reaches the buttons: \(longPath), \(cornerButtons!)")
    _ = try await show(long)

    // The same stage and details whatever the clip is, at both sizes, with nothing over anything.
    var sharpness: [String] = []
    for (size, height) in [(LibraryWindow.minimumContentSize, CGFloat(137)), (NSSize(width: 1340, height: 820), 350)] {
      window.setContentSize(size)
      window.contentView?.layoutSubtreeIfNeeded()
      cornerButtons = nil // they follow the pane's width
      var first: (NSRect, NSRect)?
      for (item, what) in [(short, "short"), (wide, "wide"), (tall, "tall"), (long, "long")] {
        let g = try await show(item), s = try stage(g)
        try require(abs(s.height - height) <= 0.5, "\(what) at \(Int(size.width)): the stage is \(s.height) pt, the study's is \(height)")
        if let first {
          for (a, b) in [(first.0, s), (first.1, g.details)] {
            try require(abs(a.minY - b.minY) <= 0.5 && abs(a.height - b.height) <= 0.5 && abs(a.width - b.width) <= 0.5,
                        "\(what) at \(Int(size.width)): the inspector moved: \(a) → \(b)")
          }
        } else { first = (s, g.details) }
        try require(g.content.minY >= s.minY && g.content.maxY <= s.maxY, "\(what): content leaves the stage: \(g.content) in \(s)")
        let parts = controller.probeInspectorParts ?? []
        let wanted: Set = ["path bar", "stage", "name", "kind", "badge", "rows", "Copy", "Save", "Save As", "pin", "queue", "look"]
        try require(wanted.isSubset(of: Set(parts.map(\.name))), "\(what): inspector parts are missing: \(wanted.subtracting(parts.map(\.name)))")
        for (i, a) in parts.enumerated() { for b in parts.dropFirst(i + 1) {
          try require(!a.frame.intersects(b.frame) || a.frame.intersection(b.frame).width < 0.5 || a.frame.intersection(b.frame).height < 0.5,
                      "\(what) at \(Int(size.width)): \(a.name) \(a.frame) is over \(b.name) \(b.frame)")
        } }
        if item.id == tall.id || item.id == long.id { try requireFilled(g, what) }
        if item.panel == .images {
          // Sharp on a 2x screen: decoded at least at the size it is shown, never far past it.
          let px = try requireValue(controller.probePreviewPixels, "\(what): no preview pixels")
          try require(max(px.decoded.width, px.decoded.height) <= 1200, "\(what): decoded past the 1200 pixel cap: \(px.decoded)")
          try require(px.decoded.width >= px.shown.width - 2 && px.decoded.height >= px.shown.height - 2, "\(what): the preview is blurry")
          sharpness.append("\(what) \(Int(size.width)): shown \(Int(px.shown.width))x\(Int(px.shown.height)) px, decoded \(Int(px.decoded.width))x\(Int(px.decoded.height))")
        }
      }
    }
    print("Preview pixels: " + sharpness.joined(separator: "; "))
    _ = try await show(long)

    // Gentle hover. `long` was just chosen by "click" (bench select locks it); resting on another
    // row ends the lock (round 3), but only after the rest.
    let shortRow = try requireValue(controller.probeRow(of: short.id), "No feed row for the short clip")
    controller.probeHoverRow(shortRow)
    try await Task.sleep(for: .milliseconds(80))
    try require(model.selectedID == long.id, "Gentle hover previewed before the pointer rested")
    try await eventually("Gentle hover never previewed the rested row") { model.selectedID == short.id }

    // Passing over a row without resting does nothing.
    let wideRow = try requireValue(controller.probeRow(of: wide.id), "No feed row for the wide clip")
    controller.probeHoverRow(wideRow)
    try await Task.sleep(for: .milliseconds(60))
    controller.probeHoverRow(shortRow)
    try await Task.sleep(for: .milliseconds(500))
    try require(model.selectedID == short.id, "A row crossed without resting took over the preview")

    // Off: hover never previews.
    HoverPreviewMode.current = .off
    controller.probeHoverRow(nil)
    controller.probeHoverRow(wideRow)
    try await Task.sleep(for: .milliseconds(500))
    try require(model.selectedID == short.id, "Hover previewed with Hover Preview off")
  }

  static func requireValue<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw Failure(description: message) }
    return value
  }
}
