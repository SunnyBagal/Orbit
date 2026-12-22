import AppKit
import ClipCore
import ClipCoreTestSupport

/// The product logos in the Agents page, Recent, Watch, the notch's pages and its resting badges.
/// Every page is drawn before the logo files are loaded, which is how it looked without them, and
/// again after: only the pictures may differ, never what VoiceOver says. Synthetic sessions, no windows.
/// It leaves each page's picture in its temporary folder.
@main
@MainActor
enum CompanyLogoPagesAppProbe {
  struct Failure: Error, CustomStringConvertible { let description: String }
  static func require(_ ok: Bool, _ message: @autoclosure () -> String) throws {
    if !ok { throw Failure(description: message()) }
  }

  static func main() async throws {
    #if DEBUG && ORBIT_GUARDED_PROBE
    try requireOrbitGuard()
    #else
    exit(1)
    #endif
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    LibraryWindow.benchOffscreen = true
    let suite = "orbit-company-logos-" + UUID().uuidString, defaults = UserDefaults(suiteName: suite)!
    let folder = try makeTemporaryStoreDirectory("company-logos-probe")
    defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
    do {
      let hub = OrbitWorkspace.shared
      hub.connect(defaults: defaults)
      let store = try ClipStore(directory: folder)
      let hosts = AgentDashboardHosts()
      try await iconFallback(hosts, loaded: false)
      seed(hub)
      let plain = try pages(hub, store)
      let logos = try load()
      let drawn = try pages(hub, store)
      try compare(plain, drawn)
      try marks()
      try await iconFallback(hosts, loaded: true)
      try memory(logos)
      print("Company logos in pages: \(drawn.count) pages, same spoken words with and without the logos.")
    } catch {
      print("CompanyLogoPagesAppProbe failed: \(error)")
      exit(1)
    }
  }

  static func seed(_ hub: OrbitWorkspace) {
    let now = Date()
    func watch(_ app: String, _ agent: String?, _ state: WatchSession.State = .running) -> WatchSession {
      var s = WatchSession(app: app, bundle: "example.\(app.lowercased())", agent: agent, started: now.addingTimeInterval(-90), resumed: now)
      if state != .running { s.change(to: state, at: now) }
      return s
    }
    hub.update {
      $0.sessions = [watch("Terminal", "Cursor"), watch("Editor", "Claude"), watch("Shell", "Grok"), watch("Console", "Other"),
                     watch("Xcode", nil), watch("Terminal", "Codex", .paused), watch("Editor", "Copilot", .ended), watch("Shell", "OpenCode", .ended)]
    }
  }

  struct Page { let picture: NSBitmapImageRep; let spoken: [String] }

  static func pages(_ hub: OrbitWorkspace, _ store: ClipStore) throws -> [String: Page] {
    var out: [String: Page] = [:]
    func add(_ name: String, _ view: NSView, _ size: NSSize, ground: NSColor) throws {
      view.frame = NSRect(origin: .zero, size: size)
      view.layoutSubtreeIfNeeded()
      guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2, pixelsHigh: Int(size.height) * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
      else { throw Failure(description: "No bitmap for \(name)") }
      rep.size = size
      view.cacheDisplay(in: view.bounds, to: rep)
      let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: rep.pixelsWide * 4, bitsPerPixel: 32)!
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
      let all = NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh)
      ground.setFill()
      all.fill()
      rep.draw(in: all, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
      NSGraphicsContext.restoreGraphicsState()
      out[name] = Page(picture: picture, spoken: spoken(view))
    }
    for (look, palette) in [("light", StudyPalette.light), ("dark", .night)] {
      for agents in [true, false] {
        let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        page.palette = palette
        page.show(agents: agents)
        try add("library-\(agents ? "agents" : "watch")-\(look)", page, NSSize(width: 960, height: 640), ground: palette.page)
        page.stop()
      }
    }
    for agents in [true, false] {
      let page = NotchSessionsPage(agents: agents), width: CGFloat = agents ? 510 : 450
      page.frame = NSRect(x: 0, y: 0, width: width, height: page.height(for: width))
      page.refresh()
      try add("notch-\(agents ? "agents" : "watch")", page, page.frame.size, ground: .black)
    }
    let dashboard = AgentDashboard(hub: hub)
    dashboard.frame = NSRect(x: 0, y: 0, width: 696, height: dashboard.height(for: 696))
    dashboard.refresh()
    try add("notch-dashboard", dashboard, dashboard.frame.size, ground: .black)
    let home = NotchHomePage(store: store)
    home.frame = NSRect(x: 0, y: 0, width: 900, height: home.height(for: 900))
    home.refresh()
    try add("notch-home", home, home.frame.size, ground: .black)
    guard let chips = AgentDashboardRest.Chips(hub, now: Date()) else { throw Failure(description: "Nothing shows at rest") }
    try require(chips.names == ["Cursor", "Claude", "Grok"], "Resting badges: \(chips.names)")
    let rest = NotchDrawing { chips.draw($0) }
    rest.setAccessibilityElement(true)
    rest.setAccessibilityLabel(chips.spoken)
    try add("notch-rest", rest, NSSize(width: 300, height: 32), ground: .black)
    return out
  }

  static func spoken(_ view: NSView) -> [String] {
    // Clocks move between the two passes.
    [view.accessibilityLabel(), view.accessibilityValue() as? String, view.accessibilityHelp(), view.toolTip, (view as? NSTextField)?.stringValue]
      .compactMap { $0?.replacing(/\d+:\d\d(:\d\d)?/, with: "0:00") }.filter { !$0.isEmpty } + view.subviews.flatMap(spoken)
  }

  static func compare(_ plain: [String: Page], _ drawn: [String: Page]) throws {
    for (name, page) in drawn {
      guard let before = plain[name] else { throw Failure(description: "\(name) is missing") }
      try require(!page.spoken.isEmpty && page.spoken == before.spoken, "\(name): VoiceOver's words changed")
      let a = before.picture.bitmapData!, b = page.picture.bitmapData!, n = page.picture.pixelsWide * page.picture.pixelsHigh
      let changed = (0..<n).reduce(0) { sum, i in sum + ((0..<3).contains { abs(Int(a[i * 4 + $0]) - Int(b[i * 4 + $0])) > 40 } ? 1 : 0) }
      try require(changed > 80, "\(name): no logo shows")
      let folder = FileManager.default.temporaryDirectory
      try page.picture.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("page-\(name).png"))
    }
  }

  /// The right file for the surface, a drawn badge for an agent without a logo, and the state symbol when it isn't running.
  static func marks() throws {
    let square = NSRect(x: 0, y: 0, width: 39, height: 39)
    func logo(_ logo: CompanyLogo, _ light: Bool) -> Data { shot(square) { logo.draw(in: $0, light: light) } }
    for light in [true, false] {
      for one in CompanyLogo.allCases {
        try require(shot(square) { AgentMark.draw(one.rawValue, in: $0, light: light) } == logo(one, light), "\(one)'s mark isn't its logo")
      }
      let palette = light ? StudyPalette.light : .night, place = NSRect(x: 0, y: 0, width: 400, height: 60)
      for (agent, expected) in [("Cursor", CompanyLogo.cursor), ("Codex", .codex), ("Goose", .goose)] {
        let row = SessionRow(agent: agent, tint: .clear, title: "", note: "", status: "", palette: palette)
        row.frame = place
        try require(shot(place) { _ in row.draw(place) } == shot(place) { _ in expected.draw(in: NSRect(x: 12, y: 10.5, width: 39, height: 39), light: light) },
                    "\(agent)'s row on \(light ? "light" : "dark") shows something else")
      }
    }
    let other = shot(square) { AgentMark.draw("Other", in: $0) }
    try require(CompanyLogo.allCases.allSatisfy { other != logo($0, false) }, "An unknown agent shows a logo")
    // At rest each badge stands whole inside the wing, whatever stands beside it.
    let hub = OrbitWorkspace.shared, wing = WorkspaceNotch.chipWing, strip = NSRect(x: 0, y: 0, width: 300, height: 32)
    guard let chips = AgentDashboardRest.Chips(hub, now: Date()) else { throw Failure(description: "Nothing shows at rest") }
    let row = shot(strip) { chips.draw($0) }, side = 12, left = Int(wing - 40) / 2
    for (i, one) in [CompanyLogo.cursor, .claude, .grok].enumerated() {
      let place = NSRect(x: CGFloat(left + i * (side + 2)), y: 10, width: 12, height: 12)
      let alone = shot(strip) { NSColor.black.setFill(); $0.fill(); one.draw(in: place, light: false) }
      for y in 20..<44 {
        let start = (y * 600 + Int(place.minX) * 2) * 4
        try require(row[start..<(start + 96)] == alone[start..<(start + 96)], "\(one) is covered or cut at rest")
      }
    }
    let ring = NSRect(x: 0, y: 0, width: 63, height: 63), now = Date()
    var watch = WatchSession(app: "Editor", bundle: "example.editor", agent: "Cursor", started: now, resumed: now)
    var plain = WatchSession(app: "Editor", bundle: "example.editor", agent: nil, started: now, resumed: now)
    try require(shot(ring) { NotchInk.ring(watch, in: $0) } != shot(ring) { NotchInk.ring(plain, in: $0) }, "The running ring has no logo")
    for state in [WatchSession.State.paused, .attention, .success, .failure, .stopped] {
      watch.change(to: state, at: now)
      plain.change(to: state, at: now)
      try require(shot(ring) { NotchInk.ring(watch, in: $0) } == shot(ring) { NotchInk.ring(plain, in: $0) }, "\(state): the logo hides the state's symbol")
    }
  }

  /// A real icon wins. The logo waits until the lookup has failed, and only for that exact bundle ID.
  static func iconFallback(_ hosts: AgentDashboardHosts, loaded: Bool) async throws {
    let square = NSRect(x: 0, y: 0, width: 14, height: 14)
    func draws(_ bundle: String) -> Data { shot(square) { hosts.draw(bundle, fallback: .tiles, in: $0) } }
    let tile = shot(square) { StudyIcon.tiles.draw(in: $0, color: NotchInk.quiet) }
    let ids = ["com.ardia.browser", "com.brave.Browser", "com.anthropic.claudefordesktop", "com.todesktop.230313mzl4w4u92", "dev.herdr.app"]
    let unknown = "example.not.installed"
    if !loaded {
      for id in ids + [unknown] {
        try require(draws(id) == tile, "\(id) shows an icon before the lookup")
        hosts.request(id)
      }
      for _ in 0..<100 where ids.contains(where: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil && draws($0) == tile }) {
        try await Task.sleep(for: .milliseconds(20))
      }
      try await Task.sleep(for: .milliseconds(200))
      return
    }
    try require(draws(unknown) == tile, "An unknown app shows a logo")
    var real = 0
    for id in ids {
      let logo = shot(square) { CompanyLogo.app(id)?.draw(in: $0, light: false) }
      if NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) == nil {
        try require(draws(id) == logo, "\(id) isn't installed, and its logo doesn't show")
      } else {
        try require(draws(id) != logo && draws(id) != tile, "\(id) is installed, but its real icon doesn't show")
        real += 1
      }
    }
    // An icon that can't be read gives way to the logo, and only an exact ID has one.
    let blind = AgentDashboardHosts(read: { _ in nil }), near = "com.brave.Browser.helper"
    for id in ids + [unknown, near] { blind.request(id) }
    try await Task.sleep(for: .milliseconds(300))
    for light in [true, false] {
      func shows(_ id: String) -> Data { shot(square) { blind.draw(id, light: light, fallback: .tiles, in: $0) } }
      for id in ids {
        try require(shows(id) == shot(square) { CompanyLogo.app(id)?.draw(in: $0, light: light) }, "\(id): unreadable icon, but no logo")
      }
      try require(shows(unknown) == tile && shows(near) == tile, "An app without a logo shows one")
    }
    print("Host icons: \(real) real, \(ids.count - real) logos")
  }

  /// Memory left after the Library's Agents page closes, ten times with the logos and ten without, in turns.
  static func memory(_ logos: [String: NSImage]) throws {
    func cycle() {
      autoreleasepool {
        for palette in [StudyPalette.light, .night] {
          let page = SessionsPage(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
          page.palette = palette
          page.show(agents: true)
          page.layoutSubtreeIfNeeded()
          if let rep = page.bitmapImageRepForCachingDisplay(in: page.bounds) { page.cacheDisplay(in: page.bounds, to: rep) }
          page.stop()
        }
      }
    }
    for _ in 0..<5 { cycle() }
    var with: [Double] = [], without: [Double] = []
    for _ in 0..<10 {
      logos.values.forEach { $0.setName(nil) }
      cycle()
      without.append(footprint())
      for (name, image) in logos { try require(image.setName(name), "\(name): name taken") }
      cycle()
      with.append(footprint())
    }
    func median(_ v: [Double]) -> Double { let s = v.sorted(); return (s[4] + s[5]) / 2 }
    func list(_ v: [Double]) -> String { v.map { String(format: "%.2f", $0) }.joined(separator: " ") }
    print("After close, MB without logos: \(list(without))\nAfter close, MB with logos: \(list(with))")
    print(String(format: "Median difference: %.2f MB", median(with) - median(without)))
    try require(median(with) - median(without) < 1, "The logos leave more than 1 MB behind")
  }

  static func footprint() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let ok = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return ok == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
  }

  static func shot(_ rect: NSRect, _ draw: (NSRect) -> Void) -> Data {
    let w = Int(rect.width) * 2, h = Int(rect.height) * 2
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    context.cgContext.translateBy(x: 0, y: CGFloat(h))
    context.cgContext.scaleBy(x: 2, y: -2)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
    draw(rect)
    NSGraphicsContext.restoreGraphicsState()
    return Data(bytes: rep.bitmapData!, count: w * h * 4)
  }

  static func load() throws -> [String: NSImage] {
    // The host has no asset catalog. Its manifest names the checkout it was built from.
    let manifest = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Package.swift"), encoding: .utf8)
    guard let match = manifest.firstMatch(of: /name:"ClipCore",path:"([^"]+)\/Packages\/ClipCore"/) else {
      throw Failure(description: "No checkout in the host's manifest")
    }
    let catalog = URL(fileURLWithPath: String(match.1) + "/App/Resources/Assets.xcassets/CompanyLogos")
    var out: [String: NSImage] = [:]
    for set in try FileManager.default.contentsOfDirectory(at: catalog, includingPropertiesForKeys: nil) where set.pathExtension == "imageset" {
      let name = set.deletingPathExtension().lastPathComponent
      guard let file = try FileManager.default.contentsOfDirectory(at: set, includingPropertiesForKeys: nil).first(where: { $0.pathExtension != "json" }),
            let image = NSImage(contentsOf: file), image.setName(name) else { throw Failure(description: "\(name): unreadable") }
      out[name] = image
    }
    return out
  }
}
