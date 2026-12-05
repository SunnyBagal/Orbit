import CoreGraphics

/// What slice 3's checks (A023–A028) need from the driver, on top of slice 2. The driver
/// implements it against the installed app; the checks' unit tests implement it with a fake.
///
/// Rules every implementation keeps (issue 158, CLAUDE.md Privacy): copies are synthetic;
/// what Orbit stored is proved absent or present with counts and existence only, on the
/// harness's own synthetic marker; rendered pixels stay in memory and only luminance numbers
/// leave; settings are changed only where they can be put back exactly; the slice 2 pin-limit
/// and selection guards apply to any row action.
@MainActor
public protocol Slice3Harness: Slice2Harness {
  // MARK: Copies Orbit must skip (A023, A024, A025)

  /// Writes one synthetic plain-text copy on the real pasteboard, larger than Orbit's 4 KB
  /// inline limit (so a stored copy would leave a blob file), shaped by `marking`. With
  /// `expectStored`, waits up to 3 s for Orbit to store it; otherwise keeps the user active
  /// for 2 s, long enough for several capture polls. Reports what Orbit kept of it.
  func markedCopy(_ label: String, marking: CopyMarking, expectStored: Bool) throws -> StoredTrace
  /// Whether Orbit's saved ignore lists name this app or type, or ignore every unlisted app.
  /// Nil when the settings can't be read. Answers yes/no only; the lists never leave.
  func savedFilters() -> SavedFilters?

  // MARK: Menu bar menu (A024)

  /// Opens the status item's menu and returns its visible top-level entries, in order, then
  /// closes it. Titles are mapped to fixed entries at once and dropped.
  func statusMenuEntries() throws -> [StatusMenuEntry]
  /// The Pause Capture submenu's entries (opened and closed again).
  func pauseMenuEntries() throws -> [StatusMenuEntry]
  /// Opens the menu and presses `path` (a submenu entry after its parent), leaving the menu closed.
  func chooseStatusMenu(_ path: [StatusMenuEntry]) throws
  /// Whether `entry` shows a check mark (menu opened and closed again), or nil if not found.
  func statusMenuChecked(_ entry: StatusMenuEntry) throws -> Bool?
  /// Frames of the paused marks Orbit shows under the notch (window frames only).
  func pausedMarks() -> [CGRect]
  /// An Orbit alert with buttons is on screen (window and roles only).
  func alertShown() -> Bool
  /// Presses Esc for the open alert (its Cancel button's key) and reports whether it closed.
  /// Never presses any of the alert's buttons.
  func cancelAlert() throws -> Bool
  /// Orbit's Settings window is open.
  func settingsWindowOpen() -> Bool
  func closeSettingsWindow() throws
  func itemCount() throws -> Int
  /// Orbit's saved "Clear all history when quitting", or nil if unreadable. Quitting with it
  /// on would erase the owner's history, so the checks never quit Orbit then.
  func savedClearOnQuit() -> Bool?
  /// Chooses Quit in the menu and reports whether Orbit's process exited within 5 s.
  func quitThroughMenu() throws -> Bool
  /// Launches the installed app again and waits for its status item and store.
  func relaunchOrbit() throws

  // MARK: Settings (A025)

  /// Orbit's saved settings, held to put back exactly. Opaque: never printed or stored.
  func settingsSnapshot() -> SettingsSnapshot?
  /// A setting's saved value. For a list, whether it holds `entry`.
  func savedSetting(_ setting: PersistedSetting, entry: String?) -> SettingValue?
  /// A setting's value as Orbit's Settings window shows it (bools and numbers only).
  func shownSetting(_ setting: PersistedSetting) throws -> SettingValue?
  /// Changes a setting through Orbit's Settings window: a toggle to `.bool`, a number field to
  /// `.int`, or adds `entry` to a list (`.listContains(true)`).
  func changeSetting(_ setting: PersistedSetting, to value: SettingValue, entry: String?) throws
  /// A synthetic entry for a list setting (a pasteboard type or regex rule no real copy has).
  func syntheticEntry(for setting: PersistedSetting) -> String
  /// Whether `setting`'s saved value equals the snapshot's (compared in memory only).
  func settingUnchanged(_ setting: PersistedSetting, since snapshot: SettingsSnapshot) -> Bool?
  /// Puts the snapshot back exactly (Orbit quit while it's written, then relaunched) and
  /// reports, per setting, whether its saved value now equals the snapshot.
  func restoreSettings(_ snapshot: SettingsSnapshot, changed: [PersistedSetting]) throws -> [PersistedSetting: Bool]

  // MARK: Look (A026, A027, A028)

  /// The terminal may capture Orbit's windows (Screen Recording). Without it, pixel checks skip.
  var screenCaptureAllowed: Bool { get }
  /// With the panels open: relative luminance (WCAG) of each panel's background, worst-case
  /// over its grain, and of the darkest text pixels on the harness's own second-newest text
  /// row. Pixels stay in memory; only these numbers leave. Nil if it can't sample.
  func panelLuminance(row: SyntheticItem) throws -> PanelLuminance?
  /// With the panels open: what the lists show (counts and visible empty labels, no text).
  func listStates() -> ListStates
  /// Copies a large synthetic image whose thumbnail takes a while to make, and waits until
  /// Orbit has stored it.
  func copyLargeImage() throws -> SyntheticItem
  /// With the panels open: whether the newest image tile shows Orbit's placeholder or its
  /// thumbnail (from the tile's views' frames), or nil if the tile isn't found.
  func newestTileImage(_ item: SyntheticItem) throws -> TileImage?
  /// Live counts of Orbit's rows and tiles, if the build offers a way to read them from
  /// outside. Nil when it doesn't (a Release build has no such hook).
  func liveListViews() -> LiveListViews?
}

/// How a synthetic copy is marked (SPEC Capture pipeline step 3, Copy exactly 1–2).
public enum CopyMarking: Sendable, Equatable, CustomStringConvertible {
  /// A normal copy: Orbit must store it (the control).
  case none
  case concealed, transient, autoGenerated
  /// The type list also holds this user-ignored type.
  case ignoredType(String)
  /// `org.nspasteboard.source` names this app.
  case sourceApp(String)
  /// The text also holds this string (a regex rule that matches it).
  case containing(String)

  public var description: String {
    switch self {
    case .none: "normal"
    case .concealed: "concealed"
    case .transient: "transient"
    case .autoGenerated: "auto-generated"
    case .ignoredType: "ignored type"
    case .sourceApp: "ignored app"
    case .containing: "regex match"
    }
  }

  /// The marker types Orbit must honour (`org.nspasteboard.*`, nspasteboard.org).
  public static let concealedType = "org.nspasteboard.ConcealedType"
  public static let transientType = "org.nspasteboard.TransientType"
  public static let autoGeneratedType = "org.nspasteboard.AutoGeneratedType"
  public static let sourceType = "org.nspasteboard.source"
}

/// What Orbit kept of one synthetic copy: counts and existence on the harness's own marker.
public struct StoredTrace: Sendable, Equatable {
  /// Item rows whose title holds the copy's marker.
  public var itemRows: Int
  /// Search-index rows (FTS and folded preview) that match the marker.
  public var searchRows: Int
  /// The blob file named by the copy's SHA-256 exists in Orbit's blob store.
  public var blobExists: Bool
  /// Orbit's item count after the copy minus before it.
  public var itemCountDelta: Int

  public init(itemRows: Int, searchRows: Int, blobExists: Bool, itemCountDelta: Int) {
    self.itemRows = itemRows
    self.searchRows = searchRows
    self.blobExists = blobExists
    self.itemCountDelta = itemCountDelta
  }

  public var leftNothing: Bool { itemRows == 0 && searchRows == 0 && !blobExists && itemCountDelta == 0 }
  public var storedOnce: Bool { itemRows == 1 && searchRows >= 1 && blobExists && itemCountDelta == 1 }

  /// Failure phrases for a copy Orbit must skip.
  public func skipFailures(_ marking: CopyMarking) -> [String] {
    var failures: [String] = []
    if itemRows > 0 { failures.append("a \(marking) copy left an item row") }
    if searchRows > 0 { failures.append("a \(marking) copy left a search-index entry") }
    if blobExists { failures.append("a \(marking) copy left a blob file") }
    if itemCountDelta != 0 && itemRows == 0 { failures.append("the item count changed during a \(marking) copy") }
    return failures
  }
}

public struct SavedFilters: Sendable, Equatable {
  public var ignoresApp: [String: Bool]
  public var ignoresType: [String: Bool]
  public var ignoresAllExceptListed: Bool
  /// Capture is paused right now.
  public var paused: Bool

  public init(ignoresApp: [String: Bool], ignoresType: [String: Bool], ignoresAllExceptListed: Bool, paused: Bool) {
    self.ignoresApp = ignoresApp
    self.ignoresType = ignoresType
    self.ignoresAllExceptListed = ignoresAllExceptListed
    self.paused = paused
  }

  /// SPEC defaults the checks look for (Capture pipeline step 3).
  public static let defaultIgnoredApps = ["com.apple.Passwords", "com.apple.keychainaccess"]
  public static let defaultIgnoredTypes = ["com.agilebits.onepassword", "net.antelle.keeweb", "com.typeit4me.clipping",
                                           "de.petermaurer.TransientPasteboardType"]
}

/// Entries of the status item's menu (SPEC: Menu bar menu), mapped from Orbit's titles.
public enum StatusMenuEntry: String, Sendable, CaseIterable {
  case settings, openOnHover, pauseCapture, resumeCapture, pausedStatus, ignoreNextCopy, clearHistory, clearAll, quit
  case pauseUntilResumed, pauseFifteenMinutes, pauseOneHour
  case other

  /// What the menu must offer while capture runs (SPEC: Settings, Pause, Ignore next copy,
  /// Clear history, Clear all, Quit), in this order.
  public static let required: [StatusMenuEntry] = [.settings, .pauseCapture, .ignoreNextCopy, .clearHistory, .clearAll, .quit]
  public static let pauseDurations: [StatusMenuEntry] = [.pauseUntilResumed, .pauseFifteenMinutes, .pauseOneHour]
}

/// Settings A025 looks at (SPEC: Settings (v1)).
public enum PersistedSetting: String, Sendable, CaseIterable {
  // Changed and put back: harmless while the run lasts and restorable exactly.
  case plainTextDefault, openOnHoverNotched, openOnHoverUnnotched, hoverDwell, ignoredTypes, regexRules
  // Only checked to survive the relaunch unchanged: changing them could lose history
  // (limits, age limit, clear on quit), leak it to a backup (Time Machine exclusion), break
  // the run (hotkey, ignored apps) or need the owner (launch at login).
  case hotkey, launchAtLogin, historyLimit, diskBudget, ageLimit, clearOnQuit, excludeFromBackup, ignoredApps,
       ignoreAllExceptListed

  public static let changed: [PersistedSetting] = [
    .plainTextDefault, .openOnHoverNotched, .openOnHoverUnnotched, .hoverDwell, .ignoredTypes, .regexRules,
  ]
  public static let keptUnchanged: [PersistedSetting] = allCases.filter { !changed.contains($0) }

  public var isList: Bool { self == .ignoredTypes || self == .regexRules }
}

public enum SettingValue: Sendable, Equatable {
  case bool(Bool)
  case int(Int)
  /// A list setting holds (or doesn't hold) the entry asked about.
  case listContains(Bool)
}

/// Saved settings held by the harness to put back. Opaque to the checks.
public struct SettingsSnapshot: Sendable, Equatable {
  public let token: Int
  public init(token: Int) { self.token = token }
}

/// Relative luminance (WCAG 2.x, 0 black to 1 white) sampled from rendered pixels.
public struct PanelLuminance: Sendable, Equatable {
  public var imagesBackground: Double
  public var textBackground: Double
  public var text: Double

  public init(imagesBackground: Double, textBackground: Double, text: Double) {
    self.imagesBackground = imagesBackground
    self.textBackground = textBackground
    self.text = text
  }

  /// WCAG contrast ratio of two relative luminances.
  public static func contrast(_ a: Double, _ b: Double) -> Double {
    (max(a, b) + 0.05) / (min(a, b) + 0.05)
  }

  public var imagesRatio: Double { Self.contrast(imagesBackground, text) }
  public var textRatio: Double { Self.contrast(textBackground, text) }
}

/// What the two lists show while the panels are open, by counts and roles only.
public struct ListStates: Sendable, Equatable {
  public var textRows: Int?
  public var textEmptyLabel: Bool
  public var imageTiles: Int?
  public var imagesEmptyLabel: Bool

  public init(textRows: Int?, textEmptyLabel: Bool, imageTiles: Int?, imagesEmptyLabel: Bool) {
    self.textRows = textRows
    self.textEmptyLabel = textEmptyLabel
    self.imageTiles = imageTiles
    self.imagesEmptyLabel = imagesEmptyLabel
  }
}

public enum TileImage: Sendable, Equatable {
  case placeholder, thumbnail
}

public struct LiveListViews: Sendable, Equatable {
  public var rows: Int
  public var tiles: Int
  public init(rows: Int, tiles: Int) {
    self.rows = rows
    self.tiles = tiles
  }
}
