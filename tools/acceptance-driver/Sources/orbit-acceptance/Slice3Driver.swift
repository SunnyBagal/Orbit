import AcceptanceChecks
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import DriverCore

/// The driver as slice 3's harness (A023, A024, A026–A028), against the test copy. A025's
/// settings parts are in `Slice3Settings.swift`. How it observes Orbit can be fixed here after
/// a run; what each check expects is frozen in AcceptanceTests/.
extension Session: Slice3Harness {
  // MARK: Orbit's saved preferences (read only here)

  func orbitSavedPreference(_ key: String) -> CFPropertyList? { Session.orbitSavedPreference(key) }
  static func orbitSavedPreference(_ key: String) -> CFPropertyList? {
    let domain = OrbitPreferences.domain as CFString
    CFPreferencesAppSynchronize(domain)
    return CFPreferencesCopyAppValue(key as CFString, domain)
  }

  /// `OrbitSettings` decoded: empty when never saved, nil when unreadable.
  func decodedOrbitSettings() -> [String: Any]? { Session.readOrbitSettings() }
  static func readOrbitSettings() -> [String: Any]? {
    let raw = orbitSavedPreference(OrbitPreferences.settingsKey)
    guard let raw else { return [:] }
    guard let data = raw as? Data else { return nil }
    return SavedSettings.decode(data)
  }

  // MARK: Copies Orbit must skip

  func markedCopy(_ label: String, marking: CopyMarking, expectStored: Bool) throws -> StoredTrace {
    let key = TokenFactory.searchKey(runTag: tokens.runTag, label: TokenFactory.safeLabel(label))
    let text = MarkedCopies.text(runTag: tokens.runTag, label: label, containing: MarkedCopies.extra(marking))
    let bytes = Data(text.utf8)
    let before = try store.itemCount()
    let item = NSPasteboardItem()
    guard item.setData(bytes, forType: .string) else { throw DriverError("could not build the synthetic copy") }
    for extra in MarkedCopies.extraTypes(marking) {
      guard item.setData(extra.data, forType: NSPasteboard.PasteboardType(extra.type)) else {
        throw DriverError("could not mark the synthetic copy")
      }
    }
    if case .sourceApp = marking {} else if !nameSource(item) { throw DriverError("could not mark the synthetic copy") }
    try requireClosedCopy()
    ownChange = board.clearContents()
    guard board.writeObjects([item]) else { throw DriverError("could not write the synthetic copy") }
    if expectStored {
      if wait(3.0, until: { (try? store.markerCounts(key).items) == 1 }) { _ = try adoptOwnCaptures() }
    } else {
      // Keep the user active, so Orbit polls every 0.5 s, for about 2 s.
      for _ in 0..<10 {
        _ = nudgePointer()
        runLoopPause(0.15)
      }
    }
    let counts = try store.markerCounts(key)
    return StoredTrace(itemRows: counts.items, searchRows: counts.index,
                       blobExists: store.blobExists(MarkedCopies.blobName(bytes)), itemCountDelta: try store.itemCount() - before)
  }

  func savedFilters() -> SavedFilters? {
    guard let settings = decodedOrbitSettings() else { return nil }
    let apps = SavedSettings.list("ignoredApps", in: settings)
    let types = SavedSettings.list("ignoredTypes", in: settings)
    return SavedFilters(
      ignoresApp: Dictionary(uniqueKeysWithValues: SavedFilters.defaultIgnoredApps.map { ($0, apps.contains($0)) }),
      ignoresType: Dictionary(uniqueKeysWithValues: SavedFilters.defaultIgnoredTypes.map { ($0, types.contains($0)) }),
      ignoresAllExceptListed: SavedSettings.bool("ignoreAllAppsExceptListed", in: settings, default: false),
      paused: !pausedMarks().isEmpty)
  }

  // MARK: Status menu

  /// Clicks Orbit's status item and returns its open menu.
  private func openStatusMenu() throws -> AXUIElement {
    let pid = orbit.processIdentifier
    guard OrbitMenus.openMenu(pid) == nil else { throw DriverError("an Orbit menu was already open") }
    guard let item = OrbitMenus.statusItem(pid), let frame = OrbitMenus.frame(item) else {
      throw DriverError("Orbit's status item was not found")
    }
    try Input.aim(at: frame.center)
    try Input.click(at: frame.center, movement: .zero, flags: [])
    var menu: AXUIElement?
    guard wait(1.5, until: { menu = OrbitMenus.statusMenu(pid, item: item); return menu != nil }), let menu else {
      throw DriverError("Orbit's status menu did not open")
    }
    runLoopPause(0.1)
    return menu
  }

  private func closeStatusMenu(_ menu: AXUIElement) {
    OrbitMenus.cancel(menu)
    if !wait(0.5, until: { OrbitMenus.openMenu(orbit.processIdentifier) == nil }) {
      try? Input.key(kVK_Escape, to: orbit.processIdentifier)
      _ = wait(0.5, until: { OrbitMenus.openMenu(orbit.processIdentifier) == nil })
    }
  }

  /// The submenu of `item`, opened by resting the pointer on it if it isn't readable yet.
  private func submenu(of item: AXUIElement) -> AXUIElement? {
    if let menu = OrbitMenus.submenu(of: item), !OrbitMenus.statusEntries(menu).isEmpty { return menu }
    guard let frame = OrbitMenus.frame(item) else { return nil }
    Input.movePointer(to: frame.center)
    var menu: AXUIElement?
    _ = wait(1.0, until: {
      menu = OrbitMenus.submenu(of: item)
      return menu.map { !OrbitMenus.statusEntries($0).isEmpty } ?? false
    })
    return menu
  }

  func statusMenuEntries() throws -> [StatusMenuEntry] {
    let pointer = Input.pointer
    defer { Input.movePointer(to: pointer) }
    let menu = try openStatusMenu()
    defer { closeStatusMenu(menu) }
    return OrbitMenus.statusEntries(menu).map(\.entry)
  }

  func pauseMenuEntries() throws -> [StatusMenuEntry] {
    let pointer = Input.pointer
    defer { Input.movePointer(to: pointer) }
    let menu = try openStatusMenu()
    defer { closeStatusMenu(menu) }
    guard let pause = OrbitMenus.statusEntries(menu).first(where: { $0.entry == .pauseCapture }),
          let sub = submenu(of: pause.element) else { return [] }
    return OrbitMenus.statusEntries(sub).map(\.entry)
  }

  func chooseStatusMenu(_ path: [StatusMenuEntry]) throws {
    guard let last = path.last else { return }
    let pointer = Input.pointer
    defer { Input.movePointer(to: pointer) }
    var menu = try openStatusMenu()
    for entry in path.dropLast() {
      guard let parent = OrbitMenus.statusEntries(menu).first(where: { $0.entry == entry }),
            let sub = submenu(of: parent.element) else {
        closeStatusMenu(menu)
        throw DriverError("Orbit's menu has no \(entry.rawValue) submenu")
      }
      menu = sub
    }
    guard let target = OrbitMenus.statusEntries(menu).first(where: { $0.entry == last }) else {
      closeStatusMenu(menu)
      throw DriverError("Orbit's menu has no \(last.rawValue) entry")
    }
    let pressed = OrbitMenus.press(target.element)
    _ = wait(1.0, until: { OrbitMenus.openMenu(orbit.processIdentifier) == nil })
    guard pressed else { throw DriverError("Orbit's \(last.rawValue) entry could not be chosen") }
    runLoopPause(0.2)
  }

  func statusMenuChecked(_ entry: StatusMenuEntry) throws -> Bool? {
    let pointer = Input.pointer
    defer { Input.movePointer(to: pointer) }
    let menu = try openStatusMenu()
    defer { closeStatusMenu(menu) }
    return OrbitMenus.statusEntries(menu).first { $0.entry == entry }.map { OrbitMenus.isChecked($0.element) }
  }

  func pausedMarks() -> [CGRect] {
    let windows = onScreenWindows(orbit.processIdentifier)
      .map { WindowInfo(number: Int($0.number), layer: $0.layer, bounds: $0.bounds) }
    return OrbitMarks.pausedMarks(in: windows, statusLayer: statusLayer)
  }

  func alertShown() -> Bool { OrbitAX.dialogShown(orbit.processIdentifier) }

  /// Esc is the Cancel button's key in Orbit's Clear confirmations; no button is ever pressed.
  func cancelAlert() throws -> Bool {
    for _ in 0..<2 where alertShown() {
      try Input.key(kVK_Escape, to: orbit.processIdentifier)
      if wait(1.5, until: { !alertShown() }) { return true }
    }
    return !alertShown()
  }

  func settingsWindowOpen() -> Bool { OrbitMenus.settingsWindow(orbit.processIdentifier) != nil }

  func closeSettingsWindow() throws {
    guard let window = OrbitMenus.settingsWindow(orbit.processIdentifier) else { return }
    if !OrbitMenus.close(window) { try Input.key(kVK_ANSI_W, flags: .maskCommand, to: orbit.processIdentifier) }
    guard wait(1.5, until: { !settingsWindowOpen() }) else { throw DriverError("Orbit's Settings window did not close") }
  }

  func itemCount() throws -> Int { try store.itemCount() }

  func savedClearOnQuit() -> Bool? { decodedOrbitSettings().map(SavedSettings.clearOnQuit) }

  /// Quits Orbit with its own menu, never while "Clear all history when quitting" is on.
  func quitThroughMenu() throws -> Bool {
    guard savedClearOnQuit() == false else {
      throw DriverError("\"Clear all history when quitting\" is on or unreadable, so the driver did not quit Orbit")
    }
    try chooseStatusMenu([.quit])
    return wait(5.0, until: { orbit.isTerminated })
  }

  /// Launches the test copy without activating it, then waits for its status item and until it proves
  /// to be the copy again. Its own `Info.plist` sends it to its data folder; so does the environment here.
  func relaunchOrbit() throws {
    guard !TestCopy.facts(of: 0).otherOrbit else { throw DriverError("refused: another Orbit is running; quit it first") }
    func running() -> NSRunningApplication? {
      NSRunningApplication.runningApplications(withBundleIdentifier: OrbitPreferences.domain)
        .first { $0.bundleURL.map { TestCopy.realPath($0.path) } == place.app && !$0.isTerminated }
    }
    if running() == nil {
      let configuration = NSWorkspace.OpenConfiguration()
      configuration.activates = false
      configuration.environment = ["CFFIXED_USER_HOME": place.home]
      NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: place.app), configuration: configuration) { _, _ in }
    }
    var launched: NSRunningApplication?
    guard wait(10.0, until: { launched = running(); return launched != nil }), let launched else {
      throw DriverError("Orbit did not launch again")
    }
    orbit = launched
    guard wait(10.0, until: { OrbitMenus.statusItem(launched.processIdentifier) != nil }) else {
      throw DriverError("Orbit's status item did not come back after the relaunch")
    }
    _ = wait(5.0, until: { (try? requireTestCopy()) != nil })
    try requireTestCopy()
    runLoopPause(1.0)  // the store opens and the hotkey registers
  }

  // MARK: Look

  var screenCaptureAllowed: Bool { OrbitPixels.allowed }

  func panelLuminance(row: SyntheticItem) throws -> PanelLuminance? {
    try requireModelledRows()
    guard let frames = panelFrames() else { throw DriverError("panels were not open") }
    let unpinned = try store.unpinnedIDs(panel: Panel.text.rawValue)
    // The newest row is selected; the sampled row must be the next one or close below it.
    guard let rank = unpinned.firstIndex(of: row.id), rank >= 1, rank <= 5 else {
      throw DriverError("the sampled row is not one of the driver's visible, unselected rows")
    }
    let pins = try store.pinCount(panel: Panel.text.rawValue)
    let rowFrame = textRowFrame(TextRows.firstHistoryRow(pinCount: pins) + rank, in: frames)
    guard let images = OrbitPixels.capture(pid: orbit.processIdentifier, frame: frames.images),
          let text = OrbitPixels.capture(pid: orbit.processIdentifier, frame: frames.text) else { return nil }
    let strip = { (size: CGSize) in Luminance.backgroundStrip(panelSize: size) }
    let title = Luminance.title(in: rowFrame.offsetBy(dx: -frames.text.minX, dy: -frames.text.minY))
    guard let ink = Luminance.ink(row: OrbitPixels.luminances(text, in: title)),
          let imagesBackground = Luminance.worstBackground(OrbitPixels.luminances(images, in: strip(frames.images.size)),
                                                           lightText: ink.isLight),
          let textBackground = Luminance.worstBackground(OrbitPixels.luminances(text, in: strip(frames.text.size)),
                                                         lightText: ink.isLight) else { return nil }
    return PanelLuminance(imagesBackground: imagesBackground, textBackground: textBackground, text: ink.value)
  }

  func listStates() -> ListStates {
    guard let frames = panelFrames() else {
      return ListStates(textRows: nil, textEmptyLabel: false, imageTiles: nil, imagesEmptyLabel: false)
    }
    return OrbitAX.listStates(orbit.processIdentifier, panels: frames)
  }

  /// A 2400×2400 PNG of noise around one random colour (about 17 MB, under Orbit's 50 MB
  /// cap), so its thumbnail takes a while to make.
  func copyLargeImage() throws -> SyntheticItem {
    let side = 2_400
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                     samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: side * 3, bitsPerPixel: 24), let pixels = rep.bitmapData else {
      throw DriverError("could not build the synthetic image")
    }
    arc4random_buf(pixels, side * side * 3)
    var generator = SystemRandomNumberGenerator()
    let base = TileColour.distinct((0..<3).map { _ in UInt8.random(in: 32...223, using: &generator) })
    for offset in 0..<(side * side * 3) {
      pixels[offset] = base[offset % 3] &+ (pixels[offset] & 0x1F)
    }
    guard let png = rep.representation(using: .png, properties: [:]) else { throw DriverError("could not encode the synthetic image") }
    let item = NSPasteboardItem()
    guard item.setData(png, forType: .png), nameSource(item) else { throw DriverError("could not build the synthetic image") }
    try requireClosedCopy()
    let started = Date().timeIntervalSince1970
    ownChange = board.clearContents()
    guard board.writeObjects([item]) else { throw DriverError("could not write the synthetic image") }
    let (stored, _) = try waitForCapture(size: 0, image: png, after: started - 0.05, timeout: 15)
    imageColours[stored.id] = TileColour.expected(base: base)
    return SyntheticItem(id: stored.id, label: "largeimage", size: 0, isImage: true)
  }

  func newestTileImage(_ item: SyntheticItem) throws -> TileImage? {
    try requireModelledRows()
    guard let frames = panelFrames() else { return nil }
    guard let stored = try store.item(item.id), stored.panel == Panel.images.rawValue, try store.unpinnedRank(stored) == 0 else {
      throw DriverError("the large image is not the newest unpinned image")
    }
    guard let expected = imageColours[item.id] else { throw DriverError("the large image is not this run's") }
    guard screenCaptureAllowed else { throw DriverError("telling a placeholder from a thumbnail needs Screen Recording") }
    let pins = try store.pinCount(panel: Panel.images.rawValue)
    let tiles = OrbitAX.tileFrames(orbit.processIdentifier, panel: frames.images)
    guard tiles.indices.contains(pins),
          let pixels = OrbitPixels.capture(pid: orbit.processIdentifier, frame: frames.images) else { return nil }
    let sample = TileColour.sample(in: tiles[pins]).offsetBy(dx: -frames.images.minX, dy: -frames.images.minY)
    return TileColour.state(mean: OrbitPixels.mean(pixels, in: sample), expected: expected)
  }

  /// A Release build exposes no count of live rows and tiles to another process.
  func liveListViews() -> LiveListViews? { nil }
}
