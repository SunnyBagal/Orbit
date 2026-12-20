import AppKit
import ClipCore
#if canImport(ClipCoreTestSupport)
import ClipCoreTestSupport
#endif

/// Classic's Library against the approved study, on synthetic clips only: real checkboxes and
/// their edge cases, bulk actions, Collections, and matched captures. The offscreen guard with sound muting is required.
@main @MainActor
struct StudyLibraryAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ what: String, line: Int = #line) throws {
    if !ok { throw Failure(description: "\(what) (line \(line))") }
  }

  static func main() async {
    do {
      try await verify()
      print("Study Library probe passed")
    } catch {
      print("Study Library probe failed: \(error)")
      exit(1)
    }
  }

  /// Soft folded shapes in the study's spirit, drawn here so no file or outside picture is used.
  static func picture(_ seed: Int) -> Data {
    let w = 1360, h = 952
    let palettes: [[UInt32]] = [
      [0x28124B, 0xFD7373, 0xFFE1C2, 0xE42962, 0x36114C], [0x13629F, 0x8BD9F2, 0xFFF6E2, 0x539CA4, 0x08303E],
      [0x0B5D3B, 0x58C98B, 0xD4FFE8, 0x1C8A4D, 0x1B2A06], [0x13143A, 0x7667C2, 0xF8C6E1, 0x666295, 0x101735],
      [0x10245C, 0x3D8DDB, 0xBFE5FF, 0x7B4BD0, 0x130B33], [0x2B1557, 0xA34AB8, 0xFFD0A8, 0x5E2A83, 0x170A2E],
      [0x9D3E57, 0xEF7548, 0xFFEABA, 0xC04D37, 0x35142C], [0x071632, 0x286094, 0x6BDBCF, 0x285784, 0x070D23],
      [0xB76154, 0xFFB772, 0xFFF4D0, 0xCF8156, 0x451C2B]]
    let p = palettes[seed % palettes.count].map { NSColor.study($0).cgColor }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    func gradient(_ colors: [CGColor], _ a: CGPoint, _ b: CGPoint) {
      c.drawLinearGradient(CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    gradient([p[0], p[1], p[2]], CGPoint(x: 0, y: h), CGPoint(x: 260, y: 150))
    c.setFillColor(NSColor.study(0xFFF8DF).cgColor)
    if seed % 2 == 1 { c.fillEllipse(in: CGRect(x: 380, y: 560, width: 190, height: 190)) }
    for layer in 0..<3 {
      let path = CGMutablePath()
      path.move(to: .zero)
      for x in stride(from: 0, through: w, by: 8) {
        let t = Double(x) / Double(w)
        path.addLine(to: CGPoint(x: Double(x), y: 560 - Double(layer) * 170 + 120 * sin(t * 4.2 + Double(layer) * 1.4 + Double(seed)) + 40 * cos(t * 11 + Double(seed))))
      }
      path.addLine(to: CGPoint(x: w, y: 0))
      path.closeSubpath()
      c.saveGState()
      c.addPath(path)
      c.clip()
      gradient([p[(layer + 2) % 5], p[3], p[4]], CGPoint(x: 0, y: 640 - layer * 150), CGPoint(x: 300, y: 0))
      c.restoreGState()
    }
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
  }

  /// The shape, its page and its rail drawn together over a synthetic desktop, as they sit on screen.
  static func composite(_ geometry: NotchGeometry, outline: CGPath?, panels: [NSWindow?], to name: String) throws {
    guard let root = ProcessInfo.processInfo.environment["ORBIT_SYNTHETIC_RENDER"] else { return }
    let size = CGSize(width: 1440, height: 620), origin = CGPoint(x: geometry.screenFrame.minX, y: geometry.screenFrame.maxY - size.height)
    let context = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: 2, y: 2)
    let desk = CGGradient(colorsSpace: nil, colors: [NSColor.study(0x3B1B6E).cgColor, NSColor.study(0xFD7373).cgColor, NSColor.study(0xFFE1C2).cgColor] as CFArray, locations: nil)!
    context.drawLinearGradient(desk, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])
    context.translateBy(x: -origin.x, y: -origin.y)
    if let outline {
      context.saveGState()
      context.setShadow(offset: CGSize(width: 0, height: -28), blur: 92, color: NSColor.study(0x070720).withAlphaComponent(0.24).cgColor)
      context.addPath(outline)
      context.setFillColor(.black)
      context.fillPath()
      context.restoreGState()
    }
    for window in panels.compactMap({ $0 }) {
      guard let view = window.contentView, let layer = view.layer else { continue }
      view.layoutSubtreeIfNeeded()
      view.displayIfNeeded()
      context.saveGState()
      context.translateBy(x: window.frame.minX, y: window.frame.minY)
      layer.render(in: context)
      context.restoreGState()
    }
    try NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(root)/\(name).png"))
  }

  static func verifyNotch(store: ClipStore, hub: OrbitWorkspace, now: Date, ids: [ItemID]) async throws {
    let source = NotchGeometry(screenFrame: NSRect(x: -5000, y: 0, width: 1440, height: 960), menuBarHeight: 32, notchWidth: 204)
    let app = OrbitApp { _, _, _, _ in }
    let clips = NotchGeometry(screenFrame: source.screenFrame, menuBarHeight: 32, notchWidth: 204, panelSize: NSSize(width: 440, height: 473))
    app.configureHistoryPanels(store: store, geometry: clips)
    let notch = app.workspaceNotch
    let expected: [(WorkspaceNotch.Destination, String, CGFloat, CGFloat)] = [
      (.home, "home", 1080, 227), (.tool(.calendar), "date", 668, 326), (.tool(.shelves), "shelf", 696, 382),
      (.tool(.agents), "agents", 510, 241), (.tool(.activity), "watch", 450, 335)]
    for (page, name, width, height) in expected {
      let g = notch.showDestination(page, in: source, store: store)
      if let calendar = (notch.page as? NotchCalendarPage)?.calendar {
        let day = Calendar.current.startOfDay(for: now)
        calendar.offscreenAgenda = [("Design review", 10.0, 0.75, 0x78BDFF), ("Release planning", 15.0, 0.5, 0xE6ADFF)].map {
          Appointment(title: $0.0, startDate: day.addingTimeInterval($0.1 * 3600), endDate: day.addingTimeInterval(($0.1 + $0.2) * 3600), isAllDay: false, color: .study(UInt32($0.3)))
        }
      }
      try await Task.sleep(for: .milliseconds(650))
      try require(g.shellRect.width == width && abs(g.shellRect.height - height) < 1, "\(name) is \(g.shellRect.size), the study's is \(width) × \(height)")
      try require(notch.railFrame?.height == 41 && notch.railFrame?.maxY == g.panelsRect.minY - 10, "The rail sits 10 pt under \(name)")
      try composite(source, outline: notch.shell.presented, panels: [notch.surface, notch.rail], to: "notch-" + name)
    }
    // Leaving for another page turns the same shape: sampled on the way from Watch to Workspace.
    _ = notch.showDestination(.home, in: source, store: store)
    var widths: [Int] = []
    for step in 0..<6 {
      try await Task.sleep(for: .milliseconds(step == 0 ? 16 : 38))
      widths.append(Int(notch.shell.presented?.boundingBox.width ?? 0))
      try composite(source, outline: notch.shell.presented, panels: [notch.surface, notch.rail], to: "notch-move-\(step)")
    }
    print("Watch to Workspace, shape width sampled on the way: \(widths)")
    try require(zip(widths, widths.dropFirst()).allSatisfy { $0 <= $1 + 12 }, "The shape went backwards: \(widths)")
    notch.setEditing(true)
    try await Task.sleep(for: .milliseconds(400))
    try composite(source, outline: notch.shell.presented, panels: [notch.surface, notch.rail], to: "notch-edit")
    notch.setEditing(false)
    notch.hide()
    app.open(.hover, in: clips)
    try await Task.sleep(for: .milliseconds(900))
    let panels = NSApp.windows.compactMap { $0 as? OrbitPanel }.filter { $0.isVisible && $0.frame.width == 440 }.sorted { $0.frame.minX < $1.frame.minX }
    try require(panels.count == 2, "Clipboard shows its two halves")
    try composite(source, outline: notch.shell.presented, panels: panels + [notch.rail], to: "notch-clips")
    notch.close?()
    try await Task.sleep(for: .milliseconds(500))
    try require(!notch.shell.isVisible, "Collapse leaves nothing on screen")
  }

  // Read this fixture's stored ZIP records independently of the exporter.
  static func verifyArchive(_ bytes: Data, entries: [(String, String)]) throws {
    var cursor = 0
    func take(_ count: Int) throws -> Data {
      try require(count <= bytes.count - cursor, "Truncated ZIP")
      defer { cursor += count }
      return bytes.subdata(in: cursor..<(cursor + count))
    }
    func number(_ size: Int) throws -> Int {
      try take(size).reversed().reduce(0) { ($0 << 8) | Int($1) }
    }
    func expect(_ value: Int, _ size: Int = 2) throws {
      try require(try number(size) == value, "Unexpected ZIP field")
    }
    func header(_ name: String, _ contents: Data) throws {
      try expect(20)
      try expect(0x0800)
      try expect(0) // stored
      _ = try take(4) // time and date
      var crc = UInt32.max
      for byte in contents {
        crc ^= UInt32(byte)
        for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB88320) }
      }
      try expect(Int(~crc), 4)
      try expect(contents.count, 4)
      try expect(contents.count, 4)
      try expect(name.utf8.count)
      try expect(0) // no extra fields
    }
    var offsets: [Int] = []
    for (name, text) in entries {
      offsets.append(cursor)
      try expect(0x04034B50, 4)
      let contents = Data(text.utf8)
      try header(name, contents)
      try require(try take(name.utf8.count) == Data(name.utf8), "Wrong ZIP name")
      try require(try take(contents.count) == contents, "Wrong ZIP contents")
    }
    let directory = cursor
    for (index, entry) in entries.enumerated() {
      let (name, text) = entry
      try expect(0x02014B50, 4)
      _ = try take(2) // creator version
      try header(name, Data(text.utf8))
      try expect(0) // comment length
      try expect(0) // disk
      _ = try take(6) // attributes
      try expect(offsets[index], 4)
      try require(try take(name.utf8.count) == Data(name.utf8), "Wrong ZIP directory name")
    }
    let size = cursor - directory
    try expect(0x06054B50, 4)
    try expect(0, 4)
    try expect(entries.count)
    try expect(entries.count)
    try expect(size, 4)
    try expect(directory, 4)
    try expect(0)
    try require(cursor == bytes.count, "Trailing ZIP bytes")
  }

  static var mode: String { ProcessInfo.processInfo.environment["ORBIT_LIGHT_PROBE"] == "1" ? "light" : "dark" }

  static func verify() async throws {
    try requireOrbitGuard()
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let folder = try makeTemporaryStoreDirectory("study-library-probe")
    let output = folder.appendingPathComponent("Saved", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    let store = try ClipStore(directory: folder.appendingPathComponent("store", isDirectory: true))
    let hub = OrbitWorkspace.shared
    let now = Date()

    // The study's twenty clips: nine pictures, nine texts, two files, newest first.
    let texts = ["https://orbit.design/preview", "Review the new calendar", "swift test --parallel", "Send the final exports", "https://developer.apple.com",
                 "git switch main", "Friday at 11 works for me",
                 "Write a short launch announcement for Orbit. Focus on the new shelves and include one example that shows how a clip moves.", "https://example.org/brief"]
    let apps = ["com.apple.Safari", "com.apple.Notes", "com.apple.Terminal", "com.apple.reminders", "com.apple.Safari", "com.apple.Terminal", "com.apple.mail", "com.apple.Notes", "com.apple.Safari"]
    let imageApps = ["com.apple.Preview", "com.apple.Safari", "com.apple.Preview", "com.apple.Preview", "com.apple.Photos", "com.apple.Photos", "com.apple.Safari", "com.apple.Preview", "com.apple.Photos"]
    let minutes = [2, 11, 23, 44, 71, 120, 320, 485, 520, 641, 738, 873, 943, 1104, 1325, 1782, 1980, 2156, 3000, 3440]
    var ids: [ItemID] = Array(repeating: ItemID(""), count: 20), change = 0
    func ingest(_ reps: [(String, Provider)], app: String, at date: Date) throws -> ItemID {
      change += 1
      guard case .stored(let id) = try store.ingest(RecordingSnapshot(changeCount: change, reps), context: CaptureContext(frontmostAppBundleID: app, now: date)) else {
        throw Failure(description: "A synthetic clip was not stored")
      }
      return id
    }
    for n in (0..<20).reversed() {
      let date = now.addingTimeInterval(-60 * Double(minutes[n]))
      if n < 9 { ids[n] = try ingest([(PasteboardTypes.png, .bytes(picture(n)))], app: imageApps[n], at: date) }
      else if n < 18 { ids[n] = try ingest([(PasteboardTypes.plainText, .text(texts[n - 9]))], app: apps[n - 9], at: date) }
      else {
        let file = folder.appendingPathComponent(n == 18 ? "Launch checklist.txt" : "Milestones.csv")
        try Data((n == 18 ? "Review the panel colours\n" : "Task,State\nPrototype,Ready\n").utf8).write(to: file)
        ids[n] = try ingest([(PasteboardTypes.fileURL, .bytes(file.dataRepresentation)), (PasteboardTypes.plainText, .text(file.lastPathComponent))], app: "com.apple.finder", at: date)
      }
    }
    try await store.drainBackgroundWork()
    for n in [9, 0, 10, 3, 11, 1] { try store.pin(ids[n]) }
    /// A session that began `ago` seconds back, with each change the given seconds after its start.
    func session(_ app: String, _ bundle: String, _ agent: String?, _ ago: Double, _ changes: [(WatchSession.State, Double)], _ percent: Int?) -> WatchSession {
      let start = now.addingTimeInterval(-ago)
      var s = WatchSession(app: app, bundle: bundle, agent: agent, started: start, resumed: start)
      for (state, after) in changes { s.change(to: state, at: start.addingTimeInterval(after)) }
      s.percent = percent
      if percent != nil { s.lastSignal = now }
      return s
    }
    hub.update { record in
      func shelf(_ group: String, _ name: String, _ tint: ShelfTint, _ items: [Int]) -> Shelf {
        var shelf = Shelf(id: UUID(), tint: tint, group: group, name: name)
        shelf.ids = items.map { ids[$0].rawValue }
        return shelf
      }
      record.shelves = [shelf("Personal", "Inspiration", .blue, [0, 3, 1]), shelf("Personal", "Writing", .orange, [10, 12, 15]),
                        shelf("Projects", "Orbit", .purple, [6, 2, 9, 11, 18, 19])]
      record.queue = [10, 3, 9].map { ids[$0].rawValue }
      record.sessions = [
        session("Xcode", "com.example.xcode", nil, 493, [], 64),
        session("Terminal", "com.example.terminal", nil, 2212, [(.paused, 782)], nil),
        session("Terminal", "com.example.terminal", "Claude", 640, [(.attention, 41)], nil),
        session("Xcode", "com.example.xcode", "Codex", 1500, [], 38),
        session("Finder", "com.example.finder", nil, 4383, [(.success, 872)], nil),
        session("Chrome", "com.example.chrome", "Gemini", 3900, [(.paused, 600), (.running, 700), (.success, 1500)], nil),
        session("Xcode", "com.example.xcode", nil, 8705, [(.failure, 814)], nil)]
    }

    let suite = "orbit-study-library-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: LibraryDesign.matchSystemKey)
    defaults.set(mode == "light", forKey: LibraryDesign.prefersLightKey)
    UserDefaults.standard.set(false, forKey: LibraryDesign.matchSystemKey)
    UserDefaults.standard.set(mode == "light", forKey: LibraryDesign.prefersLightKey)
    LibraryTheme.reloadFromDefaults(defaults)
    try require(LibraryTheme.current.design == .classic, "Classic is the design when none was chosen")
    let settings = AppSettings(defaults: defaults)
    settings.values.imageExportDirectory = output.path
    settings.values.secureTextExportDirectory = output.path
    var copiedTexts: [String] = [], copiedIDs: [ItemID] = []
    let library = LibraryWindow()
    func show(_ section: LibrarySection) {
      library.show(store: store, settings: settings, section: section, onCopy: { id, _, done in
        copiedIDs.append(id)
        done(.init(result: .copiedOnly))
      }, onStoreMutated: {}, onCopyText: { { text in copiedTexts.append(text ?? "-"); return .copied } })
    }
    show(.library)
    guard let window = library.activeWindow, let model = library.activeModel, let content = window.contentView else { throw Failure(description: "No Library window") }
    func settle(_ ms: Int = 260) async throws { try await Task.sleep(for: .milliseconds(ms)); content.layoutSubtreeIfNeeded() }
    func size(_ w: CGFloat, _ h: CGFloat) async throws { window.setContentSize(NSSize(width: w, height: h)); try await settle(120) }
    /// An offscreen render can't blur a desktop and paints the glass flat gray. Leaving it out keeps
    /// the app's own translucent wash, which the gallery then lays over a synthetic blurred desktop.
    func hideGlass(_ view: NSView) {
      if view is NSVisualEffectView { view.isHidden = true }
      view.subviews.forEach(hideGlass)
    }
    func capture(_ name: String) async throws {
      guard let root = ProcessInfo.processInfo.environment["ORBIT_SYNTHETIC_RENDER"] else { return }
      hideGlass(content)
      try await settle(420)
      library.benchDrive("render:\(root)/\(name).png")
    }
    func wait(_ what: String, _ ok: () -> Bool) async throws {
      for _ in 0..<80 { if ok() { return }; try await Task.sleep(for: .milliseconds(40)) }
      throw Failure(description: "Timed out: \(what)")
    }
    /// A press on the control under its own centre: hit testing, mouse down, then up.
    func press(_ control: NSControl) throws {
      content.layoutSubtreeIfNeeded()
      let point = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
      guard let root = window.contentView?.superview, let hit = root.hitTest(root.convert(point, from: nil)), hit === control || hit.isDescendant(of: control) else {
        throw Failure(description: "\(type(of: control)) is covered or clipped")
      }
      func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 7, clickCount: 1, pressure: 1)!
      }
      NSApp.postEvent(event(.leftMouseUp), atStart: true)
      hit.mouseDown(with: event(.leftMouseDown))
    }
    func button(_ name: String, in view: NSView? = nil) throws -> NSButton {
      func find(_ v: NSView) -> NSButton? {
        guard !v.isHidden else { return nil }
        if let b = v as? NSButton, b.title == name || b.accessibilityLabel() == name || b.accessibilityLabel()?.hasPrefix(name + ", ") == true { return b }
        for child in v.subviews { if let b = find(child) { return b } }
        return nil
      }
      guard let found = find(view ?? content) else { throw Failure(description: "No \(name) button") }
      return found
    }
    guard let controller = library.probeController else { throw Failure(description: "No controller") }

    // 1 · Clipboard: geometry, then checkboxes.
    try await wait("the first page") { model.items.count == 20 && model.stats != nil }
    try await size(1250, 815)
    try await wait("the preview") { model.selectedImagePreview != nil }
    try await capture("clipboard")
    let row = try { () throws -> LibraryRowLayout in
      guard let r = library.probeRowLayout(1) else { throw Failure(description: "No row") }
      return r
    }()
    try require(row.selection.height == 59 && row.leading.size == NSSize(width: 47, height: 39), "Row and art match the study: \(row.selection.height), \(row.leading.size)")
    try require(row.checkbox.size == NSSize(width: 14, height: 14) && row.checkbox.minX - row.selection.minX == 6, "The box is 14 pt, 6 pt inside the row")
    try require(row.leading.minX - row.selection.minX == 32 && abs(row.checkboxStrength - 0.42) < 0.01, "Row inset 32, box at 0.42 at rest")
    func box(_ row: Int) throws -> StudyCheckbox {
      guard let b = controller.probeCheckbox(row) else { throw Failure(description: "No checkbox in row \(row)") }
      return b
    }
    library.probeHoverRow(1)
    try require(try box(1).strength == 1, "Hover shows the box at full strength")
    library.probeHoverRow(nil)
    try press(try box(0))
    try press(try box(2))
    try require(model.marks.ids == [ids[0], ids[2]] && model.selectedID == ids[2], "Checks keep their order and focus the last one")
    try require(controller.probeInspector.count == "2 selected" && !controller.probeInspector.canCopy && controller.probeInspector.save == "Save ZIP", "Two pictures: no Copy, Save ZIP: \(controller.probeInspector)")
    try await wait("the second picture") { model.selectedImagePreview != nil }
    try await capture("checked")
    library.probeHoverRow(5)
    try await settle(300)
    try require(model.selectedID == ids[2], "Hover leaves the focus alone while clips are checked")
    library.probeHoverRow(nil)
    try press(try button("Select all"))
    try require(model.marks.count == 20 && controller.probeInspector.selectAll == "Deselect all", "Select all reaches every clip")
    try await capture("all")
    try press(try button("Deselect all"))
    try require(model.marks.isEmpty && controller.probeInspector.count.isEmpty, "Deselect all clears them")

    // Texts join in the order they were checked; files stop Copy; nothing is dropped quietly.
    for r in [11, 9, 10] { library.probeScrollFeed(toRow: r); try press(try box(r)) }
    try require(controller.probeInspector.canCopy && controller.probeInspector.save == "Save .txt", "Texts copy and save together")
    try press(try button("Copy"))
    try await wait("the joined copy") { !copiedTexts.isEmpty }
    try require(copiedTexts == [[texts[2], texts[0], texts[1]].joined(separator: "\n")], "Checked order decides the copy")
    library.probeScrollFeed(toRow: 18)
    try press(try box(18))
    try require(!controller.probeInspector.canCopy && controller.probeInspector.save == "Save ZIP", "A file with texts saves as an archive")
    let archive = await model.savePicked()
    guard let archive else { throw Failure(description: "No archive") }
    try verifyArchive(Data(contentsOf: archive), entries: [
      ("Text-1.txt", texts[2]), ("Text-2.txt", texts[0]), ("Text-3.txt", texts[1]),
      ("Launch checklist.txt", "Review the panel colours\n")
    ])
    let access = try FileManager.default.attributesOfItem(atPath: archive.path)[.posixPermissions] as? Int
    try require(access == 0o600, "The archive is private")

    // Resets: search, scope, section. A row click clears checks and focuses one clip.
    model.updateQuery("git")
    try require(model.marks.isEmpty, "A new search clears checks at once")
    try await wait("the search") { model.items.count == 1 }
    model.updateQuery("")
    try await wait("the full list") { model.items.count == 20 }
    try press(try box(0))
    model.selectScope(.images)
    try require(model.marks.isEmpty, "A new filter clears checks")
    try await wait("images") { model.items.count == 9 }
    try press(try box(1))
    model.selectScope(.all)
    try await wait("all") { model.items.count == 20 }
    try require(model.marks.isEmpty && (try box(1)).state == .off, "A reused row shows no stale check")

    // A checked clip that disappears is never acted on.
    try press(try box(4))
    try press(try box(5))
    try store.delete(ids[4])
    let refused = await model.savePicked()
    try require(refused == nil && model.marks.ids == [ids[5]], "A save stops when a checked clip is gone, and unchecks it")
    model.loadFirstPage(keepingLoadedCount: true)
    try await wait("the shorter list") { model.items.count == 19 }
    try require(model.marks.ids == [ids[5]], "The other check survives the refresh")
    model.deletePicked()
    try await wait("the delete") { model.items.count == 18 }
    try require(model.marks.isEmpty && model.canUndoDelete, "Deleting checked clips can be undone")
    _ = model.undoPendingDelete()
    try await wait("the undo") { model.items.count == 19 }

    // Keyboard: Space looks, Shift-Space checks, arrows keep checks, Command-A checks all.
    func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ chars: String = " ") -> NSEvent {
      NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil,
                       characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
    }
    guard let list2 = controller.probeFeedTable else { throw Failure(description: "No list") }
    window.makeFirstResponder(list2)
    list2.keyDown(with: key(49))
    try require(controller.probeQuickLookOpen, "Space opens Quick Look")
    try await capture("quicklook")
    window.firstResponder?.keyDown(with: key(49))
    try require(!controller.probeQuickLookOpen && window.firstResponder === list2, "Space closes it and returns the keyboard")
    list2.keyDown(with: key(49, .shift))
    list2.keyDown(with: key(125))
    list2.keyDown(with: key(49, .shift))
    try require(model.marks.count == 2, "Shift-Space checks with the keyboard")
    _ = list2.performKeyEquivalent(with: key(0, .command, "a"))
    try require(model.allMarked, "Command-A checks every clip")
    try require((try box(0)).accessibilityRole() == .checkBox && (try box(0)).accessibilityValue() as? Int == 1 && (try box(0)).accessibilityLabel()?.contains("Select") == true,
                "VoiceOver reads a checked box with a name")
    model.resetMarks()
    for (w, h) in [(860.0, 560.0), (1340.0, 820.0)] {
      try await size(w, h)
      try await capture("clipboard-\(Int(w))")
    }
    try await size(1160, 770)

    // 3 · Collections.
    show(.tool(.shelves))
    try await wait("the items table") { controller.probeCollections.rows.count == 12 }
    try await capture("collections")
    let page = controller.probeCollections
    try require(page.cards.count == 3 && page.cards[0].art.frame.size == FolderArt.size, "Three full-size folders")
    page.cards[0].setHovered(true)
    try await capture("folder-hover")
    page.cards[0].setHovered(false)
    page.asList = true
    try await capture("collections-list")
    page.asList = false
    page.query = "writing"
    try require(page.cards.count == 1 && page.rows.count == 3, "Search finds a shelf and its items")
    page.query = "milestones"
    try require(page.cards.count == 1 && page.rows.count == 1, "Search finds an item on its shelf: \(page.cards.count), \(page.rows.count)")
    page.query = ""
    page.scroll.contentView.scroll(to: NSPoint(x: 0, y: 60))
    let target = page.rows.firstIndex { $0.entry.print.title == "git switch main" }
    try require(target == nil, "Only shelved items are listed")
    let file = page.rows.firstIndex { $0.entry.print.title == "Milestones.csv" }!
    page.onOpen?(page.rows[file].owner.id, page.rows[file].entry.id)
    try await wait("the shelf on its item") { model.items.count == 6 && model.selectedID == ids[19] }
    try press(try button("Back to shelves"))
    try await settle()
    try require(!page.isHidden && page.scroll.contentView.bounds.minY == 60, "Back keeps the grid's place")
    page.scroll.contentView.scroll(to: .zero)
    try press(page.cards.first { $0.title == "Orbit" }!)
    try await wait("the shelf") { model.items.count == 6 && model.selectedID == ids[6] }
    try press(try box(0))
    try await wait("its preview") { model.selectedImagePreview != nil }
    try await capture("detail-checked")
    try require((library.probeRowLayout(1)?.selection.height ?? 0) == 53, "Shelf rows are 53 pt")
    for (w, h) in [(860.0, 560.0), (1340.0, 820.0)] {
      try await size(w, h)
      try await capture("detail-\(Int(w))")
    }
    model.removePickedFromShelf()
    try await wait("the removal") { model.items.count == 5 }
    try require(model.marks.isEmpty && (try? store.summary(ids[6])) != nil, "Removing from a shelf keeps the clip")
    hub.update { record in
      if let i = record.shelves.firstIndex(where: { $0.name == "Orbit" }) { record.shelves[i].ids.insert(ids[6].rawValue, at: 0) }
    }
    show(.library)
    show(.tool(.shelves))
    for (w, h) in [(860.0, 560.0), (1340.0, 820.0)] {
      try await size(w, h)
      try await capture("collections-\(Int(w))")
    }
    try await size(1160, 770)

    // 5 · Pins and queue.
    show(.tool(.queue))
    try await wait("the queue") { model.items.count == 3 }
    try await capture("saved")
    let order = hub.data.queue
    try press(try button("Reverse order"))
    try require(hub.data.queue == Array(order.reversed()), "Reverse")
    try press(try button("Undo"))
    try require(hub.data.queue == order && !hub.canUndoQueue, "Undo restores the queue once")
    hub.placeInQueue([order[2]], before: order[0])
    try require(hub.data.queue == [order[2], order[0], order[1]], "A drop moves a queued clip instead of repeating it")
    hub.undoQueueEdit()
    try await size(860, 560)
    try await capture("saved-860")
    for (tool, name) in [(WorkspaceTool.activity, "activity"), (.agents, "agents"), (.calendar, "calendar")] {
      try await size(1160, 770)
      show(.tool(tool))
      if tool == .calendar {
        let day = Calendar.current.startOfDay(for: now)
        controller.probeCalendar.offscreenAgenda = [("Design review", 10.0, 0.75, 0x2D62B8), ("Release planning", 15.0, 0.5, 0x2D62B8)].map {
          Appointment(title: $0.0, startDate: day.addingTimeInterval($0.1 * 3600), endDate: day.addingTimeInterval(($0.1 + $0.2) * 3600), isAllDay: false, color: .study(UInt32($0.3)))
        }
      }
      try await capture(name)
      try await size(860, 560)
      try await capture(name + "-860")
    }
    try await size(1160, 770)
    // Sessions: the request leads, its only answer is in the host app, and controls act on the chosen row.
    show(.tool(.agents))
    let board = controller.probeSessions
    try require((try? button("Review in Terminal", in: board)) != nil && (try? button("Allow once", in: board)) == nil, "A request is reviewed in its app, never answered here")
    show(.tool(.activity))
    try press(try button("Terminal, Timed session, Paused", in: board))
    try press(try button("Resume", in: board))
    try require(hub.data.sessions[1].state == .running && hub.data.sessions[1].log?.count == 2, "Resume acts on the chosen session and is logged")
    try press(try button("By app", in: board))
    try await capture("by-app")
    try press(try button("Xcode", in: board))
    try require(!board.showsApps && board.query == "Xcode", "An app's row opens its sessions")
    board.query = ""

    try await verifyNotch(store: store, hub: hub, now: now, ids: ids)

    // Select all past the first page, on a store with more clips than one page holds.
    for i in 0..<140 { _ = try ingest([(PasteboardTypes.plainText, .text("Synthetic line \(i)"))], app: "com.apple.Notes", at: now.addingTimeInterval(Double(i + 1))) }
    show(.library)
    model.reloadAll()
    try await wait("a longer history") { model.items.count == 50 && model.hasMorePages }
    model.toggleMarkAll()
    try await wait("every page checked") { model.marks.count == 159 }
    try require(model.allMarked && model.items.count == 50, "Select all covers clips that are not loaded")
    model.loadMore()
    try await wait("the next page") { model.items.count == 100 }
    library.probeScrollFeed(toRow: 90)
    try require((try box(90)).state == .on && model.allMarked, "Rows loaded later show their check")
    try press(try box(90))
    try require(model.marks.count == 158 && !model.allMarked, "Unchecking one ends Select all")
    model.clipOrder = .frequency
    try await wait("another order") { model.items.count == 50 && model.workspaceOffset == 50 }
    library.close()
    print("Checkboxes, bulk actions, Collections, Pins & queue and \(mode) captures passed")
  }
}
