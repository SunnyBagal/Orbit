import CoreGraphics
import Foundation
import Testing

@testable import AcceptanceChecks

/// A fake Orbit for slice 3's checks: capture with its skip rules, the menu bar menu,
/// settings with a relaunch, rendered luminance, list states and tile images. Each fault
/// switch breaks one behaviour; every check must pass (or skip where it says it must) on the
/// working fake and fail on each fault.
@MainActor
private final class Orbit3: Slice3Harness {
  struct Faults {
    var stores: Set<String> = []  // markings Orbit stores anyway ("concealed", "regex match", …)
    var blobLeftBehind = false
    var noPausedMark = false
    var markOverPanels = false
    var pauseKeepsCapturing = false
    var missingEntry: StatusMenuEntry?
    var ignoreNextSticks = false
    var clearWithoutConfirmation = false
    var cancelStillClears = false
    var settingsNoWindow = false
    var quitFails = false
    var pauseForgotten = false
    var settingNotSaved: PersistedSetting?
    var lostOnRelaunch: PersistedSetting?
    var windowShowsOld: PersistedSetting?
    var relaunchChanges: PersistedSetting?
    var restoreFails = false
    var imagesBackground = 0.30
    var textBackground = 0.40
    var textLuminance = 0.0
    var noEmptyLabel = false
    var rowsStayOnMiss = false
    var thumbnailAt = 0.4  // seconds after the panels open
    var tileNeverLoads = false
    var tileFlickers = false
  }

  var faults = Faults()
  var clock = 0.0
  var interrupted = false
  var counts = TrialCounts(trialsPerApp: 50, clickTrials: 50, latencyTrials: 10)

  // Store
  var items = 40
  var textPins = 2
  var imagePins = 1
  var nextID = 0
  var newestTileItem: String?

  // Capture controls
  var paused = false
  var ignoreNext = false
  var alertOpen = false
  var settingsOpen = false
  var running = true
  var relaunches = 0
  var keyLog: [String] = []

  // Settings
  var bools: [PersistedSetting: Bool] = [.plainTextDefault: false, .openOnHoverNotched: true, .openOnHoverUnnotched: false]
  var dwell = 200
  var lists: [PersistedSetting: Set<String>] = [.ignoredTypes: Set(SavedFilters.defaultIgnoredTypes), .regexRules: []]
  var ignoredApps = Set(SavedFilters.defaultIgnoredApps)
  var allExceptListed = false
  var clearOnQuit: Bool? = false
  var others: [PersistedSetting: Int] = [:]  // the settings A025 must not change, by a stand-in value
  var snapshots: [Int: (bools: [PersistedSetting: Bool], dwell: Int, lists: [PersistedSetting: Set<String>])] = [:]

  // Look
  var screenCaptureAllowed = true
  var open = false
  var openedAt = 0.0
  var queryNoMatch = false
  var hook: LiveListViews?
  var hookLeaks = false

  let imagesFrame = CGRect(x: 200, y: 37, width: 440, height: 360)
  let textFrame = CGRect(x: 840, y: 37, width: 440, height: 360)
  let markFrame = CGRect(x: 686, y: 40, width: 68, height: 18)

  func pause(_ seconds: Double) { clock += seconds }

  private func newID() -> String {
    nextID += 1
    return "id\(nextID)"
  }

  // MARK: Slice 1

  func prepare(_ target: TargetApp) throws {}
  func close(_ target: TargetApp) throws {}
  func copyText(_ label: String) throws -> SyntheticItem {
    items += 1
    return SyntheticItem(id: newID(), label: label, size: 100, isImage: false)
  }
  func copyImage() throws -> SyntheticItem {
    items += 1
    return SyntheticItem(id: newID(), label: "image", size: 0, isImage: true)
  }
  func pin(_ item: SyntheticItem) throws {}
  func unpin(_ item: SyntheticItem) throws {}
  func pinCount(_ panel: Panel) throws -> Int { panel == .text ? textPins : imagePins }
  func quickSlotIDs() throws -> [String] { [] }
  func openPanels() throws {
    guard !open else { throw HarnessError("panels were already open") }
    open = true
    openedAt = clock
    queryNoMatch = false
  }
  func closePanels() throws {
    open = false
    queryNoMatch = false
  }
  func selectedTextRows() -> Int? { 1 }
  func badgeLayout() throws -> BadgeLayout { throw HarnessError("not simulated") }
  func write(_ item: SyntheticItem, path: WritePath, into target: TargetApp,
             trigger: () throws -> Trigger) throws -> PasteObservation { throw HarnessError("not simulated") }
  func nudgePointer() -> Double { 0 }
  func timeCapture(_ label: String, from source: CopySource) throws -> Double? { nil }

  // MARK: Slice 2

  func screens() -> [ScreenInfo] { [] }
  func screenIndex(of target: TargetApp) -> Int? { 0 }
  func savedOpenOnHover(notchScreens: Bool) -> Bool? { nil }
  func savedHoverDwellMs() -> Int? { dwell }
  func movePointer(to point: CGPoint) {}
  func sweepPointer(from start: CGPoint, to end: CGPoint, seconds: Double) { clock += seconds }
  func pressHotkey() throws { try openPanels() }
  func sendKey(_ key: PanelKey, _ modifiers: KeyModifiers) throws {
    keyLog.append("\(key)")
    if key == .escape && open { queryNoMatch = false }
  }
  func typeQuery(_ text: String) throws {
    guard open else { throw HarnessError("panels closed") }
    queryNoMatch = true
  }
  func typeThroughSystem(_ text: String, expecting target: TargetApp) throws {}
  func searchQuery(for item: SyntheticItem) -> String { item.label }
  func panels() -> PanelsObservation {
    open ? PanelsObservation(state: .keyboard, images: imagesFrame, text: textFrame) : PanelsObservation(state: .closed)
  }
  func queryLength() -> Int? { queryNoMatch ? 16 : 0 }
  func previewOpen() -> Bool { false }
  func inputSize(_ target: TargetApp) throws -> Int { 0 }
  func isFrontmost(_ target: TargetApp) -> Bool { true }
  var activationCount: Int { 0 }
  var orbitPasteCount: Int { 0 }
  var pasteboardChangeCount: Int { 0 }
  var orbitProcessUnchanged: Bool { relaunches == 0 }
  func unpinnedIDs(_ panel: Panel) throws -> [String] { [] }
  func pinnedIDs(_ panel: Panel) throws -> [String] { [] }
  func itemExists(_ id: String) throws -> Bool { true }
  func copySelectedItem() throws -> String? { nil }
  func selectedTextRow() -> Int? { nil }
  func contextMenu(on spot: Trigger.Spot, choose: MenuEntry?) throws -> [MenuEntry] { [] }
  func setFullScreen(_ on: Bool, _ target: TargetApp) throws -> Bool { false }
  func switchDesktopSpace(forward: Bool) throws -> Bool { false }
  var accessibilityDeniedRun: Bool { false }
  func returnWithoutAccessibility(_ item: SyntheticItem, into target: TargetApp) throws -> DeniedObservation {
    throw HarnessError("not simulated")
  }
  func waitForOwnerToGrantAccessibility() -> Bool { false }

  // MARK: Slice 3: capture

  private func skips(_ marking: CopyMarking) -> Bool {
    if faults.stores.contains(marking.description) { return false }
    switch marking {
    case .none: return false
    case .concealed, .transient, .autoGenerated: return true
    case .ignoredType(let type): return lists[.ignoredTypes]?.contains(type) == true
    case .sourceApp(let app): return ignoredApps.contains(app)
    case .containing(let text): return lists[.regexRules]?.contains(text) == true
    }
  }

  func markedCopy(_ label: String, marking: CopyMarking, expectStored: Bool) throws -> StoredTrace {
    guard running else { throw HarnessError("Orbit is not running") }
    clock += expectStored ? 0.6 : 2.0
    var skipped = skips(marking) || (paused && !faults.pauseKeepsCapturing)
    if !skipped && ignoreNext {
      skipped = true
      if !faults.ignoreNextSticks { ignoreNext = false }
    }
    if skipped {
      return StoredTrace(itemRows: 0, searchRows: 0, blobExists: faults.blobLeftBehind, itemCountDelta: 0)
    }
    items += 1
    return StoredTrace(itemRows: 1, searchRows: 2, blobExists: true, itemCountDelta: 1)
  }

  func savedFilters() -> SavedFilters? {
    SavedFilters(ignoresApp: Dictionary(uniqueKeysWithValues: SavedFilters.defaultIgnoredApps.map { ($0, ignoredApps.contains($0)) }),
                 ignoresType: Dictionary(uniqueKeysWithValues: SavedFilters.defaultIgnoredTypes.map {
                   ($0, lists[.ignoredTypes]?.contains($0) == true)
                 }),
                 ignoresAllExceptListed: allExceptListed, paused: paused)
  }

  // MARK: Slice 3: menu

  func statusMenuEntries() throws -> [StatusMenuEntry] {
    guard running else { throw HarnessError("Orbit is not running") }
    var entries: [StatusMenuEntry] = [.settings, .openOnHover]
    if paused { entries += [.pausedStatus, .resumeCapture] }
    entries += [.pauseCapture, .ignoreNextCopy, .clearHistory, .clearAll, .quit]
    return entries.filter { $0 != faults.missingEntry }
  }

  func pauseMenuEntries() throws -> [StatusMenuEntry] { StatusMenuEntry.pauseDurations }

  func chooseStatusMenu(_ path: [StatusMenuEntry]) throws {
    guard running else { throw HarnessError("Orbit is not running") }
    switch path.last {
    case .pauseUntilResumed?, .pauseFifteenMinutes?, .pauseOneHour?: paused = true
    case .resumeCapture?: paused = false
    case .ignoreNextCopy?: ignoreNext.toggle()
    case .clearHistory?, .clearAll?:
      if faults.clearWithoutConfirmation { items = textPins + imagePins } else { alertOpen = true }
    case .settings?: settingsOpen = !faults.settingsNoWindow
    case .quit?: if !faults.quitFails { quit() }
    default: throw HarnessError("not in the menu")
    }
  }

  func statusMenuChecked(_ entry: StatusMenuEntry) throws -> Bool? { entry == .ignoreNextCopy ? ignoreNext : nil }

  func pausedMarks() -> [CGRect] {
    guard running, paused, !faults.noPausedMark else { return [] }
    return [faults.markOverPanels ? textFrame.insetBy(dx: 10, dy: 10) : markFrame]
  }

  func alertShown() -> Bool { alertOpen }
  func cancelAlert() throws -> Bool {
    if faults.cancelStillClears { items = textPins + imagePins }
    alertOpen = false
    return true
  }
  func settingsWindowOpen() -> Bool { settingsOpen }
  func closeSettingsWindow() throws { settingsOpen = false }
  func itemCount() throws -> Int { items }
  func savedClearOnQuit() -> Bool? { clearOnQuit }

  private func quit() {
    running = false
    settingsOpen = false
  }

  func quitThroughMenu() throws -> Bool {
    guard clearOnQuit == false else { throw HarnessError("a check quit Orbit with clear on quit on") }
    try chooseStatusMenu([.quit])
    return !running
  }

  func relaunchOrbit() throws {
    running = true
    relaunches += 1
    if faults.pauseForgotten { paused = false }
    if let lost = faults.lostOnRelaunch {
      switch lost {
      case .hoverDwell: dwell = 200
      case .ignoredTypes, .regexRules: lists[lost] = Set(SavedFilters.defaultIgnoredTypes).intersection(lists[lost] ?? [])
      default: bools[lost] = false
      }
    }
    if let moved = faults.relaunchChanges { others[moved, default: 0] += 1 }
  }

  // MARK: Slice 3: settings

  func settingsSnapshot() -> SettingsSnapshot? {
    let token = snapshots.count + 1
    snapshots[token] = (bools, dwell, lists)
    return SettingsSnapshot(token: token)
  }

  func savedSetting(_ setting: PersistedSetting, entry: String?) -> SettingValue? {
    switch setting {
    case .plainTextDefault, .openOnHoverNotched, .openOnHoverUnnotched: bools[setting].map { .bool($0) }
    case .hoverDwell: .int(dwell)
    case .ignoredTypes, .regexRules: entry.map { .listContains(lists[setting]?.contains($0) == true) }
    default: nil
    }
  }

  func shownSetting(_ setting: PersistedSetting) throws -> SettingValue? {
    settingsOpen = true
    if setting == faults.windowShowsOld {
      return setting == .hoverDwell ? .int(200) : bools[setting].map { .bool(!$0) }
    }
    return savedSetting(setting, entry: nil)
  }

  func changeSetting(_ setting: PersistedSetting, to value: SettingValue, entry: String?) throws {
    guard running else { throw HarnessError("Orbit is not running") }
    guard PersistedSetting.changed.contains(setting) else { throw HarnessError("a check changed a setting it must not") }
    settingsOpen = true
    guard setting != faults.settingNotSaved else { return }
    switch (setting, value) {
    case (.hoverDwell, .int(let ms)): dwell = ms
    case (_, .bool(let on)): bools[setting] = on
    case (_, .listContains(true)): if let entry { lists[setting, default: []].insert(entry) }
    default: throw HarnessError("unexpected change")
    }
  }

  func syntheticEntry(for setting: PersistedSetting) -> String { "orbit-acceptance-\(setting.rawValue)" }

  func settingUnchanged(_ setting: PersistedSetting, since snapshot: SettingsSnapshot) -> Bool? {
    (others[setting] ?? 0) == 0
  }

  func restoreSettings(_ snapshot: SettingsSnapshot, changed: [PersistedSetting]) throws -> [PersistedSetting: Bool] {
    guard let saved = snapshots[snapshot.token] else { throw HarnessError("unknown snapshot") }
    if !faults.restoreFails {
      bools = saved.bools
      dwell = saved.dwell
      lists = saved.lists
    }
    restored = !faults.restoreFails
    return Dictionary(uniqueKeysWithValues: changed.map { ($0, !faults.restoreFails) })
  }
  var restored = false

  // MARK: Slice 3: look

  func panelLuminance(row: SyntheticItem) throws -> PanelLuminance? {
    guard open else { throw HarnessError("panels closed") }
    return PanelLuminance(imagesBackground: faults.imagesBackground, textBackground: faults.textBackground, text: faults.textLuminance)
  }

  func listStates() -> ListStates {
    let empty = open && queryNoMatch && !faults.rowsStayOnMiss
    return ListStates(textRows: open ? (empty ? 0 : 12) : nil, textEmptyLabel: empty && !faults.noEmptyLabel,
                      imageTiles: open ? (empty ? 0 : 9) : nil, imagesEmptyLabel: empty)
  }

  func copyLargeImage() throws -> SyntheticItem {
    let item = try copyImage()
    newestTileItem = item.id
    return item
  }

  func newestTileImage(_ item: SyntheticItem) throws -> TileImage? {
    guard open, item.id == newestTileItem else { return nil }
    if faults.tileNeverLoads { return .placeholder }
    let elapsed = clock - openedAt
    if faults.tileFlickers && elapsed > faults.thumbnailAt + 0.2 { return .placeholder }
    return elapsed >= faults.thumbnailAt ? .thumbnail : .placeholder
  }

  func liveListViews() -> LiveListViews? {
    guard let hook else { return nil }
    return open || hookLeaks ? hook : LiveListViews(rows: 0, tiles: 0)
  }
}

@MainActor
private func run(_ id: String, _ setup: (Orbit3) -> Void = { _ in }) throws -> (CheckResult, Orbit3) {
  let orbit = Orbit3()
  setup(orbit)
  let check = try #require(Slice3.checks.first { $0.id == id })
  return (try check.run(on: orbit), orbit)
}

@Suite("Slice 3 checks")
@MainActor
struct Slice3Tests {
  @Test("The slice claims A023–A028 once each, with no hardware requirements")
  func claims() {
    #expect(Slice3.checks.map(\.id) == ["A023", "A024", "A025", "A026", "A027", "A028"])
    #expect(Slice3.checks.allSatisfy { $0.requirements.isEmpty })
    #expect(Registry.slices().contains { $0 == Slice3.self })
  }

  // MARK: A023

  @Test("A023 passes when every marked copy leaves nothing and each control is stored")
  func a023Pass() throws {
    let (result, _) = try run("A023")
    #expect(result.status == .pass, "\(result.reason)")
    #expect(result.details["planned"] == .int(5) && result.details["controlsStored"] == .int(5))
  }

  @Test("A023 fails when Orbit stores any marked copy, or leaves its blob", arguments: [
    "concealed", "transient", "auto-generated", "ignored type", "ignored app",
  ])
  func a023StoredMarking(_ marking: String) throws {
    let (result, _) = try run("A023") { $0.faults.stores = [marking] }
    #expect(result.status == .fail && result.reason.contains("a \(marking) copy left an item row"), "\(result.reason)")
  }

  @Test("A023 fails on a leftover blob alone")
  func a023Blob() throws {
    let (result, _) = try run("A023") { $0.faults.blobLeftBehind = true }
    #expect(result.status == .fail && result.reason.contains("left a blob file"))
  }

  @Test("A023 skips when capture is paused, every unlisted app is ignored, or a default list entry is gone")
  func a023Skips() throws {
    #expect(try run("A023") { $0.paused = true }.0.status == .skipped)
    #expect(try run("A023") { $0.allExceptListed = true }.0.status == .skipped)
    let (noApps, _) = try run("A023") { $0.ignoredApps = [] }
    #expect(noApps.status == .skipped && noApps.reason.contains("ignored-app copy"))
    let (noTypes, _) = try run("A023") { $0.lists[.ignoredTypes] = [] }
    #expect(noTypes.status == .skipped && noTypes.reason.contains("ignored-type copy"))
  }

  @Test("A023 fails, not passes, when capture isn't running (the control isn't stored)")
  func a023ControlMissing() throws {
    let (result, _) = try run("A023") { $0.faults.stores = []; $0.ignoreNext = true; $0.faults.ignoreNextSticks = true }
    #expect(result.status == .fail && result.reason.contains("capture can't be judged"))
  }

  // MARK: A024

  @Test("A024 passes on the working menu, never accepts a Clear, and leaves capture running")
  func a024Pass() throws {
    let (result, orbit) = try run("A024")
    #expect(result.status == .pass, "\(result.reason)")
    #expect(orbit.items >= 40 && !orbit.paused && orbit.relaunches == 1 && !orbit.alertOpen)
  }

  @Test("A024 fails on each broken menu behaviour")
  func a024Faults() throws {
    let cases: [(String, (inout Orbit3.Faults) -> Void)] = [
      ("in order", { $0.missingEntry = .ignoreNextCopy }),
      ("no paused mark after Pause", { $0.noPausedMark = true }),
      ("overlaps the open panels", { $0.markOverPanels = true }),
      ("a copy made while paused was stored", { $0.pauseKeepsCapturing = true }),
      ("stayed checked after one copy", { $0.ignoreNextSticks = true }),
      ("removed items without a confirmation", { $0.clearWithoutConfirmation = true }),
      ("still removed items", { $0.cancelStillClears = true }),
      ("Settings opened no window", { $0.settingsNoWindow = true }),
      ("Quit did not exit Orbit", { $0.quitFails = true }),
      ("did not survive a relaunch", { $0.pauseForgotten = true }),
    ]
    for (phrase, fault) in cases {
      let (result, _) = try run("A024") { fault(&$0.faults) }
      #expect(result.status == .fail && result.reason.contains(phrase), "\(phrase): \(result.reason)")
    }
  }

  @Test("A024 never quits Orbit while clear on quit is on: that part reports skipped")
  func a024ClearOnQuit() throws {
    let (result, orbit) = try run("A024") { $0.clearOnQuit = true }
    #expect(result.status == .skipped && result.reason.contains("Clear all history when quitting"))
    #expect(orbit.running && orbit.relaunches == 0)
  }

  // MARK: A025

  @Test("A025 changes, relaunches and restores; it reports skipped for the settings it won't change")
  func a025Working() throws {
    let (result, orbit) = try run("A025")
    #expect(result.status == .skipped && result.reason.contains("can't be put back safely"), "\(result.reason)")
    #expect(result.details["passed"] == result.details["planned"])
    for setting in PersistedSetting.changed { #expect(result.details["restored_" + setting.rawValue] == .flag(true)) }
    #expect(orbit.restored && orbit.relaunches >= 1)
    #expect(orbit.bools == [.plainTextDefault: false, .openOnHoverNotched: true, .openOnHoverUnnotched: false] && orbit.dwell == 200)
    #expect(orbit.lists[.regexRules] == [])
  }

  @Test("A025 fails when a change isn't saved, is lost, shows wrong, moves another setting or isn't restored")
  func a025Faults() throws {
    let cases: [(String, (inout Orbit3.Faults) -> Void)] = [
      ("plainTextDefault was not saved", { $0.settingNotSaved = .plainTextDefault }),
      ("hoverDwell was lost on relaunch", { $0.lostOnRelaunch = .hoverDwell }),
      ("Orbit stored a copy its regexRules should skip", { $0.lostOnRelaunch = .regexRules }),
      ("shows another openOnHoverNotched", { $0.windowShowsOld = .openOnHoverNotched }),
      ("historyLimit changed across the relaunch", { $0.relaunchChanges = .historyLimit }),
      ("not restored: plainTextDefault", { $0.restoreFails = true }),
      ("Quit did not exit Orbit", { $0.quitFails = true }),
    ]
    for (phrase, fault) in cases {
      let (result, orbit) = try run("A025") { fault(&$0.faults) }
      #expect(result.status == .fail && result.reason.contains(phrase), "\(phrase): \(result.reason)")
      #expect(orbit.restored == !orbit.faults.restoreFails, "restore is always attempted (\(phrase))")
    }
  }

  @Test("A025 changes nothing and never quits while clear on quit is on or unreadable")
  func a025ClearOnQuit() throws {
    for value in [true, nil] as [Bool?] {
      let (result, orbit) = try run("A025") { $0.clearOnQuit = value }
      #expect(result.status == .skipped && orbit.relaunches == 0 && !orbit.settingsOpen)
      #expect(orbit.bools[.plainTextDefault] == false)
    }
  }

  // MARK: A026

  @Test("A026 passes at 4.5:1 and fails below it on either panel, with the ratio in the reason")
  func a026() throws {
    let (pass, _) = try run("A026")
    #expect(pass.status == .pass)
    if case .number(let ratio)? = pass.details["lowestImagesContrast"] { #expect(abs(ratio - 7) < 1e-9) } else { Issue.record("no ratio") }
    let (images, _) = try run("A026") { $0.faults.imagesBackground = 0.17 }
    #expect(images.status == .fail && images.reason.contains("4.40:1 on the image panel"), "\(images.reason)")
    let (text, _) = try run("A026") { $0.faults.textLuminance = 0.06 }
    #expect(text.status == .fail && text.reason.contains("on the text panel"))
    let (exact, _) = try run("A026") { $0.faults.imagesBackground = 0.1751; $0.faults.textBackground = 0.1751 }
    #expect(exact.status == .pass)
  }

  @Test("A026 skips without Screen Recording")
  func a026Skips() throws {
    let (result, _) = try run("A026") { $0.screenCaptureAllowed = false }
    #expect(result.status == .skipped && result.reason.contains("Screen Recording"))
  }

  @Test("WCAG contrast: black on white is 21:1, symmetric")
  func contrastFormula() {
    #expect(abs(PanelLuminance.contrast(1, 0) - 21) < 1e-9 && PanelLuminance.contrast(0.2, 0.4) == PanelLuminance.contrast(0.4, 0.2))
  }

  // MARK: A027

  @Test("A027 passes with empty-state labels and a placeholder before each thumbnail")
  func a027Pass() throws {
    let (result, _) = try run("A027")
    #expect(result.status == .pass && result.details["placeholdersSeen"] == .int(3), "\(result.reason)")
  }

  @Test("A027 fails on a missing label, rows left on a miss, a tile that never loads or flickers back")
  func a027Faults() throws {
    let cases: [(String, (inout Orbit3.Faults) -> Void)] = [
      ("no empty-state label in the text panel", { $0.noEmptyLabel = true }),
      ("still showed rows or tiles", { $0.rowsStayOnMiss = true }),
      ("no thumbnail within 10 s", { $0.tileNeverLoads = true }),
      ("did not stay once shown", { $0.tileFlickers = true }),
    ]
    for (phrase, fault) in cases {
      let (result, _) = try run("A027") { fault(&$0.faults) }
      #expect(result.status == .fail && result.reason.contains(phrase), "\(phrase): \(result.reason)")
    }
  }

  @Test("A027 reports skipped, not pass, when every thumbnail was ready at the first look")
  func a027NoPlaceholderSeen() throws {
    let (result, _) = try run("A027") { $0.faults.thumbnailAt = 0 }
    #expect(result.status == .skipped && result.reason.contains("placeholder before a thumbnail"))
  }

  // MARK: A028

  @Test("A028 skips with what it needs when no live-view hook exists")
  func a028NoHook() throws {
    let (result, _) = try run("A028")
    #expect(result.status == .skipped && result.reason.hasPrefix("needs a way to count Orbit's live rows and tiles"))
  }

  @Test("A028 with a hook: released views still report skipped (scrolling isn't driven); leaks fail")
  func a028Hook() throws {
    let (released, _) = try run("A028") { $0.hook = LiveListViews(rows: 14, tiles: 9) }
    #expect(released.status == .skipped && released.reason.contains("scrolled away"))
    let (leaking, _) = try run("A028") { $0.hook = LiveListViews(rows: 14, tiles: 9); $0.hookLeaks = true }
    #expect(leaking.status == .fail && leaking.reason.contains("stayed alive"))
  }

  @Test("A025's changed values stay harmless: toggles flip, the dwell stays in 50–2000 ms")
  func changedValues() {
    #expect(Slice3.changedValue(from: .bool(true)) == .bool(false))
    #expect(Slice3.changedValue(from: .int(200)) == .int(210) && Slice3.changedValue(from: .int(2_000)) == .int(1_990))
    #expect(Slice3.changedValue(from: .listContains(false)) == .listContains(true))
    #expect(Slice3.changedValue(from: .listContains(true)) == nil)
    #expect(Set(PersistedSetting.changed).isDisjoint(with: PersistedSetting.keptUnchanged))
    #expect(!PersistedSetting.changed.contains(.clearOnQuit) && !PersistedSetting.changed.contains(.historyLimit)
      && !PersistedSetting.changed.contains(.excludeFromBackup) && !PersistedSetting.changed.contains(.ageLimit))
  }

  @Test("Skip failures name the marking; a stored-once trace is not 'left nothing'")
  func traces() {
    let stored = StoredTrace(itemRows: 1, searchRows: 2, blobExists: true, itemCountDelta: 1)
    #expect(stored.storedOnce && !stored.leftNothing)
    #expect(stored.skipFailures(.concealed) == ["a concealed copy left an item row", "a concealed copy left a search-index entry",
                                                "a concealed copy left a blob file"])
    let counted = StoredTrace(itemRows: 0, searchRows: 0, blobExists: false, itemCountDelta: 1)
    #expect(counted.skipFailures(.transient) == ["the item count changed during a transient copy"])
  }
}
