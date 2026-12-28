import ClipCore
import Foundation
import KeyboardShortcuts
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppSettings {
  struct Values: Codable, Equatable {
    var plainTextDefault = false
    var historyLimit = 1_000
    var diskBudgetMB = 1_000
    var expireAfterDays: Int?
    /// The list of the mode that is on: the apps to ignore, or with `ignoreAllAppsExceptListed` the only
    /// ones to save from. Earlier versions know just this one.
    var ignoredApps = Settings().ignoredApps
    var ignoreAllAppsExceptListed = false
    /// The list of the mode that is off. Nil until the switch was used: then that mode starts anew.
    var otherModeApps: [String]?
    var ignoredTypes = Settings().ignoredTypes
    var regexRules: [String] = []
    var clearOnQuit = false
    var excludeFromBackup = true
    var launchAtLogin = false
    var keepInDock = true
    var hoverDwellMilliseconds = 200
    var secureTextExportDirectory: String?
    var imageExportDirectory: String?
    /// Saved settings couldn't be read, or are missing beside a large history, so the limits here may not be the
    /// person's own: none of them removes a clip until the person confirms them. Saved, so that a restart doesn't end it.
    var limitsOnHold = false
    /// Something in the saved data was unreadable just now. Never saved.
    var wasUnreadable = false

    static let minimumDiskBudgetMB = 100

    private enum CodingKeys: String, CodingKey {
      case plainTextDefault, historyLimit, diskBudgetMB, expireAfterDays
      case ignoredApps, ignoreAllAppsExceptListed, ignoredTypes, regexRules
      case clearOnQuit, excludeFromBackup, launchAtLogin, keepInDock, hoverDwellMilliseconds
      case secureTextExportDirectory, imageExportDirectory, limitsOnHold, otherModeApps
    }

    init() {}

    init(from decoder: Decoder) throws {
      self.init()
      let saved = try decoder.container(keyedBy: CodingKeys.self)
      var unreadable: Set<CodingKeys> = []
      /// Nil if there is none, or if it can't be read: one bad value doesn't cost the others.
      func read<T: Decodable>(_ key: CodingKeys) -> T? {
        do { return try saved.decodeIfPresent(T.self, forKey: key) } catch { unreadable.insert(key); return nil }
      }
      plainTextDefault = read(.plainTextDefault) ?? plainTextDefault
      historyLimit = read(.historyLimit) ?? historyLimit
      diskBudgetMB = read(.diskBudgetMB) ?? diskBudgetMB
      expireAfterDays = read(.expireAfterDays)
      ignoredApps = read(.ignoredApps) ?? ignoredApps
      ignoreAllAppsExceptListed = read(.ignoreAllAppsExceptListed) ?? ignoreAllAppsExceptListed
      otherModeApps = read(.otherModeApps)
      ignoredTypes = read(.ignoredTypes) ?? ignoredTypes
      regexRules = read(.regexRules) ?? regexRules
      clearOnQuit = read(.clearOnQuit) ?? clearOnQuit
      excludeFromBackup = read(.excludeFromBackup) ?? excludeFromBackup
      launchAtLogin = read(.launchAtLogin) ?? launchAtLogin
      keepInDock = read(.keepInDock) ?? keepInDock
      hoverDwellMilliseconds = read(.hoverDwellMilliseconds) ?? hoverDwellMilliseconds
      secureTextExportDirectory = read(.secureTextExportDirectory)
      imageExportDirectory = read(.imageExportDirectory)
      limitsOnHold = read(.limitsOnHold) ?? limitsOnHold
      // The defaults are apps to ignore, so they never stand in for a list of allowed ones.
      if ignoreAllAppsExceptListed, unreadable.contains(.ignoredApps) { ignoredApps = [] }
      if unreadable.contains(.ignoreAllAppsExceptListed) {
        ignoredApps = SettingsValidation.mergeIgnoredApps(existing: Settings().ignoredApps, adding: ignoredApps)
      }
      if !unreadable.isEmpty { (limitsOnHold, wasUnreadable) = (true, true) }
    }

    var normalized: Self {
      var value = self
      value.historyLimit = min(max(historyLimit, 100), 100_000)
      value.diskBudgetMB = min(max(diskBudgetMB, Self.minimumDiskBudgetMB), Int.max / 1_000_000)
      value.expireAfterDays = expireAfterDays.flatMap { $0 < 1 ? nil : $0 }
      value.hoverDwellMilliseconds = min(max(hoverDwellMilliseconds, 50), 2_000)
      return value
    }

    /// Each mode keeps its own list, so an allowed app never becomes an ignored one or the reverse.
    mutating func saveOnlyFromListed(_ on: Bool) {
      guard on != ignoreAllAppsExceptListed else { return }
      let next = otherModeApps ?? (on ? [] : Settings().ignoredApps)
      (otherModeApps, ignoredApps, ignoreAllAppsExceptListed) = (ignoredApps, next, on)
    }

    // Only copy fields owned by Settings. Pause and Ignore Next Copy are capture controls.
    func apply(to settings: inout Settings) {
      settings.historyLimit = limitsOnHold ? .max : historyLimit
      settings.diskBudgetBytes = limitsOnHold ? .max : diskBudgetMB * 1_000_000
      settings.ageLimit = limitsOnHold ? nil : expireAfterDays.map { Double($0) * 86_400 }
      settings.ignoredApps = ignoredApps
      settings.ignoreAllAppsExceptListed = ignoreAllAppsExceptListed
      settings.ignoredTypes = ignoredTypes
      settings.regexRules = regexRules
      settings.excludeFromBackup = excludeFromBackup
    }

    var storeSettings: Settings {
      var settings = Settings()
      apply(to: &settings)
      return settings
    }

    /// "Only these apps" is on and names none.
    var savesNothing: Bool { ignoreAllAppsExceptListed && ignoredApps.isEmpty }

    var dwell: TimeInterval { Double(hoverDwellMilliseconds) / 1_000 }
  }

  /// No payload: observers reread `capturePause`.
  static let captureStatusDidChange = Notification.Name("OrbitCaptureStatusDidChange")

  private static let valuesKey = "OrbitSettings"
  /// Saved settings that couldn't be read, oldest first, kept when new ones take their place.
  private static let unreadableKey = "OrbitSettingsUnreadable"
  @ObservationIgnored private var unreadable: Any?
  private static let quitDeletionFailureKey = "OrbitQuitDeletionFailure"
  private static let quitUndoFailureKey = "OrbitQuitUndoFailure"
  private let defaults: UserDefaults
  private let hoverPreferences: HoverPreferences
  let shortcutName: KeyboardShortcuts.Name
  @ObservationIgnored private let loginStatus: () -> SMAppService.Status
  /// Registers Orbit as a login item, or takes it off again. Probes give their own: the real one changes the Mac.
  @ObservationIgnored private let registerLogin: (Bool) throws -> Void
  private var stored: Values
  @ObservationIgnored private weak var store: ClipStore?
  @ObservationIgnored private weak var hover: HoverInteraction?
  /// The app's one pause controller; nil until history opens and in benchmark runs. Never saved.
  @ObservationIgnored weak var capturePause: CapturePauseController? {
    didSet { notifyCaptureStatus() }
  }
  @ObservationIgnored var onHoverPreferenceChange: (() -> Void)?
  @ObservationIgnored var onKeepInDockChange: (() -> Void)?
  @ObservationIgnored private var lastValidShortcut: KeyboardShortcuts.Shortcut?
  private(set) var regexStatuses: [String: RegexRuleStatus] = [:]
  private(set) var shortcutNotice: String?
  private(set) var collectShortcutNotice: String?
  private(set) var storageNotice: String?
  private(set) var loginNotice: String?

  var values: Values {
    get { stored }
    set {
      let previous = stored
      var next = newValue
      // 0 days isn't a limit. Taking it for 1 would delete almost everything.
      if let days = next.expireAfterDays, days < 1 { next.expireAfterDays = previous.expireAfterDays }
      stored = next.normalized
      guard stored != previous else { return }
      if stored.storeSettings != previous.storeSettings { updateStore() }
      if stored.dwell != previous.dwell { hover?.updateDwell(stored.dwell) }
      if stored.keepInDock != previous.keepInDock { onKeepInDockChange?() }
      persist()
    }
  }

  var hoverOnNotchedDisplay: Bool {
    didSet {
      guard hoverOnNotchedDisplay != oldValue else { return }
      hoverPreferences.setEnabled(hoverOnNotchedDisplay, hasNotch: true)
      onHoverPreferenceChange?()
    }
  }

  var hoverOnUnnotchedDisplay: Bool {
    didSet {
      guard hoverOnUnnotchedDisplay != oldValue else { return }
      hoverPreferences.setEnabled(hoverOnUnnotchedDisplay, hasNotch: false)
      onHoverPreferenceChange?()
    }
  }

  var shortcut: KeyboardShortcuts.Shortcut? {
    get { KeyboardShortcuts.getShortcut(for: shortcutName) }
    set {
      if Self.isValidHotkey(newValue) {
        KeyboardShortcuts.setShortcut(newValue, for: shortcutName)
        lastValidShortcut = newValue
        shortcutNotice = nil
      } else {
        KeyboardShortcuts.setShortcut(lastValidShortcut, for: shortcutName)
        shortcutNotice = SettingsValidation.hotkeyModifierNotice
      }
    }
  }

  static func isValidHotkey(_ shortcut: KeyboardShortcuts.Shortcut?) -> Bool {
    guard let shortcut else { return true }
    return SettingsValidation.hasRequiredHotkeyModifier(
      command: shortcut.modifiers.contains(.command),
      control: shortcut.modifiers.contains(.control)
    )
  }

  func handleRecordedShortcut(_ recorded: KeyboardShortcuts.Shortcut?) {
    if Self.isValidHotkey(recorded) {
      lastValidShortcut = recorded
      shortcutNotice = nil
      handleCollectShortcut(KeyboardShortcuts.getShortcut(for: Hotkey.collect)) // it can be the same one now
    } else {
      KeyboardShortcuts.setShortcut(lastValidShortcut, for: shortcutName)
      shortcutNotice = SettingsValidation.hotkeyModifierNotice
    }
  }

  /// Collect has none unless the person wants one. One that types text or opens the history is taken away again.
  func handleCollectShortcut(_ recorded: KeyboardShortcuts.Shortcut?) {
    let isTaken = recorded != nil && recorded == KeyboardShortcuts.getShortcut(for: shortcutName)
    collectShortcutNotice = isTaken ? "Open history has this shortcut. Choose another one for Collect."
      : Self.isValidHotkey(recorded) ? nil : SettingsValidation.hotkeyModifierNotice
    if collectShortcutNotice != nil { KeyboardShortcuts.setShortcut(nil, for: Hotkey.collect) }
  }

  var resolvedSecureTextExportDirectory: URL {
    if let path = values.secureTextExportDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
      return ClipboardExporter.ownedSecureDirectory(for: URL(fileURLWithPath: path, isDirectory: true))
    }
    return ClipboardExporter.defaultSecureTextDirectory()
  }

  var resolvedImageExportDirectory: URL {
    if let path = values.imageExportDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
      return URL(fileURLWithPath: path, isDirectory: true)
    }
    return ClipboardExporter.defaultImageDirectory()
  }

  func addIgnoredApps(_ bundleIDs: [String]) {
    values.ignoredApps = SettingsValidation.mergeIgnoredApps(existing: values.ignoredApps, adding: bundleIDs)
  }

  func librarySectionCollapsed(_ section: String) -> Bool {
    defaults.bool(forKey: "OrbitLibraryCollapsed." + section)
  }

  func setLibrarySectionCollapsed(_ collapsed: Bool, section: String) {
    defaults.set(collapsed, forKey: "OrbitLibraryCollapsed." + section)
  }

  var initialStoreSettings: Settings { stored.storeSettings }

  /// Set until a new user has seen the welcome, so a first launch that fails still counts.
  static let newUserKey = "OrbitNewUser"

  /// Call before the history opens: opening makes its file, and capture leaves its mark in the settings.
  func noteIfNew(hasHistory: Bool) {
    let marks = [Self.valuesKey, CaptureService.lastHandledChangeCountKey, AccessibilityWelcome.shownKey]
    guard !hasHistory, marks.allSatisfy({ defaults.object(forKey: $0) == nil }) else { return }
    defaults.set(true, forKey: Self.newUserKey)
  }

  /// Nothing is saved, so nobody chose the default limits. A history that can't have been made under them, as
  /// after a move to a new Mac without the preferences, waits until the person does. Call it before any limit counts.
  ///
  /// With a trace of Soltro in the preferences a few clips too many are normal: one copied while it quits is
  /// saved without a pass after it.
  func holdUnchosenLimits(for store: ClipStore) {
    guard defaults.object(forKey: Self.valuesKey) == nil else { return }
    var limits = stored.storeSettings
    if [CaptureService.lastHandledChangeCountKey, AccessibilityWelcome.shownKey].contains(where: { defaults.object(forKey: $0) != nil }) {
      limits.historyLimit += limits.historyLimit / 10
      limits.diskBudgetBytes += limits.diskBudgetBytes / 10
    }
    if (try? store.effect(of: limits)) != ClipStore.LimitsEffect() { values.limitsOnHold = true }
  }

  init(
    defaults: UserDefaults = .standard,
    shortcutName: KeyboardShortcuts.Name = Hotkey.name,
    loginStatus: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
    registerLogin: @escaping (Bool) throws -> Void = {
      if $0 { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
  ) {
    self.defaults = defaults
    self.shortcutName = shortcutName
    self.loginStatus = loginStatus
    self.registerLogin = registerLogin
    let hoverPreferences = HoverPreferences(defaults: defaults)
    self.hoverPreferences = hoverPreferences
    hoverOnNotchedDisplay = hoverPreferences.isEnabled(hasNotch: true)
    hoverOnUnnotchedDisplay = hoverPreferences.isEnabled(hasNotch: false)
    var loaded = Values()
    if let saved = defaults.object(forKey: Self.valuesKey) {
      if let decoded = (saved as? Data).flatMap({ try? PropertyListDecoder().decode(Values.self, from: $0) }) {
        loaded = decoded
      } else {
        (loaded.limitsOnHold, loaded.wasUnreadable) = (true, true)
      }
      if loaded.wasUnreadable { unreadable = saved }
      loaded.wasUnreadable = false
    }
    let currentShortcut = KeyboardShortcuts.getShortcut(for: shortcutName)
    lastValidShortcut = Self.isValidHotkey(currentShortcut) ? currentShortcut : Hotkey.defaultShortcut
    stored = loaded.normalized
  }

  func connect(store: ClipStore, hover: HoverInteraction) {
    self.store = store
    self.hover = hover
    hover.updateDwell(stored.dwell)
    updateStore()
  }

  /// How many clips Expire would delete at once with this many days, or nil if they can't be counted.
  func countExpired(after days: Int) async -> Int? {
    guard let store else { return nil }
    return await Task.detached(priority: .userInitiated) {
      try? store.countUnpinned(olderThan: Double(days) * 86_400)
    }.value
  }

  /// What the limits would remove once they are used. Nil if that can't be counted within half a second.
  func effectOfLimits() async -> ClipStore.LimitsEffect? {
    guard let store else { return nil }
    var used = stored
    used.limitsOnHold = false
    let limits = used.storeSettings, (answers, answer) = AsyncStream.makeStream(of: ClipStore.LimitsEffect?.self)
    Task.detached(priority: .userInitiated) { answer.yield(try? store.effect(of: limits)) }
    Task.detached { try? await Task.sleep(for: .milliseconds(500)); answer.yield(nil) }
    for await first in answers { return first }
    return nil
  }

  func hoverEnabled(hasNotch: Bool) -> Bool {
    hasNotch ? hoverOnNotchedDisplay : hoverOnUnnotchedDisplay
  }

  func toggleHover(hasNotch: Bool) {
    if hasNotch { hoverOnNotchedDisplay.toggle() }
    else { hoverOnUnnotchedDisplay.toggle() }
  }

  func notifyCaptureStatus() {
    NotificationCenter.default.post(name: Self.captureStatusDidChange, object: self)
  }

  func refreshRuleStatuses() {
    guard let store, let statuses = try? store.regexRuleStatus(), statuses != regexStatuses else { return }
    regexStatuses = statuses
  }

  /// Whether pinned clips leave no more than a small share of the disk budget. Off the main thread: it
  /// looks at every pin's files, and waits while the limits are applied.
  func pinsFillBudget() async -> Bool {
    guard let store else { return false }
    return await Task.detached(priority: .userInitiated) { (try? store.pinsFillBudget()) == true }.value
  }

  func setLaunchAtLogin(_ enabled: Bool) {
    do {
      switch loginStatus() {
      // An app that was never registered can be "not found" until it is.
      case .notRegistered where enabled, .notFound where enabled:
        try registerLogin(true)
      case .enabled, .requiresApproval:
        if !enabled { try registerLogin(false) }
      default:
        break
      }
      refreshLoginPreference()
      if enabled, loginStatus() == .notFound { loginNotice = "macOS couldn’t find Soltro’s login item." }
    } catch {
      loginNotice = enabled ? "Soltro couldn’t enable launching at login." : "Soltro couldn’t turn off launching at login."
    }
  }

  func refreshLoginPreference() {
    // Registration changes only from an explicit toggle. Respect changes made in System Settings.
    switch loginStatus() {
    case .enabled:
      values.launchAtLogin = true
      loginNotice = nil
    case .requiresApproval:
      values.launchAtLogin = true
      loginNotice = "Allow Soltro in System Settings under General → Login Items."
    case .notRegistered, .notFound:
      values.launchAtLogin = false
      loginNotice = nil
    @unknown default:
      break
    }
  }

  private func updateStore() {
    guard let store else { return }
    do {
      try store.update(settings: stored.apply)
      storageNotice = nil
    } catch {
      // Preserve the effective backup policy and still apply the other preferences.
      stored.excludeFromBackup = store.settings.excludeFromBackup
      try? store.update(settings: stored.apply)
      storageNotice = "Soltro couldn’t change the Time Machine setting for clipboard history."
    }
    refreshRuleStatuses()
  }

  private func persist() {
    guard let data = try? PropertyListEncoder().encode(stored) else { return }
    if let unreadable {
      defaults.set((defaults.array(forKey: Self.unreadableKey) ?? []) + [unreadable], forKey: Self.unreadableKey)
      self.unreadable = nil
    }
    defaults.set(data, forKey: Self.valuesKey)
  }

  /// Only the existing storage category survives quitting, never the error or item details.
  var quitDeletionFailure: StorageFailure? {
    defaults.string(forKey: Self.quitDeletionFailureKey).flatMap(StorageFailure.init(rawValue:))
  }

  func recordQuitDeletionFailure(_ failure: StorageFailure) -> Bool {
    defaults.set(failure.rawValue, forKey: Self.quitDeletionFailureKey)
    // Flush before granting termination; no later run-loop turn is guaranteed.
    return defaults.synchronize()
  }

  func clearQuitDeletionFailure() {
    defaults.removeObject(forKey: Self.quitDeletionFailureKey)
    _ = defaults.synchronize()
  }

  /// Why an Undo that a quit tried for the last time didn't work.
  var quitUndoFailure: StorageFailure? {
    get { defaults.string(forKey: Self.quitUndoFailureKey).flatMap(StorageFailure.init(rawValue:)) }
    set {
      defaults.set(newValue?.rawValue, forKey: Self.quitUndoFailureKey)
      _ = defaults.synchronize()
    }
  }
}
