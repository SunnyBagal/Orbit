import AppKit
import ClipCore
import ClipCoreTestSupport
import SQLite3

/// Moving between the Library's sections: one look, nothing jumps, one lit row, and each section
/// keeps its choice and its place. Made-up clips and watches, offscreen; the pointer is made up too.
@main
@MainActor
enum LibrarySectionsAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static let sections = ["Clipboard", "Collections", "Pins & queue", "Live Activity", "Agents", "Calendar", "Settings"]
  static let library = LibraryWindow()
  static var failed: [String: [String]] = [:]
  static var passed: [String: Int] = [:]

  /// The last line that pressed, waited or checked, and whether the probe has said its result.
  nonisolated(unsafe) static var line = 0, hasResult = false

  static func main() {
    var finished = false
    Task { @MainActor in
      await report()
      finished = true
    }
    // Every event that AppKit posts stops the loop an async main runs on, and Swift then exits with zero.
    while !finished { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
  }

  static func report() async {
    // Whoever ends the process before the result: say where the probe was and who called exit.
    atexit {
      guard !LibrarySectionsAppProbe.hasResult else { return }
      print("ENDED EARLY after line \(LibrarySectionsAppProbe.line) of LibrarySectionsAppProbe.swift, by:")
      for call in Thread.callStackSymbols { print("  \(call)") }
    }
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    do {
      try requireOrbitGuard()
      try await verify()
    } catch {
      hasResult = true
      print("Library sections probe failed: \(error)")
      exit(1)
    }
    hasResult = true
    for group in ["colour", "sidebar", "edges", "highlight", "choice", "appearance"] {
      let bad = failed[group] ?? []
      print("\(group): \(passed[group] ?? 0) passed, \(bad.count) failed")
      for line in bad.prefix(8) { print("  \(line)") }
    }
    if !failed.isEmpty { exit(1) }
    print("Library sections: colours, sidebar, edges, highlight, choice and appearance passed.")
  }

  static func check(_ group: String, _ ok: Bool, _ message: @autoclosure () -> String, at: Int = #line) {
    line = at
    if ok { passed[group, default: 0] += 1 } else { failed[group, default: []].append(message()) }
  }

  // MARK: Reading the window

  static var content: NSView { library.activeWindow!.contentView! }
  static func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
  static func shown(_ type: String) -> [NSView] {
    views(content).filter { String(describing: Swift.type(of: $0)) == type && !$0.isHiddenOrHasHiddenAncestor }
  }
  /// In the content view's flipped coordinates.
  static func place(_ view: NSView) -> NSRect { view.convert(view.bounds, to: content) }
  static func draw() { content.layoutSubtreeIfNeeded(); content.displayIfNeeded() }
  static func rest(_ ms: Int, at: Int = #line) async throws { line = at; try await Task.sleep(for: .milliseconds(ms)); draw() }
  static func wait(_ what: String, at: Int = #line, _ ok: () -> Bool) async throws {
    line = at
    for _ in 0..<200 { if ok() { return }; try await Task.sleep(for: .milliseconds(20)) }
    throw Failure(description: "Timed out: " + what)
  }

  static func title(_ row: NSView) -> String { (row.accessibilityLabel() ?? "").components(separatedBy: ", ")[0] }
  static func row(_ name: String) throws -> NSView {
    guard let row = shown("SidebarNavButton").first(where: { title($0) == name }) else { throw Failure(description: "No row \(name)") }
    return row
  }
  static func press(_ name: String, at: Int = #line) throws { line = at; _ = try row(name).accessibilityPerformPress() }

  /// Every row and heading of the sidebar that isn't one of Clipboard's own filters, and its place.
  static func sidebar() -> [String: NSRect] {
    var found: [String: NSRect] = [:]
    let rows = shown("SidebarNavButton")
    for row in rows { found[title(row)] = place(row) }
    guard let list = library.probeSidebarScroll?.documentView else { return found }
    for case let label as NSTextField in list.subviews { found["heading " + label.stringValue] = place(label) }
    for case let add as StudyButton in list.subviews { found["button " + (add.accessibilityLabel() ?? "")] = place(add) }
    if let scroll = library.probeSidebarScroll { found["the list"] = place(scroll) }
    return found
  }

  /// The right column: the shown part of the page that ends at the window's right edge and starts
  /// well inside it, as high as the page.
  static func column() -> NSRect? {
    views(content).filter { !$0.isHiddenOrHasHiddenAncestor }.map(place).filter {
      abs($0.maxX - content.bounds.maxX) < 0.5 && $0.minX > 400 && $0.width > 250 && $0.maxY > content.bounds.maxY - 1 && $0.height > content.bounds.height - 90
    }.max { $0.width < $1.width }
  }
  /// The page's heading: the largest text near the top of the page.
  static func heading() -> (left: CGFloat, middle: CGFloat, size: CGFloat)? {
    let side = place(library.probeSidebarScroll!).maxX
    let labels = views(content).compactMap { $0 as? NSTextField }.filter {
      !$0.isHiddenOrHasHiddenAncestor && !$0.stringValue.isEmpty && place($0).minX > side && (64...140).contains(place($0).midY)
    }
    func size(_ l: NSTextField) -> CGFloat { l.attributedStringValue.length > 0 ? (l.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize ?? 0 : 0 }
    return labels.max { size($0) < size($1) }.map { (place($0).minX, place($0).midY, size($0)) }
  }

  static func pixels() -> CGContext {
    let size = content.bounds.size
    let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)
    content.layer?.render(in: context)
    return context
  }
  static func pixel(_ context: CGContext, _ x: Int, _ y: Int) -> [Int] {
    let p = context.data!.assumingMemoryBound(to: UInt8.self) + y * context.bytesPerRow + x * 4
    return (0..<4).map { Int(p[$0]) }
  }
  static func colours() -> [String: [Int]] {
    let p = library.probeController!.study, context = pixels(), side = Int(place(library.probeSidebarScroll!).maxX) + 20, h = context.height
    var found: [String: [Int]] = [
      "sidebar top": pixel(context, 4, 130), "sidebar middle": pixel(context, 4, h / 2), "sidebar bottom": pixel(context, 4, h - 6),
      "page top": pixel(context, side + 6, 5), "page right": pixel(context, context.width - 5, 5)]
    for (name, c) in [("ink", p.ink), ("dim", p.dim), ("muted", p.muted), ("accent", p.accent), ("lines", p.sep), ("surface", p.surface), ("paper", p.paper),
                      ("hover", p.hover), ("chosen", p.selected), ("sidebar row", p.sideOn), ("page", p.page), ("panel", p.panel)] {
      let c = c.usingColorSpace(.sRGB) ?? c
      found[name] = [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Int(($0 * 255).rounded()) }
    }
    return found
  }

  // MARK: A made-up pointer (as in LibrarySidebarHoverAppProbe)

  static var inside: [(view: NSView, area: NSTrackingArea)] = []
  static func areas(in view: NSView) -> [(view: NSView, area: NSTrackingArea)] {
    guard !view.isHidden else { return [] }
    return view.trackingAreas.map { (view, $0) } + view.subviews.flatMap { areas(in: $0) }
  }
  /// AppKit's own call after scrolling, resizing or adding views.
  static func geometryChanged() { views(content).forEach { $0.updateTrackingAreas() } }
  static func move(to point: NSPoint) throws {
    let window = library.activeWindow!
    library.probePointer(atWindowPoint: point)
    let installed = areas(in: content)
    let now = installed.filter { entry in
      let rect = entry.area.options.contains(.inVisibleRect) ? entry.view.visibleRect.intersection(entry.view.bounds) : entry.area.rect
      return rect.contains(entry.view.convert(point, from: nil))
    }
    let left = inside.filter { old in installed.contains { $0.area === old.area } && !now.contains { $0.area === old.area } }
    let entered = now.filter { new in !inside.contains { $0.area === new.area } }
    inside = now
    for (kind, entries) in [(NSEvent.EventType.mouseExited, left), (.mouseEntered, entered)] {
      for entry in entries where entry.area.options.contains(.mouseEnteredAndExited) {
        guard let event = NSEvent.enterExitEvent(with: kind, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, trackingNumber: 0, userData: nil),
              let owner = entry.area.owner as? NSResponder else { continue }
        if kind == .mouseExited { owner.mouseExited(with: event) } else { owner.mouseEntered(with: event) }
      }
    }
    guard let moved = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                         context: nil, eventNumber: 0, clickCount: 0, pressure: 0) else { throw Failure(description: "No event") }
    for entry in now where entry.area.options.contains(.mouseMoved) { (entry.area.owner as? NSResponder)?.mouseMoved(with: moved) }
  }
  static func middle(_ view: NSView) -> NSPoint { view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil) }

  /// The sidebar: one chosen row, its highlight exactly on it, and hover at most on `under`.
  static func checkSidebar(_ when: String, chosen: String, under: String? = nil) throws {
    let rows = library.probeSidebarRows
    let on = rows.filter(\.selected).map(\.title), hover = rows.filter(\.hovered).map(\.title)
    check("highlight", on == [chosen], "\(when): chosen rows \(on), wanted \(chosen)")
    check("highlight", hover == (under.map { [$0] } ?? []), "\(when): hovered rows \(hover), pointer on \(under ?? "none")")
    if chosen != "Settings" {
      let pills = shown("SidebarActivePillView").map(place), wanted = place(try row(chosen))
      check("highlight", pills == [wanted], "\(when): the highlight is at \(pills.map { "\($0.minY)" }), its row at \(wanted.minY)")
    } else {
      check("highlight", shown("SidebarActivePillView").isEmpty, "\(when): a section is lit beside Settings")
    }
  }
  static func feedStates() -> (chosen: Int, hovered: Int) {
    let states = views(content).compactMap { $0 as? RowSelectionView }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.state)
    return (states.filter { $0 == .selected }.count, states.filter { $0 == .hovered }.count)
  }

  // MARK: The checks

  static func verify() async throws {
    let folder = try makeTemporaryStoreDirectory("library-sections-probe")
    defer { try? FileManager.default.removeItem(at: folder) }
    let suite = "orbit-library-sections-\(UUID())", defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = try ClipStore(directory: folder)
    let ids = try (0..<140).map { n -> String in
      let outcome = try store.ingest(RecordingSnapshot(changeCount: n + 1, [(PasteboardTypes.plainText, .text("Made-up clip number \(n)"))]),
                                     context: CaptureContext(frontmostAppBundleID: "com.example.app\(n % 3)", now: Date(timeIntervalSince1970: 1_765_500_000 + Double(n))))
      guard case .stored(let id) = outcome else { throw Failure(description: "A clip was not stored") }
      return id.rawValue
    }
    for id in ids.prefix(3) { try store.pin(ItemID(id)) }
    let now = Date()
    OrbitWorkspace.shared.update { record in
      record.shelves = ["Trips", "Work"].enumerated().flatMap { g, group in
        (0..<9).map { Shelf(id: UUID(), tint: .blue, group: group, name: "Shelf \(g)\($0)", ids: Array(ids[($0 * 3)..<($0 * 3 + 3)])) }
      }
      record.queue = Array(ids[5..<9])
    }
    OrbitWorkspace.shared.update(activity: true) { record in
      record.sessions = (0..<30).map { WatchSession(app: "Editor \($0)", bundle: "com.example.editor\($0)", agent: $0 % 2 == 0 ? "Claude" : nil, started: now, resumed: now) }
    }
    library.show(store: store, settings: AppSettings(defaults: defaults), onCopy: { _, _, done in done(.init(result: .copiedOnly)) }, onStoreMutated: {})
    defer { library.close() }
    guard let window = library.activeWindow, let model = library.activeModel else { throw Failure(description: "No Library") }
    try await wait("clips and counts") { !model.items.isEmpty && !model.isLoadingPage && model.stats != nil && !model.categoryCounts.isEmpty }
    try await rest(300)

    // Everything stands still, at every width the sidebar and the columns step at.
    for width in [1340.0, 1100, 975, 860] {
      window.setContentSize(NSSize(width: width, height: 1000))
      try press("Clipboard")
      try await rest(80)
      let rows = sidebar(), edge = column(), head = heading()
      let list = place(library.probeSidebarScroll!)
      for row in shown("SidebarNavButton") where row.enclosingScrollView === library.probeSidebarScroll {
        let r = place(row)
        check("edges", r.minY >= list.maxY - 0.5 || r.maxY <= list.maxY + 0.5, "\(Int(width)): \(title(row)) is cut at the sidebar's end")
      }
      check("sidebar", rows.count > 12, "\(width): only \(rows.count) parts found")
      for name in sections.dropFirst() {
        try press(name)
        draw()
        for moment in ["at once", "settled"] {
          let now = sidebar()
          for (part, frame) in rows where now[part] != frame {
            check("sidebar", false, "\(Int(width)) \(name) \(moment): \(part) at \(now[part].map { "\($0)" } ?? "nowhere"), in Clipboard \(frame)")
          }
          check("sidebar", Set(now.keys) == Set(rows.keys), "\(Int(width)) \(name) \(moment): other rows than in Clipboard")
          do {
            if name == "Pins & queue" || name == "Live Activity" || name == "Agents" {
              check("edges", column()?.minX == edge?.minX && column()?.minY == edge?.minY, "\(Int(width)) \(name) \(moment): right column \(column() ?? .zero), in Clipboard \(edge ?? .zero)")
            }
            let h = heading()
            check("edges", h?.left == head?.left && abs((h?.middle ?? 0) - (head?.middle ?? 0)) < 1 && h?.size == head?.size,
                  "\(Int(width)) \(name) \(moment): heading \(h.map { "\($0)" } ?? "none"), in Clipboard \(head.map { "\($0)" } ?? "none")")
          }
          if moment == "at once" { try await rest(120) }
        }
      }
    }
    window.setContentSize(NSSize(width: 1160, height: 1000))

    try await highlight(window)
    try await choice(model, ids: ids)

    // One look, in every theme.
    for design in LibraryDesign.allCases {
      for flip in 0..<(design.switchesLightAndDark ? 2 : 1) {
        if flip == 0 { LibraryTheme.select(design, defaults: defaults) } else { LibraryTheme.toggleAppearance(defaults) }
        try await rest(150)
        try press("Clipboard")
        try await rest(120)
        let wanted = colours(), name = "\(LibraryTheme.current.variant)"
        for section in sections.dropFirst() {
          try press(section)
          try await rest(250) // the old entrance fades must be over before a pixel is read
          for (part, colour) in colours() where zip(colour, wanted[part]!).contains(where: { abs($0 - $1) > 1 }) {
            check("colour", false, "\(name) \(section): \(part) \(colour), in Clipboard \(wanted[part]!)")
          }
          check("colour", true, "")
        }
      }
    }

    try await keptPages(model)
    try await goneInShelf(model)
    try await appearance(defaults)
    try await frosted(defaults)
    try await cleared(model)
  }

  static func highlight(_ window: NSWindow) async throws {
    let off = NSPoint(x: 700, y: 20)
    try press("Clipboard")
    try await rest(300)
    geometryChanged()
    try move(to: off)
    for name in sections.dropFirst() + ["Clipboard"] {
      // A click: the pointer is on the row it presses, and stays there.
      try move(to: middle(try row(name)))
      try press(name)
      draw()
      try checkSidebar("click on \(name)", chosen: name)
      try await rest(300)
      geometryChanged()
      try checkSidebar("click on \(name), settled", chosen: name)
      // Off to another row, then away.
      let other = name == "Agents" ? "Calendar" : "Agents"
      try move(to: middle(try row(other)))
      try checkSidebar("pointer on \(other) in \(name)", chosen: name, under: other)
      geometryChanged()
      try move(to: off)
      try checkSidebar("pointer gone in \(name)", chosen: name)
    }
    // Keys: the row that has the keyboard moves the choice.
    window.makeFirstResponder(try row("Clipboard"))
    for name in ["Collections", "Pins & queue", "Live Activity"] {
      guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                       characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125) else { throw Failure(description: "No key") }
      (window.firstResponder as? NSView)?.keyDown(with: key)
      draw()
      try checkSidebar("Down to \(name)", chosen: name)
      check("highlight", (window.firstResponder as? NSView).map(title) == name, "Down to \(name): the keyboard is elsewhere")
      try await rest(60)
    }
    // A rebuild, while the pointer rests on a row.
    try move(to: middle(try row("Calendar")))
    OrbitWorkspace.shared.update { $0.queue.removeLast() }
    try await rest(80)
    try checkSidebar("rebuilt under the pointer", chosen: "Live Activity", under: "Calendar")
    try move(to: off)

    // The list: the first row lit, the pointer gone, then the rows are laid out again.
    try press("Clipboard")
    try await rest(300)
    guard let table = library.probeController?.probeFeedTable else { throw Failure(description: "No list") }
    let item = library.activeModel!.items[4]
    library.activeModel!.selectItem(item)
    func point(_ row: Int) -> NSPoint { let r = table.rect(ofRow: row); return table.convert(NSPoint(x: r.midX, y: r.midY), to: nil) }
    func one(_ when: String, _ hovered: Int) { let s = feedStates(); check("highlight", s.chosen == 1 && s.hovered == hovered, "\(when): \(s.chosen) chosen and \(s.hovered) hovered rows, wanted 1 and \(hovered)") }
    let mode = HoverPreviewMode.current
    HoverPreviewMode.current = .off
    defer { HoverPreviewMode.current = mode }
    try move(to: point(0))
    one("pointer on the first row", 1)
    geometryChanged()
    try move(to: off)
    one("pointer gone after the list was laid out", 0)
    try move(to: point(0))
    library.probePointer(atWindowPoint: off) // it leaves while no event is delivered
    window.setContentSize(NSSize(width: 860, height: 1000))
    try await rest(120)
    one("pointer gone during a resize", 0)
    window.setContentSize(NSSize(width: 1160, height: 1000))
    try await rest(120)
    geometryChanged()
    try move(to: point(1))
    table.enclosingScrollView?.contentView.scroll(to: NSPoint(x: 0, y: 66 * 8))
    draw()
    // Row 4 is out of view now, so no row is chosen; the pointer is on another row than before.
    let under = table.row(at: table.convert(library.probeController!.probePointer!, from: nil))
    let lit = (0..<table.numberOfRows).filter { r in table.view(atColumn: 0, row: r, makeIfNecessary: false).map { views($0).contains { ($0 as? RowSelectionView)?.state == .hovered } } ?? false }
    check("highlight", lit == [under], "after a scroll rows \(lit) are hovered, the pointer is on \(under)")
    try move(to: off)
    table.enclosingScrollView?.contentView.scroll(to: .zero)
    try await rest(60)
  }

  static func choice(_ model: LibraryViewModel, ids: [String]) async throws {
    guard let table = library.probeController?.probeFeedTable, let clip = table.enclosingScrollView?.contentView else { throw Failure(description: "No list") }
    try press("Clipboard")
    try await rest(300)
    let wanted = model.items[11]
    model.selectItem(wanted)
    try await rest(100)
    clip.scroll(to: NSPoint(x: 0, y: 420))
    try await rest(60)
    for name in sections.dropFirst() {
      try press(name)
      try await rest(200)
      try press("Clipboard")
      draw()
      check("choice", model.selectedID == wanted.id, "back from \(name): another clip or none is chosen at once")
      check("choice", abs(clip.bounds.minY - 420) < 1, "back from \(name): the list is at \(clip.bounds.minY) at once, was at 420")
      check("choice", feedStates().chosen == 1, "back from \(name): \(feedStates().chosen) chosen rows at once")
      try await rest(400)
      check("choice", model.selectedID == wanted.id, "back from \(name): another clip is chosen")
      check("choice", abs(clip.bounds.minY - 420) < 1, "back from \(name): the list is at \(clip.bounds.minY), was at 420")
      model.selectItem(model.items.first { $0.id == wanted.id })
      try await rest(60)
      clip.scroll(to: NSPoint(x: 0, y: 420))
    }
    // A clip that is deleted elsewhere while another section shows is gone on the way back, not chosen.
    try press("Agents")
    try store(model).delete(wanted.id)
    library.removeDeletedItemIfOpen(wanted.id)
    try press("Clipboard")
    draw()
    check("choice", !model.items.contains { $0.id == wanted.id } && model.selectedID != wanted.id, "a deleted clip came back")
    try await rest(500)
    check("choice", !model.items.isEmpty && !model.items.contains { $0.id == wanted.id }, "a deleted clip came back, settled")

    // So is one that the history limit dropped: the app then only asks for a refresh. At once, and after it.
    for name in ["Collections", "Pins & queue", "Agents"] {
      for pause in [0, 60] {
        try press("Clipboard")
        try await rest(500)
        let dropped = model.items[7].id
        model.selectItem(model.items[7])
        try press(name)
        try await rest(100)
        try store(model).delete(dropped)
        library.refreshIfOpen()
        if pause > 0 { try await rest(pause) }
        try press("Clipboard")
        draw()
        check("choice", !model.items.isEmpty && !model.items.contains { $0.id == dropped } && model.selectedID != dropped,
              "back from \(name) after \(pause) ms: a clip dropped by the limit shows")
      }
    }

    // The other sections keep theirs.
    let sessions = library.probeController!.probeSessions
    try press("Live Activity")
    try await rest(150)
    let list = views(sessions).compactMap { $0 as? NSScrollView }.first { place($0).minX < content.bounds.midX }!
    guard let third = views(sessions).filter({ String(describing: type(of: $0)) == "SessionRow" }).dropFirst(7).first as? NSControl else { throw Failure(description: "No session rows") }
    _ = third.accessibilityPerformPress()
    let picked = sessions.selected
    list.contentView.scroll(to: NSPoint(x: 0, y: 200))
    try await rest(60)
    try press("Agents")
    try await rest(150)
    try press("Clipboard")
    try await rest(150)
    try press("Live Activity")
    try await rest(150)
    check("choice", picked != nil && sessions.selected == picked, "Live Activity forgot the chosen session")
    check("choice", abs(list.contentView.bounds.minY - 200) < 1, "Live Activity is at \(list.contentView.bounds.minY), was at 200")

    let grid = library.probeController!.probeCollections
    try press("Collections")
    try await wait("the shelves") { !grid.isHidden && !grid.isLoading && !grid.cards.isEmpty }
    try await rest(200)
    grid.scroll.contentView.scroll(to: NSPoint(x: 0, y: 160))
    try await rest(60)
    try press("Clipboard")
    try await rest(150)
    try press("Collections")
    try await wait("the shelves again") { !grid.isHidden && !grid.isLoading && !grid.cards.isEmpty }
    try await rest(300)
    check("choice", abs(grid.scroll.contentView.bounds.minY - 160) < 1, "Collections is at \(grid.scroll.contentView.bounds.minY), was at 160")
  }
  static func store(_ model: LibraryViewModel) -> ClipStore { model.storeForIdleRelease }

  /// Pages stay built between visits. What changed meanwhile is right the moment they are back.
  static func keptPages(_ model: LibraryViewModel) async throws {
    func says(_ text: String) -> Bool {
      views(content).contains { !$0.isHiddenOrHasHiddenAncestor && ((($0 as? NSTextField)?.stringValue.contains(text) ?? false) || ($0.accessibilityLabel()?.contains(text) ?? false)) }
    }
    try press("Live Activity")
    try await rest(200)
    try press("Agents")
    try await rest(200)
    try press("Pins & queue")
    // A tile draws its clip's text itself, so the tiles are counted.
    func tiles() -> Int { shown("PinTile").count }
    try await wait("the three pins") { tiles() == 3 }
    try press("Clipboard")
    try await rest(200)
    OrbitWorkspace.shared.update(activity: true) {
      $0.sessions[1] = WatchSession(app: "Renamed editor", bundle: "com.example.editor1", agent: nil, started: Date(), resumed: Date())
    }
    guard let pin = try store(model).libraryPage(filter: LibraryFilter(scope: .pinned), after: nil, limit: 10).items.first(where: { $0.title == "Made-up clip number 1" }) else {
      throw Failure(description: "No pin")
    }
    try store(model).delete(pin.id)
    library.removeDeletedItemIfOpen(pin.id)
    try press("Live Activity")
    draw()
    check("choice", says("Renamed editor") && !says("Editor 1,"), "Live Activity shows a session as it was at the last visit")
    try press("Pins & queue")
    draw()
    check("choice", tiles() < 3, "a deleted pin shows again")
    try await rest(400)
    check("choice", tiles() == 2, "\(tiles()) pins after a delete, not the other two")

    // A limit removes a clip that is on a shelf, the panel unpins one, both while Clipboard is open:
    // the app then only asks for a refresh.
    try press("Collections")
    try await wait("the shelves") { !library.probeController!.probeCollections.isLoading }
    try await rest(300)
    let shelved = library.probeController!.probeCollections.rows.first {
      let title = $0.entry.print.title // not one of the pins
      return ![" 0", " 1", " 2"].contains(where: title.hasSuffix)
    }
    try press("Clipboard")
    try await rest(100)
    if let shelved { try store(model).delete(shelved.entry.print.id) } else { check("choice", false, "no shelf clip to remove") }
    if let two = try store(model).libraryPage(filter: LibraryFilter(scope: .pinned), after: nil, limit: 10).items.first(where: { $0.title == "Made-up clip number 2" }) {
      try store(model).unpin(two.id)
    }
    library.refreshIfOpen()
    try press("Collections")
    draw()
    check("choice", !library.probeController!.probeCollections.rows.contains { $0.entry.print.id == shelved?.entry.print.id }, "a shelf clip removed by the limit shows again")
    try press("Pins & queue")
    draw()
    check("choice", tiles() < 2, "a clip unpinned in the panel is still a pin")

    // A copy arrives while the page is on screen and the section is brought up to date again.
    try await wait("the pin that is left") { tiles() == 1 }
    library.refreshIfOpen()
    model.onChange?(.layout)
    draw()
    check("choice", tiles() == 1, "Pins & queue goes empty when a copy arrives")
    try press("Collections")
    let page = library.probeController!.probeCollections
    try await wait("the shelves again") { !page.isLoading && !page.rows.isEmpty }
    try await rest(300)
    let clip = page.scroll.contentView
    clip.scroll(to: NSPoint(x: 0, y: 60))
    page.scroll.reflectScrolledClipView(clip)
    draw()
    let cards = page.cards.count, rows = page.rows.count, top = clip.bounds.minY
    check("edges", top > 0, "Collections was not scrolled")
    func copyArrives(_ when: String) async throws {
      library.refreshIfOpen()
      model.onChange?(.layout)
      check("choice", !page.isLoading, "\(when), a copy arrives: Collections asks again for clips it knows about")
      for look in 0..<10 { // from the first frame to after the store is read
        draw()
        check("choice", page.cards.count == cards && page.rows.count == rows,
              "\(when), a copy arrives, look \(look): \(cards) folders then \(page.cards.count), \(rows) clips then \(page.rows.count)")
        check("choice", clip.bounds.minY == top, "\(when), a copy arrives, look \(look): Collections moves from \(top) to \(clip.bounds.minY)")
        try await Task.sleep(for: .milliseconds(50))
      }
    }
    // The removed clip still stands on its shelf: the app tidies that a moment later, or not at all if the store refuses.
    guard let lost = shelved?.entry.print.id.rawValue else { return }
    check("choice", OrbitWorkspace.shared.data.shelves.contains { $0.ids.contains(lost) }, "control: the lost clip is still on its shelf")
    try await copyArrives("Before the shelf is tidied")
    try await copyArrives("Before the shelf is tidied, again")
    OrbitWorkspace.shared.reconcile(store(model))
    try await wait("the clip to leave its shelf") { !OrbitWorkspace.shared.data.shelves.contains { $0.ids.contains(lost) } }
    try await copyArrives("After the shelf is tidied")

    // A delete that can still be undone is no lost clip: after the undo it is back on its shelf.
    guard let undone = page.rows.last?.entry.print.id else { return check("choice", false, "no shelf clip to delete and undo") }
    try press("Clipboard")
    let token = try store(model).stageDelete([undone])
    library.refreshIfOpen()
    try press("Collections")
    try await wait("the shelves without the clip") { !page.isLoading && page.rows.count == rows - 1 }
    _ = try store(model).undoStagedDelete(token: token)
    page.reload(group: page.group)
    try await wait("the clip back on its shelf") { !page.isLoading }
    check("choice", page.rows.contains { $0.entry.print.id == undone }, "a clip whose delete was undone stays away from its shelf")
  }

  /// A clip that goes while its shelf is open is off its folder and out of Items in the first frame
  /// after Back, and Undo puts it back at its place.
  static func goneInShelf(_ model: LibraryViewModel) async throws {
    let hub = OrbitWorkspace.shared, page = library.probeController!.probeCollections
    func order() -> [String] { page.rows.map(\.entry.print.id.rawValue) }
    try press("Collections")
    try await wait("every shelf") { !page.isLoading && !page.rows.isEmpty }
    try await rest(200)
    let all = order()
    guard let shelf = hub.data.shelves.first(where: { $0.ids.count == 3 && $0.ids.allSatisfy(all.contains) }) else {
      return check("choice", false, "no whole shelf to delete from")
    }
    let clip = shelf.ids[1], next = shelf.ids[2]
    func folder(_ clips: String) -> Bool { page.cards.contains { $0.accessibilityLabel() == "Open \(shelf.name), \(shelf.group), \(clips)" } }
    func open() async throws {
      page.onOpen?(shelf.id, nil)
      try await wait("the open shelf") { page.isHidden && !model.isLoadingPage && model.items.contains { $0.id.rawValue == next } }
    }
    func back() throws {
      guard let button = views(content).first(where: { !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == "Back to shelves" }) else {
        throw Failure(description: "No Back button")
      }
      _ = button.accessibilityPerformPress()
      draw()
    }
    func delete() throws {
      guard let item = model.items.first(where: { $0.id.rawValue == clip }) else { throw Failure(description: "The clip is not in its shelf") }
      model.delete(item)
    }
    func away(_ when: String) async throws {
      check("choice", !order().contains(clip) && folder("2 text clips"), "\(when): the deleted clip shows again in the first frame")
      try await rest(300)
      check("choice", order() == all.filter { $0 != clip } && folder("2 text clips"), "\(when): not exactly the other clips a moment later")
    }
    func returned(_ when: String) async throws {
      for _ in 0..<50 where order() != all { try await rest(20) }
      check("choice", order() == all && folder("3 text clips"), "\(when): the clip is not back at its place")
    }
    check("choice", folder("3 text clips"), "control: the folder doesn't say 3 text clips")

    try await open()
    try delete()
    try back()
    try await away("Deleted in its shelf, Back")
    check("choice", model.undoPendingDelete(), "control: nothing to undo on the folders")
    try await returned("Undo on the folders")

    try await open()
    try delete()
    try press("Clipboard")
    draw()
    try press("Collections")
    draw()
    check("choice", !order().contains(clip), "Deleted in its shelf, by way of Clipboard: the clip shows again")
    try await wait("the shelves by way of Clipboard") { !page.isLoading }
    try await away("Deleted in its shelf, by way of Clipboard")
    try press("Clipboard")
    check("choice", model.undoPendingDelete(), "control: nothing to undo in Clipboard")
    try press("Collections")
    try await returned("Undo in Clipboard")

    // A limit takes the clip, and the app only asks for a refresh. The store has answered before Back.
    try await open()
    try store(model).delete(ItemID(clip))
    library.refreshIfOpen()
    try await rest(200)
    try back()
    try await away("Lost to the limit while its shelf was open, Back")

    // The same behind a long write, with a search, a filter and a place in the page: Back doesn't wait,
    // shows none of the clips it can't be sure of, and has the right ones after the write.
    page.query = "clip number" // in the titles, not in the names of the shelves
    guard let filter = views(page).compactMap({ $0 as? StudySegments }).first(where: { $0.accessibilityLabel() == "Filter items" }) else {
      throw Failure(description: "No filter")
    }
    filter.buttons[2].run?()
    draw()
    page.scroll.contentView.scroll(to: NSPoint(x: 0, y: 160))
    let kept = order().filter { $0 != shelf.ids[0] }, folders = page.cards.count
    check("choice", kept.count == order().count - 1 && folders > 1, "control: \(order().count) items and \(folders) folders before the long write")
    try await open()
    try store(model).delete(ItemID(shelf.ids[0]))
    try await keepBusy(store(model), ItemID(next), for: 1.2)
    library.refreshIfOpen()
    library.refreshIfOpen() // a second copy while the first answer is out
    let start = ContinuousClock.now
    try back()
    let took = ContinuousClock.now - start
    check("choice", took < .milliseconds(300), "Back during a long write took \(took)")
    check("choice", order().isEmpty, "Back during a long write: \(order().count) items show before the store has answered")
    var seen = false
    let end = ContinuousClock.now + .seconds(4)
    while ContinuousClock.now < end, order() != kept { try await rest(10); seen = seen || order().contains(shelf.ids[0]) }
    try await rest(300)
    check("choice", !seen && order() == kept && folder("1 text clip"), "Back during a long write: \(order().count) items afterwards, wanted \(kept.count)\(seen ? ", and the lost clip showed" : "")")
    check("choice", page.cards.count == folders && page.query == "clip number" && filter.selected == 2 && abs(page.scroll.contentView.bounds.minY - 160) < 1,
          "Back during a long write: \(page.cards.count) of \(folders) folders, search '\(page.query)', filter \(filter.selected), place \(page.scroll.contentView.bounds.minY)")
    filter.buttons[0].run?()
    page.query = ""
  }

  /// Keeps the store at one write for `time`: another connection has the lock, and an unpin waits for it.
  static func keepBusy(_ store: ClipStore, _ id: ItemID, for time: TimeInterval) async throws {
    let path = store.directory.appendingPathComponent("orbit.sqlite").path
    let isLocked = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
      Thread.detachNewThread {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let ok = sqlite3_open(path, &db) == SQLITE_OK && sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK
        done.resume(returning: ok)
        Thread.sleep(forTimeInterval: time)
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
      }
    }
    guard isLocked else { throw Failure(description: "The store is not locked") }
    Thread.detachNewThread { try? store.unpin(id) }
    try await Task.sleep(for: .milliseconds(50))
  }

  /// The other glass design has the same heading place, Settings' plate included.
  static func frosted(_ defaults: UserDefaults) async throws {
    LibraryTheme.select(.frosted, defaults: defaults)
    try await rest(700)
    try press("Clipboard")
    try await rest(200)
    let head = heading()
    for name in sections.dropFirst() {
      try press(name)
      try await rest(150)
      let h = heading()
      check("edges", h?.left == head?.left && abs((h?.middle ?? 0) - (head?.middle ?? 0)) < 1 && h?.size == head?.size,
            "Frosted \(name): heading \(h.map { "\($0)" } ?? "none"), in Clipboard \(head.map { "\($0)" } ?? "none")")
    }
    LibraryTheme.select(.classic, defaults: defaults)
    try await rest(700)
  }

  /// Clipboard's rows held while another section fills the list.
  static func keptRows(_ model: LibraryViewModel) -> Int {
    (Mirror(reflecting: model).descendant("kept", "some", "items") as? [ItemSummary])?.count ?? 0
  }

  /// Cleared clips don't come back with the kept list, and a closed Library keeps none.
  static func cleared(_ model: LibraryViewModel) async throws {
    try press("Clipboard")
    try await rest(500)
    try press("Collections")
    try await rest(100)
    check("choice", keptRows(model) > 0, "Collections: Clipboard's rows are not kept")
    let shown = Set(model.items.map(\.id))
    try store(model).delete(try store(model).libraryPage(filter: LibraryFilter(), after: nil, limit: 100).items.map(\.id))
    library.invalidateAfterDestructiveAttemptIfOpen()
    try press("Clipboard")
    draw()
    check("choice", shown.isDisjoint(with: model.items.map(\.id)) && keptRows(model) == 0, "cleared clips came back")
    try await rest(500)
    try press("Collections")
    try await rest(100)
    library.close()
    check("choice", keptRows(model) == 0, "a closed Library keeps \(keptRows(model)) rows")
  }

  /// While light turns to dark no layer of the window is let through, and glass is back afterwards.
  static func appearance(_ defaults: UserDefaults) async throws {
    LibraryTheme.select(.classic, defaults: defaults)
    try press("Clipboard")
    try await rest(500)
    let window = library.activeWindow!, glass = LibraryTheme.current.isGlass
    for turn in 1...2 {
      LibraryTheme.toggleAppearance(defaults)
      draw()
      func clear(_ layer: CALayer?) -> Bool { layer.map { $0.opacity < 1 || !($0.animationKeys() ?? []).isEmpty } ?? true }
      check("appearance", !clear(content.layer), "turn \(turn): the whole window fades in, so the desktop shows through it")
      check("appearance", !glass || (window.backgroundColor?.alphaComponent ?? 0) == 1, "turn \(turn): nothing solid is behind the new views while the blur starts")
      try await rest(600)
      check("appearance", !glass || (window.backgroundColor?.alphaComponent ?? 1) == 0, "turn \(turn): the glass is gone")
    }
  }
}
