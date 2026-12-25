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
    var ignoredApps = Settings().ignoredApps
    var ignoreAllAppsExceptListed = false
    var ignoredTypes = Settings().ignoredTypes
    var regexRules: [String] = []
    var clearOnQuit = false
    var excludeFromBackup = true
    var launchAtLogin = false
    var hoverDwellMilliseconds = 200
    var secureTextExportDirectory: String?
    var imageExportDirectory: String?

    static let minimumDiskBudgetMB = 100

    private enum CodingKeys: String, CodingKey {
      case plainTextDefault, historyLimit, diskBudgetMB, expireAfterDays
      case ignoredApps, ignoreAllAppsExceptListed, ignoredTypes, regexRules
      case clearOnQuit, excludeFromBackup, launchAtLogin, hoverDwellMilliseconds
      case secureTextExportDirectory, imageExportDirectory
    }

    init() {}

    init(from decoder: Decoder) throws {
      self.init()
      let saved = try decoder.container(keyedBy: CodingKeys.self)
      plainTextDefault = try saved.decodeIfPresent(Bool.self, forKey: .plainTextDefault) ?? plainTextDefault
      historyLimit = try saved.decodeIfPresent(Int.self, forKey: .historyLimit) ?? historyLimit
      diskBudgetMB = try saved.decodeIfPresent(Int.self, forKey: .diskBudgetMB) ?? diskBudgetMB
      expireAfterDays = try saved.decodeIfPresent(Int.self, forKey: .expireAfterDays) ?? expireAfterDays
      ignoredApps = try saved.decodeIfPresent([String].self, forKey: .ignoredApps) ?? ignoredApps
      ignoreAllAppsExceptListed = try saved.decodeIfPresent(Bool.self, forKey: .ignoreAllAppsExceptListed)
        ?? ignoreAllAppsExceptListed
      ignoredTypes = try saved.decodeIfPresent([String].self, forKey: .ignoredTypes) ?? ignoredTypes
      regexRules = try saved.decodeIfPresent([String].self, forKey: .regexRules) ?? regexRules
      clearOnQuit = try saved.decodeIfPresent(Bool.self, forKey: .clearOnQuit) ?? clearOnQuit
      excludeFromBackup = try saved.decodeIfPresent(Bool.self, forKey: .excludeFromBackup) ?? excludeFromBackup
      launchAtLogin = try saved.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? launchAtLogin
      hoverDwellMilliseconds = try saved.decodeIfPresent(Int.self, forKey: .hoverDwellMilliseconds)
        ?? hoverDwellMilliseconds
      secureTextExportDirectory = try saved.decodeIfPresent(String.self, forKey: .secureTextExportDirectory)
      imageExportDirectory = try saved.decodeIfPresent(String.self, forKey: .imageExportDirectory)
    }

    var normalized: Self {
      var value = self
      value.historyLimit = min(max(historyLimit, 100), 100_000)
      value.diskBudgetMB = min(max(diskBudgetMB, Self.minimumDiskBudgetMB), Int.max / 1_000_000)
      value.expireAfterDays = expireAfterDays.flatMap { $0 < 1 ? nil : $0 }
      value.hoverDwellMilliseconds = min(max(hoverDwellMilliseconds, 50), 2_000)
      return value
    }

    // Only copy fields owned by Settings. Pause and Ignore Next Copy are capture controls.
    func apply(to settings: inout Settings) {
      settings.historyLimit = historyLimit
      settings.diskBudgetBytes = diskBudgetMB * 1_000_000
      settings.ageLimit = expireAfterDays.map { Double($0) * 86_400 }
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

    var dwell: TimeInterval { Double(hoverDwellMilliseconds) / 1_000 }
  }

  /// No payload: observers reread `capturePause`.
  static let captureStatusDidChange = Notification.Name("OrbitCaptureStatusDidChange")

  private static let valuesKey = "OrbitSettings"
  private static let quitDeletionFailureKey = "OrbitQuitDeletionFailure"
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
  @ObservationIgnored private var lastValidShortcut: KeyboardShortcuts.Shortcut?
  private(set) var regexStatuses: [String: RegexRuleStatus] = [:]
  private(set) var shortcutNotice: String?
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
    } else {
      KeyboardShortcuts.setShortcut(lastValidShortcut, for: shortcutName)
      shortcutNotice = SettingsValidation.hotkeyModifierNotice
    }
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
    let decoded = defaults.data(forKey: Self.valuesKey).flatMap {
      try? PropertyListDecoder().decode(Values.self, from: $0)
    }
    let currentShortcut = KeyboardShortcuts.getShortcut(for: shortcutName)
    lastValidShortcut = Self.isValidHotkey(currentShortcut) ? currentShortcut : Hotkey.defaultShortcut
    stored = (decoded ?? Values()).normalized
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

  /// Said beside the disk budget when pinned clips leave no more than a small share of it.
  var pinnedNotice: String? {
    guard let store, (try? store.pinsFillBudget()) == true else { return nil }
    return "Pinned clips fill the disk budget. They always stay, and other clips get a tenth of the budget beside them. To keep more, raise the budget or unpin clips."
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
      if enabled, loginStatus() == .notFound { loginNotice = "macOS couldn’t find Orbit’s login item." }
    } catch {
      loginNotice = enabled ? "Orbit couldn’t enable launching at login." : "Orbit couldn’t turn off launching at login."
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
      loginNotice = "Allow Orbit in System Settings under General → Login Items."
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
      storageNotice = "Orbit couldn’t change the Time Machine setting for clipboard history."
    }
    refreshRuleStatuses()
  }

  private func persist() {
    guard let data = try? PropertyListEncoder().encode(stored) else { return }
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
}
